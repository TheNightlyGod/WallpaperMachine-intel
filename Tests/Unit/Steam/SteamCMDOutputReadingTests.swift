import XCTest

@testable import WallpaperMachine

final class SteamCMDOutputReadingTests: XCTestCase {
    private typealias Signal = SteamCMDOutputReading.Signal

    /// The run a line arrives in: an item or the shared assets, signing in or already signed in.
    private enum Run {
        case item, itemSignedIn, assets, assetsSignedIn

        var context: SteamCMDOutputReading.Context {
            .init(isAuthenticating: self == .item || self == .assets, isInstallingAssets: self == .assets || self == .assetsSignedIn)
        }
    }

    /// What a reading says, spelled out.
    private struct Said: Equatable {
        let signal: Signal?
        var rejectsCachedCredentials = false
        var guardMethod: WorkshopDownloader.SteamGuardChallenge?

        init(_ signal: Signal?, cached: Bool = false, method: WorkshopDownloader.SteamGuardChallenge? = nil) {
            self.signal = signal
            rejectsCachedCredentials = cached
            guardMethod = method
        }
    }

    /// A line ending in a newline is whole; any other is the unfinished end of the output. No
    /// reading at all is `nil`.
    private struct Row {
        let line: String
        let run: Run
        let said: Said?

        init(_ line: String, _ run: Run, _ said: Said?) {
            self.line = line
            self.run = run
            self.said = said
        }
    }

    func testCachedLoginDenialIsRecognizedWhenItsReasonIsComplete() {
        let context = SteamCMDOutputReading.Context(
            isAuthenticating: true, isInstallingAssets: false, attemptingSavedSignIn: true)
        let prefix = "Logging in user localtest to Steam Public...ERROR (Access"
        XCTAssertEqual(SteamCMDOutputReading(line: prefix, complete: false, context: context)?.signal, .milestone(.signingIn))
        XCTAssertEqual(SteamCMDOutputReading(line: prefix + " Denied)", complete: false, context: context)?.signal,
                       .failure(.savedSignInDenied))
    }

