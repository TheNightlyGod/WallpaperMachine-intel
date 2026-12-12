import Foundation

/// What one line of SteamCMD's terminal output says, read in the order its phrases have always
/// been judged: two facts the line states about the sign-in, and at most one signal. It reads the
/// words alone and remembers nothing between lines, since the unfinished end of the output is read
/// again with every chunk; `Context` holds the facts about the run that change what a
/// phrase means. A reading can hold raw output, so it is never logged.
struct SteamCMDOutputReading: Equatable {
    /// A failure the line reports. What it means for the pass, and what the user is told, the
    /// downloader decides from its own state.
    enum Failure: Equatable {
        /// Steam ended the session because the account signed in somewhere else.
        case sessionConflict
        /// The reason SteamCMD gave in brackets, or a timeout downloading an item, and whether the
        /// line is about the transfer rather than the sign-in.
        case reported(reason: String, duringTransfer: Bool)
        /// Steam denied this attempt to sign in with cached credentials.
        case savedSignInDenied
        /// Steam does not let this account have the item.
        case accessDenied
        /// The Workshop item could not be downloaded.
        case downloadFailed
        /// Wallpaper Engine's shared assets could not be installed.
        case assetInstallFailed
        /// Steam rejected the password or the login; the whole line says how.
        case signInRejected(line: String)
    }

    /// What Steam waits for the person to do, and a saved sign-in it no longer takes.
    enum Prompt: Equatable {
        /// The saved sign-in was refused, and whether the same line already asks for the password.
        case savedSignInRejected(asksPassword: Bool)
        case password
        /// A Steam Guard code; only "two-factor code:" itself names the authenticator.
        case guardCode(twoFactor: Bool)
        /// Steam waits for the sign-in to be approved in its mobile app.
        case mobileApproval
    }

    /// A step of the session before any content moves.
    enum Milestone: Equatable {
        case updatingRuntime, signingIn, usingSavedSignIn, signedIn
    }

    /// The start or the end of the transfer, of the item or of the shared assets' depot.
    enum Transfer: Equatable {
        case itemStarted
        /// The size SteamCMD gives the depot, when it gives one.
        case depotStarted(size: Int64?)
        case itemDownloaded
        /// The folder SteamCMD names for the finished depot, as it printed it.
        case depotDownloaded(folder: String?)
    }

    enum Signal: Equatable {
        case failure(Failure)
        case prompt(Prompt)
        case milestone(Milestone)
        case transfer(Transfer)
    }

    /// What a phrase depends on in the run: `access denied` blames the item only once the sign-in is
    /// accepted, and only the shared assets' run reads depot lines.
    struct Context {
        var isAuthenticating: Bool
        var isInstallingAssets: Bool
        var attemptingSavedSignIn = false
    }

    /// The line says a saved sign-in no longer works: invalid, expired or revoked cached credentials.
    let rejectsCachedCredentials: Bool
    /// The Steam Guard method a whole line names while the run signs in, which a later bare code
    /// prompt is read by: the prompt's own words do not say.
    let guardMethod: WorkshopDownloader.SteamGuardChallenge?
    let signal: Signal?

    /// A blank line says nothing and has no reading. `complete` is false for the unfinished end of
    /// the output so far: prompts have to be recognised before their newline arrives, but a failure
    /// line is judged only once it is whole, since what follows `failed` decides whether the
    /// connection or the purchase is to blame.
    init?(line: String, complete: Bool, context: Context) {
        guard let words = Words(line: line, complete: complete, context: context) else { return nil }
        rejectsCachedCredentials = words.rejectsCachedCredentials
        guardMethod = complete && context.isAuthenticating ? words.guardMethod : nil
        signal = words.signal
    }
}

/// One line of output, and what each family of SteamCMD's phrases makes of it.
private struct Words {
    /// The line as it was given, which the finished depot's folder is cut from.
    let line: String
    /// The line trimmed and lowercased, which every other phrase is matched against.
    let text: String
    let complete: Bool
    let context: SteamCMDOutputReading.Context
    /// Read once: it is a fact of the reading and also decides its signal.
    let rejectsCachedCredentials: Bool

