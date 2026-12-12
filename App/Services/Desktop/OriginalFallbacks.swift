/// What each display goes back to when one of its desktops has no picture of its own to give
/// back: the picture the first of its desktops that has one shows, in the order they are listed;
/// else the picture it shows through the public API; else the first original the journal holds
/// for it; else the picture found for the first display, in display order, that has one, or the
/// journal's first original of all.
enum OriginalFallbacks {
    /// - Parameters:
    ///   - journaled: the originals the journal holds, in the order of their poster names, each
    ///     with the display it was recorded for (nil in the legacy journal).
    ///   - shown: the user's picture a desktop shows, or the original of the poster it shows; nil
    ///     when it cannot be read or is no picture to put back. Asked for each listed desktop
    ///     until its display has a picture, then for the visible desktop of each display, in
    ///     display order, that still has none.
    static func resolve(targets: [DesktopPictureTarget], journaled: [(display: String?, original: DesktopPicture)],
                        shown: (DesktopPictureTarget) -> DesktopPicture?) -> [String: DesktopPicture] {
        var originals: [String: DesktopPicture] = [:]
        for target in targets where originals[target.display] == nil {
            originals[target.display] = shown(target)
        }
        let displays = Set(targets.map(\.display)).sorted()
        for display in displays where originals[display] == nil {
            originals[display] = shown(DesktopPictureTarget(display: display, space: nil))
                ?? journaled.first { $0.display == display }?.original
        }
        let fallback = displays.compactMap { originals[$0] }.first ?? journaled.first?.original
        for display in displays where originals[display] == nil {
            originals[display] = fallback
        }
        return originals
    }
}
