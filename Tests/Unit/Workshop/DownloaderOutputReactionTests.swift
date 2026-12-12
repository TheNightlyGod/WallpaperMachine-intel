import XCTest

@testable import WallpaperMachine

/// What lines of SteamCMD output do to a download through the shell stand-in on a real terminal,
/// for the reactions no other suite reaches: refusals SteamCMD words as a whole line, a sign-in
/// rejected that way, a saved sign-in refused on the line that asks for the password, and the
/// lines that stop counting once Steam has taken the sign-in.
@MainActor
final class DownloaderOutputReactionTests: DownloaderTestCase {
  /// What SteamCMD prints once it has accepted the sign-in and starts on the item.
  private let signedIn = "printf 'Waiting for user info...OK\\nDownloading item 123456 ...\\n'"

  private let deliverItem = """
    mkdir -p steamapps/workshop/content/431960/123456
    printf '{"type":"video","file":"movie.mp4"}' > steamapps/workshop/content/431960/123456/project.json
    printf 'content' > steamapps/workshop/content/431960/123456/movie.mp4
    printf 'Success. Downloaded item 123456\\n'
    """

  /// Some refusals SteamCMD words as a whole line instead of a reason in brackets. Each is judged
  /// like the reason it stands for when the transfer reports one: an item the account may not
  /// have, an item that cannot be downloaded, shared assets that cannot be installed.
  func testWholeLineRefusalsAreJudgedLikeTheReasonTheyStandFor() async throws {
    let refusals: [(assets: Bool, reason: String, lines: [String])] = [
      (false, "ERROR! Download item 123456 failed (Access Denied).", ["No subscription", "The account does not own it", "Access Denied"]),
      (false, "ERROR! Download item 123456 failed (Failure).", ["ERROR! Download item 123456", "Failed to download item 123456", "ERROR! Failed to start downloading item 123456"]),
      (true, "ERROR! Depot download failed (Failure).", ["Depot download failed", "ERROR! App 431960 state is 0x606 after update job", "Failed to install app 431960"]),
    ]
    var diagnoses: Set<String> = []
    for refusal in refusals {
      let start = refusal.assets ? "printf 'Waiting for user info...OK\\nDownloading depot 431961 ...\\n'" : signedIn
      let reference = try await endedRun("\(start)\nprintf '\(refusal.reason)\\n'\nexit 1", assets: refusal.assets)
      let expected = try XCTUnwrap(reference.errorMessage, refusal.reason)
      diagnoses.insert(expected)
      for line in refusal.lines {
        let downloader = try await endedRun("\(start)\nprintf '\(line)\\n'\nexit 1", assets: refusal.assets)
        XCTAssertEqual(downloader.errorMessage, expected, line)
        XCTAssertFalse(downloader.canRetryAuthentication, line)
        XCTAssertEqual(downloader.retryAttempt, 0, line)
      }
    }
    XCTAssertEqual(diagnoses.count, refusals.count, "Each kind of refusal keeps its own diagnosis")
  }

  /// Two of those refusals depend on the run: `Access Denied` before Steam has taken the sign-in,
  /// and a failed depot on an item's run, end nothing.
  func testRefusalsTheRunDoesNotConcernLetTheDownloadFinish() async throws {
    let root = try makeRuntime(
      """
      printf 'Access Denied\\n'
      \(signedIn)
      printf 'Depot download failed\\n'
      \(deliverItem)
      """)
    defer { try? FileManager.default.removeItem(at: root) }
    let downloader = startDownload(in: root)
    try await assertImported(downloader, in: root, itemID: "123456")
  }

  /// A rejected sign-in SteamCMD words as a whole line, with no reason in brackets, is read from
  /// that line, and what SteamCMD prints after it no longer reaches the job.
  func testASignInRejectedInAWholeLineEndsTheSignIn() async throws {
    for line in ["Invalid Password", "Invalid Login", "Account Logon Denied"] {
      let downloader = try await endedRun("printf 'Logging in user to Steam Public...\\n\(line)\\npassword: '\nexit 1")
      XCTAssertEqual(downloader.errorMessage, SteamCMDReportedFailure.credentials.message, line)
      XCTAssertTrue(downloader.canRetryAuthentication, line)
      XCTAssertNil(downloader.prompt, line)
    }
  }