    private static let failurePattern = try! NSRegularExpression(pattern: #"(?:failed|error!?)\s*\(([^)\r\n]+)\)"#)
    /// "Depot download complete : "<folder>" (…)": the folder, as SteamCMD prints it.
    private static let depotFolderPattern = try! NSRegularExpression(pattern: #""([^"]+)""#)
    /// "Downloading depot 431961 (788 MB) ..." or "(241 files, 788 MB)": the size Steam gives it.
    private static let depotSizePattern = try! NSRegularExpression(pattern: #"downloading depot \d+ \((?:[^)]*,\s*)?(\d+(?:\.\d+)?)\s*(kb|mb|gb)\)"#)
    /// The words that put a reported failure in the transfer rather than the sign-in.
    private static let transferWords = [
        "download item", "downloading item", "app '431960'", "app 431960", "depot", "start downloading item", "install app",
    ]

    init?(line: String, complete: Bool, context: SteamCMDOutputReading.Context) {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        self.line = line
        self.text = text
        self.complete = complete
        self.context = context
        rejectsCachedCredentials = text.contains("cached credential")
            && ["invalid", "expired", "revoked"].contains { text.contains($0) }
    }

    var guardMethod: WorkshopDownloader.SteamGuardChallenge? {
        if text.contains("email") { return .emailCode }
        return mentions(["mobile", "two-factor", "authenticator"]) ? .authenticatorCode : nil
    }

    /// Failures come first, then a saved sign-in Steam no longer takes, prompts, the transfer and
    /// the steps before it.
    var signal: SteamCMDOutputReading.Signal? {
        if let failure { return .failure(failure) }
        // A saved sign-in Steam no longer takes is only a warning: the same process goes on to ask
        // for the password itself.
        if rejectsCachedCredentials { return .prompt(.savedSignInRejected(asksPassword: text.hasSuffix("password:"))) }
        if let prompt { return .prompt(prompt) }
        if let transfer { return .transfer(transfer) }
        return milestone.map { .milestone($0) }
    }

    /// A reason is judged once its closing bracket is there, the rest of the failures only once
    /// their line is whole.
    private var failure: SteamCMDOutputReading.Failure? {
        if mentions(["logged in elsewhere", "logged in from another", "loggedinelsewhere"]) { return .sessionConflict }
        if let reason { return reportedFailure(reason) }
        return complete ? wholeLineFailure : nil
    }

    private func reportedFailure(_ reason: String) -> SteamCMDOutputReading.Failure {
        if context.attemptingSavedSignIn, text.hasPrefix("logging in user "), reason == "access denied" {
            return .savedSignInDenied
        }
        return .reported(reason: reason, duringTransfer: mentions(Self.transferWords))
    }

    /// The parenthesised reason SteamCMD gives a failure, such as `Timeout` in `failed (Timeout)`, or
    /// a timeout downloading an item, which it reports without brackets.
    private var reason: String? {
        if let match = Self.failurePattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 1), in: text) {
            return String(text[range])
        }
        return text.contains("error! timeout downloading item ") ? "timeout" : nil
    }

    private var wholeLineFailure: SteamCMDOutputReading.Failure? {
        if mentions(["no subscription", "does not own"]) { return .accessDenied }
        if !context.isAuthenticating, text.contains("access denied") { return .accessDenied }
        if mentions(["error! download item", "failed to download", "error! failed to start downloading item"]) {
            return .downloadFailed
        }
        if context.isInstallingAssets, mentions(["depot download failed", "error! app", "failed to install app"]) {
            return .assetInstallFailed
        }
        return mentions(["invalid password", "invalid login", "account logon denied"]) ? .signInRejected(line: text) : nil
    }

    private var prompt: SteamCMDOutputReading.Prompt? {
        if text.hasSuffix("password:") { return .password }
        if text.hasSuffix("code:") { return .guardCode(twoFactor: text.hasSuffix("two-factor code:")) }
        if text.contains("confirm"), mentions(["mobile", "steam guard"]) { return .mobileApproval }
        return nil
    }

    /// The depot lines count on the shared assets' run only.
    private var transfer: SteamCMDOutputReading.Transfer? {
        if text.contains("success. downloaded item") { return .itemDownloaded }
        if context.isInstallingAssets, complete, text.hasPrefix("depot download complete") {
            let folder = Self.depotFolderPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
                .flatMap { Range($0.range(at: 1), in: line) }
                .map { String(line[$0]) }
            return .depotDownloaded(folder: folder)
        }
        if context.isInstallingAssets, text.hasPrefix("downloading depot") {
            return .depotStarted(size: Self.depotSize(in: text))
        }
        return text.contains("downloading item") ? .itemStarted : nil
    }

    /// The depot size in a lowercased "downloading depot" line, in bytes; nil when it names none.
    private static func depotSize(in text: String) -> Int64? {
        guard let match = depotSizePattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numberRange = Range(match.range(at: 1), in: text), let unitRange = Range(match.range(at: 2), in: text),
              let number = Double(text[numberRange]), number > 0 else { return nil }
        let scale: Double = switch text[unitRange] { case "kb": 1024; case "mb": 1024 * 1024; default: 1024 * 1024 * 1024 }
        // A size beyond a pebibyte is a bad line, not a depot.
        return Int64(min(number * scale, Double(1 << 50)))
    }

    private var milestone: SteamCMDOutputReading.Milestone? {
        if mentions(["logged in ok", "waiting for user info...ok"]) { return .signedIn }
        if text.contains("logging in using cached credentials") { return .usingSavedSignIn }
        if mentions(["logging in", "waiting for client config", "waiting for user info"]) { return .signingIn }
        return mentions(["update", "verifying installation"]) ? .updatingRuntime : nil
    }

    private func mentions(_ phrases: [String]) -> Bool { phrases.contains { text.contains($0) } }
}
