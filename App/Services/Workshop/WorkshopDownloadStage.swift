/// Prerequisites are resolved in this order; a request reports the first one it still needs.
enum WorkshopDownloadStage: String, Sendable {
    case setup, account, resources, ready

    /// What is known of a download request before its stage is decided.
    struct Facts {
        /// A QR sign-in serves the request: the app's own Steam client downloads it, not SteamCMD.
        let signedInWithQR: Bool
        /// The queue refused the request; only a fresh continuation may retry it.
        let refused: Bool
        /// The request names an account.
        let hasAccount: Bool
        /// The user consented to download Wallpaper Engine's shared assets.
        let includesResources: Bool
    }

    /// The stage of a request with `facts`. `needsSetup` answers whether SteamCMD is missing or
    /// its setup is busy, and `needsResources` whether the request needs the shared assets. Both
    /// read observed state, so each is asked only when its answer decides the stage: the setup only
    /// without a QR sign-in, the shared assets only for a request without consent that nothing
    /// before them stopped.
    static func classify(
        _ facts: Facts, needsSetup: () -> Bool, needsResources: () -> Bool
    ) -> WorkshopDownloadStage {
        // Signed in with a QR code: no SteamCMD to set up and no account name to type.
        if !facts.signedInWithQR {
            if needsSetup() { return .setup }
            if !facts.hasAccount { return .account }
        }
        // A request the queue refused waits on the dialog, whose account stage continues it.
        if facts.refused { return .account }
        if !facts.includesResources, needsResources() { return .resources }
        return .ready
    }
}