  func testLoginDenialKeepsItsMeaningWhenSigningInInteractively() async throws {
    let denial = "printf 'Logging in user localtest to Steam Public...ERROR (Access Denied)\\n'"
    let cases: [(String, SteamCMDReportedFailure)] = [
      ("", .unknown),
      ("echo 'Logging in using cached credentials'; echo 'Steam Guard code:'", .steamGuard),
      ("echo 'Logging in using cached credentials'; echo 'password:'", .unknown),
    ]
    for (before, expected) in cases {
      let downloader = try await endedRun("\(before)\n\(denial)\nexit 1")
      XCTAssertEqual(downloader.errorMessage, expected.message)
      XCTAssertTrue(downloader.canRetryAuthentication)
    }
  }

  /// A saved sign-in Steam no longer takes is only a warning; when the same line already asks for
  /// the password, the job asks for it.
  func testASavedSignInRefusedOnThePasswordLineAsksForThePassword() async throws {
    let root = try makeRuntime(
      """
      printf 'Cached credentials expired. password: '
      IFS= read -r password
      printf '\\n'
      \(signedIn)
      \(deliverItem)
      """)
    defer { try? FileManager.default.removeItem(at: root) }
    let downloader = startDownload(in: root)
    do {
      try await waitUntil { downloader.prompt == .password }
      XCTAssertEqual(downloader.phase, .signingIn)
      downloader.submitSecret("local-password")
    } catch {
      await downloader.shutdown()
      throw error
    }
    try await assertImported(downloader, in: root, itemID: "123456")
  }

  /// A saved session's sign-in shows as signing in. Once Steam has taken the sign-in, lines about
  /// signing in or updating no longer move the job back from its transfer.
  func testSignInAndUpdateLinesCountOnlyUntilSteamTakesTheSignIn() async throws {
    let root = try makeRuntime(
      """
      printf 'Logging in using cached credentials\\n'
      while [ ! -f ../release-login ]; do sleep 0.02; done
      \(signedIn)
      printf 'Waiting for client config...OK\\nLogging in user to Steam Public...\\n'
      printf 'Update state (0x61) downloading, progress: 50.00\\nERROR! Download item 123456 failed (Failure).\\n'
      exit 1
      """)
    defer { try? FileManager.default.removeItem(at: root) }
    let downloader = startDownload(in: root)
    do {
      try await waitUntil { downloader.phase == .signingIn }
      XCTAssertNil(downloader.prompt)
      try Data().write(to: root.appendingPathComponent("release-login"))
    } catch {
      await downloader.shutdown()
      throw error
    }
    try await waitForStop(downloader)
    XCTAssertNotNil(downloader.errorMessage)
    XCTAssertEqual(downloader.phase, .transferring, "The transfer is the last step Steam reached")
  }

  /// The downloader once a run whose stand-in runs `script` has ended: an item's download, or the
  /// shared assets' installation.
  private func endedRun(_ script: String, assets: Bool = false) async throws -> WorkshopDownloader {
    let root = try makeRuntime(script)
    defer { try? FileManager.default.removeItem(at: root) }
    guard assets else {
      let downloader = startDownload(in: root)
      try await waitForStop(downloader)
      return downloader
    }
    let destination = root.appendingPathComponent("SceneAssets")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let downloader = WorkshopDownloader(
      sessionDirectory: root.appendingPathComponent("SteamSession"),
      runtimeProvider: ShellRuntimeProvider(), freeSpace: { _ in nil })
    downloader.installAssets(
      username: "localtest", executable: root.appendingPathComponent("runtime/steamcmd"),
      destination: destination, onInstalled: {})
    try await waitForStop(downloader)
    return downloader
  }
}
