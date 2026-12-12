import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// What the wallpaper carousel offers and where each of its cards sits, decided without AppKit
/// or SwiftUI so the choices and the geometry can be tested.
///
/// The carousel is the overlay a keyboard shortcut or the menu bar opens over one display: the
/// wallpapers that can play as a row of slanted cards, the one in the middle wide and the others
/// narrower and smaller the farther out they are. Moving the focus slides the row; applying the
/// focused card runs the same `AutomationCommand.apply` a menu item does.
enum WallpaperCarouselModel {
    struct Wallpaper: Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var previewFile: URL?
        var isFavorite: Bool = false
        /// How it last looked on a desktop, or a frame made for it (`WallpaperStillStore`): a
        /// picture larger than the preview file, when one was kept.
        var still: WallpaperStillStore.Still?
        /// Its own files may hold a picture of it, so without a still it can be given one with
        /// nothing drawn: a video's clip, or the image a still-picture wallpaper shows, which is
        /// packaged as a web page.
        var mayHoldItsPicture: Bool = false
    }

    /// A local collection, as far as the carousel needs it: its name and who is in it.
    struct Collection: Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var wallpaperIDs: Set<String>
    }

    /// Which wallpapers the row holds.
    enum Scope: Hashable, Sendable {
        case all
        case favorites
        case collection(String)
    }

    struct Browsing: Codable, Equatable {
        var sort: LibrarySort?
        var descending = false
        var filter = LibraryFilter()

        var needsMetrics: Bool {
            if sort == .size || sort == .added { return true }
            let known = ["Scene", "Video", "Web", LibraryFilterCatalog.favoriteTag,
                         LibraryFilterCatalog.activeTag, LibraryFilterCatalog.updateTag]
            return (filter.requiredTags + filter.excludedTags).contains { !known.contains($0) }
        }

        func orderedIDs(in rows: [LibraryRow], favorites: Set<String>, lastUsed: [String: Date],
                        usage: [String: WallpaperUsageStats], locale: Locale) -> [String] {
            let matches = filter.apply(to: rows, favorites: favorites, members: nil)
            let sorted = sort?.sorted(matches, descending: descending, favorites: favorites,
                                      lastUsed: lastUsed, usage: usage, locale: locale)
            return (sorted ?? matches).map(\.id)
        }
    }

    struct Input: Equatable {
        /// The display the carousel is over and a pick is applied to.
        var displayID: String
        /// Whether that display can still be switched; the carousel closes when it cannot.
        var isAvailable: Bool = true
        /// What the display shows of its own; nil when it is empty.
        var shownWallpaperID: String?
        /// The wallpapers that can play and are not held back after a crash, in library order.
        var library: [Wallpaper]
        var collections: [Collection] = []
        /// Moves when the library was rescanned, so covers are stamped again.
        var libraryRevision: UInt64 = 0
        /// Background rendering of stills while the user allows it and wallpapers are left,
        /// paused or not (`WallpaperStillBaker`); nil otherwise, and the row then says nothing
        /// about it.
        var rendering: WallpaperStillBaker.Status?
        /// The question whether to render stills at all, while it was never answered and
        /// wallpapers are left; nil otherwise.
        var offer: RenderingOffer?
    }

    /// What the carousel asks under its row until the user answers: whether to draw every
    /// wallpaper without a still once in the background for a sharp picture of it.
    struct RenderingOffer: Equatable, Sendable {
        /// The wallpapers that would be rendered.
        var wallpapers: Int
        /// About how long that takes, in whole minutes.
        var minutes: Int
    }

    // MARK: Scopes

    /// The scopes worth offering, in the order their chips stand: every wallpaper, then the
    /// favorites and each collection that has at least one wallpaper to show.
    static func scopes(_ input: Input) -> [Scope] {
        var scopes: [Scope] = [.all]
        if input.library.contains(where: \.isFavorite) { scopes.append(.favorites) }
        let playable = Set(input.library.map(\.id))
        for collection in input.collections where !collection.wallpaperIDs.isDisjoint(with: playable) {
            scopes.append(.collection(collection.id))
        }
        return scopes
    }

    /// The row for `scope`, in the chosen order. A scope that is no longer offered (its last
    /// favorite was removed, its collection deleted) reads as every wallpaper.
    static func items(_ input: Input, scope: Scope, orderedMatches: [String]? = nil) -> [Wallpaper] {
        let scoped: [Wallpaper]
        switch scope {
        case .all:
            scoped = input.library
        case .favorites:
            let favorites = input.library.filter(\.isFavorite)
            scoped = favorites.isEmpty ? input.library : favorites
        case .collection(let id):
            if let collection = input.collections.first(where: { $0.id == id }) {
                let members = input.library.filter { collection.wallpaperIDs.contains($0.id) }
                scoped = members.isEmpty ? input.library : members
            } else {
                scoped = input.library
            }
        }
        guard let order = orderedMatches else { return scoped }
        let byID = Dictionary(scoped.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.compactMap { byID[$0] }
    }

    /// The scope `steps` chips after `scope`, wrapping around; `scope` itself when it is the
    /// only one.
    static func scope(after scope: Scope, by steps: Int, in scopes: [Scope]) -> Scope {
        guard !scopes.isEmpty else { return .all }
        let current = scopes.firstIndex(of: scope) ?? 0
        let count = scopes.count
        return scopes[((current + steps) % count + count) % count]
    }

    // MARK: Focus

    /// Where the focus stands in `items`: on the wallpaper it was on when that is still in the
    /// row, otherwise on the one the display shows, otherwise as near its old place as the row
    /// allows. Nil for an empty row.
    static func focus(in items: [Wallpaper], previous: String?, previousIndex: Int?, shown: String?) -> Int? {
        guard !items.isEmpty else { return nil }
        if let previous, let index = items.firstIndex(where: { $0.id == previous }) { return index }
        if let previousIndex { return min(max(previousIndex, 0), items.count - 1) }
        if let shown, let index = items.firstIndex(where: { $0.id == shown }) { return index }
        return 0
    }

    /// The focus `steps` cards on, stopping at either end of the row.
    static func focus(_ focus: Int, movedBy steps: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(focus + steps, 0), count - 1)
    }

    // MARK: Keys

    /// What a key press asks of the carousel.
    enum Action: Equatable, Sendable {
        case move(Int)
        case first
        case last
        case scope(Int)
        case apply
        case dismiss
    }

    /// How many cards Page Up, Page Down and an Option-arrow move.
    static let pageStep = 5

    /// Reads a key-down by the key's position (`NSEvent.keyCode`), so the keys stay where they
    /// are whatever the keyboard layout. Nil for a key the carousel has no use for.
    static func action(keyCode: UInt16, command: Bool = false, option: Bool = false, shift: Bool = false) -> Action? {
        let key = Int(keyCode)
        if key == kVK_LeftArrow || key == kVK_RightArrow {
            let forward = key == kVK_RightArrow
            if command { return forward ? .last : .first }
            return .move((forward ? 1 : -1) * (option ? pageStep : 1))
        }
        if key == kVK_Tab { return .scope(shift ? -1 : 1) }
        return plainKeys[key]
    }

    /// The keys that mean the same whatever is held with them.
    private static let plainKeys: [Int: Action] = [
        kVK_PageUp: .move(-pageStep), kVK_PageDown: .move(pageStep), kVK_Home: .first, kVK_End: .last,
        kVK_UpArrow: .scope(-1), kVK_DownArrow: .scope(1),
        kVK_Return: .apply, kVK_ANSI_KeypadEnter: .apply, kVK_Space: .apply, kVK_Escape: .dismiss,
    ]

    /// Turns scrolling into whole cards. A trackpad's deltas add up until they are worth a card,
    /// so a slow swipe moves one at a time and a fast one several; a wheel's notch is one card.
    struct ScrollStepper: Equatable, Sendable {
        /// How far a trackpad scrolls for one card, in points.
        static let pointsPerCard: CGFloat = 44
        private var travelled: CGFloat = 0

        /// The cards to move for one scroll event: forward for a scroll towards the end of the
        /// row (leftwards or downwards deltas), by the axis that moved more.
        mutating func cards(deltaX: CGFloat, deltaY: CGFloat, isPrecise: Bool) -> Int {
            let delta = abs(deltaX) > abs(deltaY) ? deltaX : deltaY
            guard delta != 0, delta.isFinite else { return 0 }
            guard isPrecise else {
                travelled = 0
                return delta < 0 ? 1 : -1
            }
            // A change of direction starts over, so the way back does not first pay off the way out.
            if (travelled < 0) != (delta < 0) { travelled = 0 }
            travelled += delta
            let cards = (travelled / Self.pointsPerCard).rounded(.towardZero)
            travelled -= cards * Self.pointsPerCard
            return -Int(cards)
        }

        mutating func reset() { travelled = 0 }
    }

    // MARK: Display

    /// The display the carousel opens over when none is named: the one under the pointer when it
    /// can be switched, so the row appears where the user is looking, otherwise the panel's target
    /// display. Nil when neither can be switched.
    static func display(
        underPointer pointer: UInt32?, eligible: [(id: String, physicalID: UInt32?)], target: String
    ) -> String? {
        if let pointer, let match = eligible.first(where: { $0.physicalID == pointer }) { return match.id }
        return eligible.contains { $0.id == target } ? target : nil
    }

    // MARK: Layout

    /// The sizes of the row for one overlay, all taken from the display's size.
    struct Metrics: Equatable, Sendable {
        /// How far a card's top edge leans to the right of its bottom edge, per point of height.
        static let slant: CGFloat = 0.26
        /// How much smaller each card is than the one before it, going outwards.
        static let falloff: CGFloat = 0.085
        /// The smallest a far card gets, as a share of the focused card's height.
        static let smallestScale: CGFloat = 0.56
        /// The most cards drawn on either side of the focus.
        static let reach = 14

        /// The focused card's height; the others are scaled from it.
        var cardHeight: CGFloat
        /// A card's width is its width at any one height, the lean aside.
        var focusedWidth: CGFloat
        var sideWidth: CGFloat
        var gap: CGFloat

        init(container: CGSize) {
            let height = min(max(container.height * 0.4, 160), 460)
            cardHeight = height.rounded()
            focusedWidth = min(height * 1.6, max(container.width * 0.5, 160)).rounded()
            sideWidth = (height * 0.38).rounded()
            gap = max(6, (height * 0.03).rounded())
        }

        /// The scale of the card `distance` places from the focus.
        static func scale(at distance: Int) -> CGFloat {
            distance == 0 ? 1 : max(smallestScale, 1 - falloff * CGFloat(abs(distance)))
        }
    }

    /// One card's place in the overlay.
    struct Card: Equatable, Identifiable, Sendable {
        /// Its place in the row.
        var index: Int
        /// Places from the focus: negative before it, zero on it.
        var offset: Int
        /// The middle of the card.
        var center: CGPoint
        /// Its width at any one height; the slanted sides add `lean` to the box it is drawn in.
        var width: CGFloat
        var height: CGFloat
        var opacity: Double

        var id: Int { index }
        var isFocused: Bool { offset == 0 }
        /// How far the top edge stands to the right of the bottom edge.
        var lean: CGFloat { height * Metrics.slant }
        /// The box the slanted card is drawn in, centred on `center`.
        var frameSize: CGSize { CGSize(width: width + lean, height: height) }
    }

    /// Where the cards of a row of `count` sit in `container` with `focus` in the middle, in row
    /// order. The sides of neighbours are parallel, `Metrics.gap` apart. Cards run off both edges
    /// of the overlay, with one more beyond each so the next one slides in instead of appearing.
    static func layout(count: Int, focus: Int, in container: CGSize) -> [Card] {
        guard count > 0, container.width > 0, container.height > 0 else { return [] }
        let focus = min(max(focus, 0), count - 1)
        let metrics = Metrics(container: container)
        let midY = (container.height / 2).rounded()

        func card(offset: Int, centerX: CGFloat) -> Card {
            let scale = Metrics.scale(at: offset)
            let distance = abs(offset)
            return Card(
                index: focus + offset, offset: offset, center: CGPoint(x: centerX, y: midY),
                width: (offset == 0 ? metrics.focusedWidth : metrics.sideWidth * scale).rounded(),
                height: (metrics.cardHeight * scale).rounded(),
                opacity: distance <= 3 ? 1 : max(0.3, 1 - 0.18 * Double(distance - 3)))
        }

        let focused = card(offset: 0, centerX: (container.width / 2).rounded())
        var cards = [focused]
        for direction in [-1, 1] {
            var previous = focused
            for distance in 1...Metrics.reach {
                let offset = direction * distance
                guard (0..<count).contains(focus + offset) else { break }
                var next = card(offset: offset, centerX: 0)
                next.center.x = previous.center.x
                    + CGFloat(direction) * (previous.width / 2 + metrics.gap + next.width / 2)
                cards.append(next)
                // The first card wholly outside the overlay is the last one drawn on its side.
                let reach = (next.width + next.lean) / 2
                if next.center.x + reach < 0 || next.center.x - reach > container.width { break }
                previous = next
            }
        }
        return cards.sorted { $0.index < $1.index }
    }
}
