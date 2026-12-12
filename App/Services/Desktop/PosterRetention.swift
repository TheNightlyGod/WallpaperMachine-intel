import Foundation

/// Which posters can go. On a display the census saw whole, every poster none of its desktops
/// shows goes. Anywhere else an unseen desktop may still show one, so only posters older than the
/// newest `keep` go, the newer of two written in the same second being the one whose name sorts
/// first. A referenced poster never goes, and a poster of the legacy journal, which names no
/// display, is left alone.
enum PosterRetention {
    /// The journaled posters and the census one pass took of them: the displays it looked at,
    /// those it could not see whole, because a desktop was reached only through the public API or
    /// could not be read, and the posters a desktop shows or WallpaperAgent still holds or is about
    /// to copy.
    struct Facts {
        /// Each journaled poster's file name and the display it was made for.
        let posters: [String: String?]
        /// How many of its newest posters a display the census did not see whole keeps.
        let keep: Int
        var targeted: Set<String> = []
        var incomplete: Set<String> = []
        var referenced: Set<String> = []
    }

    /// `date` answers when a poster was last written. It is asked only for the posters of a
    /// display the census did not see whole.
    static func obsolete(_ facts: Facts, date: (String) -> Date) -> [String] {
        var byDisplay: [String: [String]] = [:]
        for case let (name, display?) in facts.posters {
            byDisplay[display, default: []].append(name)
        }
        return byDisplay.flatMap { display, names in
            let seenWhole = facts.targeted.contains(display) && !facts.incomplete.contains(display)
            let candidates = seenWhole ? names : Array(names.map { (name: $0, date: date($0)) }
                .sorted { $0.date != $1.date ? $0.date > $1.date : $0.name < $1.name }
                .map(\.name).dropFirst(facts.keep))
            return candidates.filter { !facts.referenced.contains($0) }
        }
    }
}
