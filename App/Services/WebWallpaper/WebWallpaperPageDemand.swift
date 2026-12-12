/// What a web page asks its host for: captured audio for its audio listener, media state for its
/// media listeners, and silence for an audio listener that no captured audio reaches.
struct WebWallpaperPageDemand {
    /// What is true of the page now.
    struct Facts {
        /// The page has loaded and the host has not suspended it.
        let live: Bool
        /// The user paused the wallpaper.
        let userPaused: Bool
        /// The page registered an audio listener.
        let audioListener: Bool
        /// The page registered a media listener.
        let mediaListener: Bool
        /// The user turned Audio response on for this wallpaper.
        let audioResponse: Bool
        /// The user turned media integration on.
        let mediaIntegration: Bool
    }

    /// Captured audio. The renderer stops capturing for a wallpaper the user paused, so nothing is
    /// polled for it.
    let audio: Bool
    let media: WebWallpaperPage.MediaDemand
    /// Silence, once a second while the page plays, for an audio listener that Audio response
    /// being off keeps captured audio from.
    let feedsSilence: Bool

    static func classify(_ facts: Facts) -> WebWallpaperPageDemand {
        let feedsAudioListener = facts.live && !facts.userPaused && facts.audioListener
        let listensToMedia = facts.live && facts.mediaListener
        return WebWallpaperPageDemand(
            audio: feedsAudioListener && facts.audioResponse,
            media: WebWallpaperPage.MediaDemand(
                listening: listensToMedia, consuming: listensToMedia && facts.mediaIntegration),
            feedsSilence: feedsAudioListener && !facts.audioResponse)
    }
}