    private let rows: [Row] = [
        // A blank line says nothing.
        Row("\n", .item, nil),
        Row("   \t", .item, nil),
        Row("steam console client (c) valve corporation\n", .item, Said(nil)),

        // The Steam Guard method a whole line names while signing in.
        Row("a code was sent to your email address\n", .item, Said(nil, method: .emailCode)),
        Row("use the steam guard mobile authenticator\n", .item, Said(nil, method: .authenticatorCode)),
        Row("two-factor authentication is on\n", .item, Said(nil, method: .authenticatorCode)),
        Row("open your authenticator app\n", .assets, Said(nil, method: .authenticatorCode)),
        Row("check your email or the mobile app\n", .item, Said(nil, method: .emailCode)),
        Row("a code was sent to your email address", .item, Said(nil)),
        Row("a code was sent to your email address\n", .itemSignedIn, Said(nil)),

        // A saved sign-in Steam no longer takes: a fact on any line, and the end of the reading
        // unless the line also asks for the password.
        Row("cached credentials expired\n", .item, Said(.prompt(.savedSignInRejected(asksPassword: false)), cached: true)),
        Row("cached credential invalid", .itemSignedIn, Said(.prompt(.savedSignInRejected(asksPassword: false)), cached: true)),
        Row("cached credentials expired. password:", .item, Said(.prompt(.savedSignInRejected(asksPassword: true)), cached: true)),
        Row("cached credentials revoked. steam guard code:", .item, Said(.prompt(.savedSignInRejected(asksPassword: false)), cached: true)),
        Row("cached credentials invalid: login failed (invalid password)\n", .item,
            Said(.failure(.reported(reason: "invalid password", duringTransfer: false)), cached: true)),

        // A session taken over elsewhere, judged on an unfinished line too and before a reason.
        Row("logged in elsewhere\n", .item, Said(.failure(.sessionConflict))),
        Row("you logged in from another computer", .itemSignedIn, Said(.failure(.sessionConflict))),
        Row("result: loggedinelsewhere\n", .assetsSignedIn, Said(.failure(.sessionConflict))),
        Row("logged in elsewhere: failed (timeout)\n", .item, Said(.failure(.sessionConflict))),

        // A reason in brackets, judged once the bracket closes, and whether it is the transfer's.
        Row("login failed (rate limit exceeded)\n", .item, Said(.failure(.reported(reason: "rate limit exceeded", duringTransfer: false)))),
        Row("login failed (rate limit exceeded)", .item, Said(.failure(.reported(reason: "rate limit exceeded", duringTransfer: false)))),
        Row("login failed (rate limit", .item, Said(nil)),
        Row("error (no connection)\n", .item, Said(.failure(.reported(reason: "no connection", duringTransfer: false)))),
        Row("error! (service unavailable)\n", .item, Said(.failure(.reported(reason: "service unavailable", duringTransfer: false)))),
        Row("login failed (invalid password)\n", .item, Said(.failure(.reported(reason: "invalid password", duringTransfer: false)))),
        Row("error! download item 123 failed (no connection)\n", .itemSignedIn,
            Said(.failure(.reported(reason: "no connection", duringTransfer: true)))),
        Row("downloading item 123 failed (timeout)", .itemSignedIn, Said(.failure(.reported(reason: "timeout", duringTransfer: true)))),
        Row("app '431960' failed (disk write failure)\n", .assetsSignedIn,
            Said(.failure(.reported(reason: "disk write failure", duringTransfer: true)))),
        Row("app 431960 update failed (no connection)\n", .assetsSignedIn,
            Said(.failure(.reported(reason: "no connection", duringTransfer: true)))),
        Row("depot 431961 failed (timeout)\n", .assetsSignedIn, Said(.failure(.reported(reason: "timeout", duringTransfer: true)))),
        Row("error! install app failed (timeout)\n", .assetsSignedIn, Said(.failure(.reported(reason: "timeout", duringTransfer: true)))),
        Row("error! timeout downloading item 123\n", .itemSignedIn, Said(.failure(.reported(reason: "timeout", duringTransfer: true)))),
        Row("error! timeout downloading item", .itemSignedIn, Said(.transfer(.itemStarted))),

        // Failures judged only on a whole line.
        Row("error: no subscription\n", .itemSignedIn, Said(.failure(.accessDenied))),
        Row("error: no subscription", .itemSignedIn, Said(nil)),
        Row("this account does not own it\n", .itemSignedIn, Said(.failure(.accessDenied))),
        Row("access denied\n", .itemSignedIn, Said(.failure(.accessDenied))),
        Row("access denied\n", .item, Said(nil)),
        Row("error! download item 123\n", .itemSignedIn, Said(.failure(.downloadFailed))),
        Row("failed to download item 123\n", .itemSignedIn, Said(.failure(.downloadFailed))),
        Row("error! failed to start downloading item 123\n", .itemSignedIn, Said(.failure(.downloadFailed))),
        Row("depot download failed\n", .assetsSignedIn, Said(.failure(.assetInstallFailed))),
        Row("depot download failed\n", .itemSignedIn, Said(nil)),
        Row("failed to install app\n", .assetsSignedIn, Said(.failure(.assetInstallFailed))),
        Row("error! app '431960' state is 0x606 after update job\n", .assetsSignedIn, Said(.failure(.assetInstallFailed))),
        Row("error! app '431960' state is 0x606 after update job\n", .itemSignedIn, Said(.milestone(.updatingRuntime))),
        Row("invalid password\n", .item, Said(.failure(.signInRejected(line: "invalid password")))),
        Row("  Invalid Login  \n", .item, Said(.failure(.signInRejected(line: "invalid login")))),
        Row("account logon denied\n", .item, Said(.failure(.signInRejected(line: "account logon denied")))),
        Row("invalid password. password:\n", .item, Said(.failure(.signInRejected(line: "invalid password. password:")))),
        Row("invalid password. password:", .item, Said(.prompt(.password))),

        // Prompts, read before their newline arrives.
        Row("password:", .item, Said(.prompt(.password))),
        Row("steam guard co", .item, Said(nil)),
        Row("steam guard code:", .item, Said(.prompt(.guardCode(twoFactor: false)))),
        Row("two-factor code:", .item, Said(.prompt(.guardCode(twoFactor: true)))),
        Row("two-factor code:\n", .item, Said(.prompt(.guardCode(twoFactor: true)), method: .authenticatorCode)),
        Row("please confirm the login in the steam mobile app", .item, Said(.prompt(.mobileApproval))),
        Row("please confirm the login in the steam mobile app\n", .item, Said(.prompt(.mobileApproval), method: .authenticatorCode)),
        Row("confirm with steam guard", .item, Said(.prompt(.mobileApproval))),
        Row("confirm your email", .item, Said(nil)),

        // The transfer; the depot lines only on the shared assets' run, its folder cut from the
        // line as it was given.
        Row("success. downloaded item 123 to \"/tmp/x\" (100 bytes)\n", .itemSignedIn, Said(.transfer(.itemDownloaded))),
        Row("success. downloaded item 123 after downloading item 123", .item, Said(.transfer(.itemDownloaded))),
        Row("  Depot download complete : \"/Tmp/Depot\" (12 files)\n", .assetsSignedIn,
            Said(.transfer(.depotDownloaded(folder: "/Tmp/Depot")))),
        Row("depot download complete\n", .assetsSignedIn, Said(.transfer(.depotDownloaded(folder: nil)))),
        Row("depot download complete : \"/tmp/depot\"", .assetsSignedIn, Said(nil)),
        Row("depot download complete : \"/tmp/depot\"\n", .itemSignedIn, Said(nil)),
        Row("downloading depot 431961 (788 mb) ...", .assetsSignedIn, Said(.transfer(.depotStarted(size: 788 * 1024 * 1024)))),
        Row("downloading depot 431961 (241 files, 1.5 gb) ...", .assetsSignedIn,
            Said(.transfer(.depotStarted(size: 3 * 512 * 1024 * 1024)))),
        Row("downloading depot 431961\n", .assetsSignedIn, Said(.transfer(.depotStarted(size: nil)))),
        Row("downloading depot 431961 (788 mb)\n", .itemSignedIn, Said(nil)),
        Row("downloading item 123 ...", .itemSignedIn, Said(.transfer(.itemStarted))),
        Row("downloading item 123\n", .assets, Said(.transfer(.itemStarted))),

        // The steps before the transfer, whatever the run: the downloader decides which it shows.
        Row("logged in ok\n", .item, Said(.milestone(.signedIn))),
        Row("waiting for user info...ok", .item, Said(.milestone(.signedIn))),
        Row("logging in using cached credentials", .item, Said(.milestone(.usingSavedSignIn))),
        Row("logging in user 'name' to steam public...", .item, Said(.milestone(.signingIn))),
        Row("logging in user 'name' to steam public...", .itemSignedIn, Said(.milestone(.signingIn))),
        Row("waiting for client config...", .item, Said(.milestone(.signingIn))),
        Row("waiting for user info...", .item, Said(.milestone(.signingIn))),
        Row("checking for available update...", .item, Said(.milestone(.updatingRuntime))),
        Row("verifying installation...", .assetsSignedIn, Said(.milestone(.updatingRuntime))),
        Row("logged in ok, update available\n", .item, Said(.milestone(.signedIn))),
    ]

    func testEachLineReadsAsItsFirstMatchingPhrase() {
        for row in rows {
            let complete = row.line.hasSuffix("\n")
            let reading = SteamCMDOutputReading(
                line: complete ? String(row.line.dropLast()) : row.line, complete: complete, context: row.run.context)
            let said = reading.map { Said($0.signal, cached: $0.rejectsCachedCredentials, method: $0.guardMethod) }
            XCTAssertEqual(said, row.said, row.line)
        }
    }
}
