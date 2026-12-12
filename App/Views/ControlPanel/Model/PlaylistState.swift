import Foundation

/// What Settings › Displays shows of one display's playlist: the saved settings and the run state
/// the scheduler keeps beside them.
struct PlaylistState: Equatable, Sendable {
  let display: String
  let playlist: DisplayPlaylist
  /// When the display changes on its own next; nil until the scheduler dates it.
  let nextChange: Date?
  /// While a change that fell due waits for the video on screen to finish: when it is made anyway.
  var clipWaitLimit: Date? = nil
  /// Why the playlist waits, either for an explicit resume or for a cleared display to be filled.
  let hold: PlaylistStore.Hold?
  var isHeld: Bool { hold != nil }
  /// Wallpapers a rotation skips for a while because they failed to load, by id.
  let skipped: [SkippedWallpaper]
  /// How many wallpapers of the display's own list are still in the library, the count the
  /// Wallpapers menu shows. The stored list also keeps ids that left it.
  let listedCount: Int
  /// The Wallpapers menu's selection.
  let source: PlaylistSourceChoice
  /// How many installed playable wallpapers currently match the Smart Playlist query.
  var smartCandidateCount: Int = 0

  struct SkippedWallpaper: Identifiable, Equatable, Sendable {
    let id: String
    let message: String
    let retryAfter: Date
  }

  /// The How often menu's selection.
  var interval: IntervalChoice { .current(for: playlist) }

  /// A held playlist is shown as paused only while it has something to resume; a playlist that is
  /// off waits for nothing.
  var showsResume: Bool { isHeld && playlist.mode != .off }

  /// What the Wallpapers menu says for the source in use: also the name Now Playing gives the
  /// rotation.
  @MainActor func sourceTitle(collections: [CollectionRow]) -> String {
    switch source {
    case .all: L("All wallpapers")
    case .favorites: L("Favorites")
    case .list: L("This display’s list (\(listedCount))")
    case .collection(let id): collections.first { $0.id == id }?.name ?? L("A collection that no longer exists")
    case .smart: L("Smart playlist")
    case .missingCollection: L("A collection that no longer exists")
    }
  }

  /// When the rotation changes next, in words.
  @MainActor var nextNote: String {
    if playlist.trigger == .unlock {
      return L("Changes when you unlock the Mac, while wallpapers are playing.")
    }
    // The deadline has passed while the video plays: the change comes when the clip ends.
    if let limit = clipWaitLimit {
      let time = Self.changeTime(limit, locale: PanelLocale.shared.locale)
      return L("When the video finishes, by \(time) at the latest.")
    }
    if let time = nextChangeText(locale: PanelLocale.shared.locale) {
      return L("Around \(time), if wallpapers are playing then.")
    }
    return L("Starts counting once wallpapers play.")
  }

  /// `nextChange` as the page worded it: the time alone when it falls today, with the short weekday
  /// otherwise, in `locale`'s language and conventions. Nil when the change is not dated.
  func nextChangeText(now: Date = Date(), locale: Locale, calendar: Calendar = .current) -> String? {
    nextChange.map { Self.changeTime($0, now: now, locale: locale, calendar: calendar) }
  }

  static func changeTime(_ date: Date, now: Date = Date(), locale: Locale, calendar: Calendar = .current) -> String {
    var calendar = calendar
    calendar.locale = locale
    let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    return calendar.isDate(date, inSameDayAs: now)
      ? date.formatted(style.hour().minute())
      : date.formatted(style.weekday(.abbreviated).hour().minute())
  }
}
