import XCTest
@testable import WallpaperMachine

/// Workshop downloads signed in with a QR code: the app's own Steam client, a scripted Steam,
/// the real queue and the real import into a temporary library.
@MainActor
final class NativeWorkshopDownloadTests: DownloaderTestCase {
  private let itemID: UInt64 = 3_521_337_568

  private func item() -> WorkshopItem {
    WorkshopItem(
      id: String(itemID), title: "Lucy", creator: "Test", summary: "", previewURL: nil,
      tags: ["Video"], size: 0, subscriptions: 0)
  }

  private func makeRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("NativeDownload-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Library"), withIntermediateDirectories: true)
    return root
  }

  func testAQRSignedInDownloadArrivesInTheLibraryWithoutAnyPrompt() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: [
      "project.json": Data(#"{"type":"video","file":"movie.mp4"}"#.utf8),
      "movie.mp4": Data("frames".utf8),
    ])
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()))
    await session.restore()
    let manager = WorkshopDownloadManager(
      sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
      downloadRegion: { .steamsChoice })
    var imported = false
    manager.startNative(item: item(), session: session, library: root.appendingPathComponent("Library")) {
      imported = true
    }
    let job = try XCTUnwrap(manager.download(for: String(itemID)))
    XCTAssertNil(job.steamCMD, "a QR sign-in never starts SteamCMD")
    try await waitUntil { !manager.isRunning }

    XCTAssertNil(job.errorMessage)
    XCTAssertTrue(job.worker.completedSuccessfully)
    XCTAssertTrue(imported)
    XCTAssertNil(job.worker.prompt)
    let folder = root.appendingPathComponent("Library/\(itemID)")
    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("movie.mp4")), Data("frames".utf8))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
      .filter { $0.hasPrefix(WorkshopDownloader.stagingPrefix) }
    XCTAssertEqual(leftovers, [], "staging is removed once the item is in the library")
  }

  func testAManifestHTTPFailureIdentifiesTheJobAndServerWithoutSavingItsRequestCode() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: [:], failingHost: "cdn.test")
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()))
    await session.restore()
    let manager = WorkshopDownloadManager(
      sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
      downloadRegion: { .steamsChoice })

    manager.startNative(item: item(), session: session, library: root.appendingPathComponent("Library")) {
      XCTFail("a failed manifest must not be imported")
    }
    try await waitUntil { !manager.isRunning }

    let output = try XCTUnwrap(manager.failureLog.read())
    XCTAssertTrue(output.contains(String(itemID)))
    XCTAssertTrue(output.contains("transferring"))
    XCTAssertTrue(output.contains("manifest"))
    XCTAssertTrue(output.contains("cdn.test"))
    XCTAssertTrue(output.contains("503"))
    XCTAssertFalse(output.contains("999"), "the manifest request code must not reach the failure log")
  }

  func testDownloadsShareOneSteamConnection() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: [
      "project.json": Data(#"{"type":"video","file":"movie.mp4"}"#.utf8), "movie.mp4": Data("frames".utf8),
    ])
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()))
    await session.restore()
    _ = try await session.contentClient()
    _ = try await session.contentClient()
    XCTAssertEqual(steam.connectionsOpened, 1)
    session.release()
    session.release()
  }

  func testASignInSteamNoLongerAcceptsIsForgottenAndTheJobSaysSo() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: ["project.json": Data("{}".utf8)])
    steam.logOnResult = 5
    let store = MemorySteamTokenStore(SteamTestToken.token())
    let session = steam.session(store: store)
    await session.restore()
    let manager = WorkshopDownloadManager(
      sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
      downloadRegion: { .steamsChoice })
    manager.startNative(item: item(), session: session, library: root.appendingPathComponent("Library")) {}
    let job = try XCTUnwrap(manager.download(for: String(itemID)))
    try await waitUntil { !manager.isRunning }

    XCTAssertEqual(job.errorMessage, SteamNativeSession.Failure.signInExpired.localizedDescription)
    XCTAssertFalse(session.isSignedIn)
    XCTAssertNil(store.token, "a token Steam refused is removed from the keychain")
  }

  /// A logon Steam refuses for too many sign-ins pauses the downloads still waiting: each would
  /// open another logon and meet the same refusal. The sign-in itself is still good.
  func testARateLimitedLogOnPausesTheDownloadsStillWaiting() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: [:])
    steam.logOnResult = 84
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()))
    await session.restore()
    let manager = WorkshopDownloadManager(
      sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
      maximumConcurrentDownloads: 1, downloadRegion: { .steamsChoice })
    let next = WorkshopItem(
      id: String(itemID + 1), title: "Next", creator: "Test", summary: "", previewURL: nil,
      tags: ["Video"], size: 0, subscriptions: 0)
    for requested in [item(), next] {
      manager.startNative(item: requested, session: session, library: root.appendingPathComponent("Library")) {}
    }
    let first = try XCTUnwrap(manager.download(for: String(itemID)))
    let waiting = try XCTUnwrap(manager.download(for: next.id))
    try await waitUntil { !manager.isRunning }

    XCTAssertEqual(first.errorMessage, NativeWorkshopDownloader.message(for: SteamCMConnection.Failure.logOnRefused(eresult: 84)))
    XCTAssertTrue(waiting.isPaused)
    XCTAssertEqual(steam.connectionsOpened, 1, "no further logon after Steam's limit")
    XCTAssertTrue(session.isSignedIn, "a rate limit is no reason to forget the sign-in")
  }

  func testDownloadsWaitingOnTheSameLogOnAllLearnTheSignInExpired() async throws {
    let steam = try FakeSteam(item: itemID, files: [:])
    steam.logOnResult = 5
    let store = MemorySteamTokenStore(SteamTestToken.token())
    let session = steam.session(store: store)
    await session.restore()

    // Both start before either logon answers, so the second joins the first.
    let downloads = [Task { try await session.contentClient() }, Task { try await session.contentClient() }]
    for download in downloads {
      do {
        _ = try await download.value
        XCTFail("expected the refusal")
      } catch {
        XCTAssertEqual(error as? SteamNativeSession.Failure, .signInExpired)
      }
    }
    XCTAssertEqual(steam.connectionsOpened, 1, "the second download joined the first logon")
    XCTAssertNil(store.token)
  }

  func testAPausedDownloadStopsWaitingForASilentLogOn() async throws {
    let steam = try FakeSteam(item: itemID, files: [:])
    steam.answersLogOn = false
    // Steam never answers and the logon gives up only after a minute, far beyond `waitUntil`'s
    // five seconds: only the cancellation can end the wait in time.
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()), timeout: .seconds(60))
    await session.restore()

    let waiting = Task { try await session.contentClient() }
    try await waitUntil { steam.connectionsOpened == 1 }
    waiting.cancel()
    var outcome: Result<SteamContentClient, any Error>?
    Task { outcome = await waiting.result }
    try await waitUntil { outcome != nil }

    XCTAssertThrowsError(try outcome?.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    XCTAssertTrue(session.isSignedIn, "a paused download is no reason to forget the sign-in")
  }

  func testAQRApprovalThatArrivesAfterCancellingIsNotAdopted() async throws {
    let steam = try FakeSteam(item: itemID, files: [:])
    steam.api.reply("BeginAuthSessionViaQR", Self.challenge())
    var approved = SteamProto.Writer()
    approved.string(3, SteamTestToken.jwt())
    approved.string(6, "someone")
    steam.api.reply("PollAuthSessionStatus", approved)
    steam.api.hold("PollAuthSessionStatus")
    let store = MemorySteamTokenStore()
    let session = steam.session(store: store)

    session.beginQRSignIn()
    let attempt = try XCTUnwrap(session.qrTask)
    defer { steam.api.release("PollAuthSessionStatus") }
    try await waitUntil { steam.api.isWaiting("PollAuthSessionStatus") }
    session.cancelQRSignIn()
    steam.api.release("PollAuthSessionStatus")
    // The attempt has ended once the approval came back to it.
    await attempt.value

    XCTAssertFalse(session.isSignedIn)
    XCTAssertNil(store.token, "a code closed on screen never signs in")
    XCTAssertEqual(session.qr, .idle)
  }

  func testASignOutDuringTheKeychainReadIsNotUndoneByIt() async throws {
    let steam = try FakeSteam(item: itemID, files: [:])
    let store = GatedSteamTokenStore(SteamTestToken.token())
    let session = steam.session(store: store)

    let restoring = Task { await session.restore() }
    // Opened however the test ends, so a failed wait never leaves the read suspended.
    defer { store.gate.open() }
    try await waitUntil { store.isReading }
    try session.signOut()
    store.gate.open()
    await restoring.value

    XCTAssertFalse(session.isSignedIn, "the read began before the sign-out, which is the newer word")
  }

  func testATokenTheKeychainWillNotDeleteIsEmptiedSoNoLaunchRestoresIt() async throws {
    // macOS refuses to delete an item another build saved but lets its data change.
    let keychain = MemoryKeychain()
    let service = KeychainSteamClientTokenStore.service, account = KeychainSteamClientTokenStore.account
    keychain.holdItemSavedByAnotherBuild(service: service, account: account, data: Data("{}".utf8))

    try KeychainSteamClientTokenStore(calls: keychain).remove()

    XCTAssertEqual(keychain.data(service: service, account: account), Data(), "nothing a launch could restore is left")
  }

  func testALogOutTheKeychainRefusesKeepsTheSignInAndSaysSo() async throws {
    // macOS refuses to delete an item another build saved, and here to change it as well.
    let keychain = MemoryKeychain()
    keychain.holdItemSavedByAnotherBuild(
      service: KeychainSteamClientTokenStore.service, account: KeychainSteamClientTokenStore.account, data: Data("{}".utf8))
    keychain.refuseUpdates(with: errSecInteractionNotAllowed)
    XCTAssertThrowsError(try KeychainSteamClientTokenStore(calls: keychain).remove())

    let steam = try FakeSteam(item: itemID, files: [:])
    let session = steam.session(store: KeptSteamTokenStore(SteamTestToken.token()))
    await session.restore()
    XCTAssertThrowsError(try session.signOut())
    XCTAssertTrue(session.isSignedIn, "the token the next launch would restore is still there")
  }

  func testAQRCodeStartedDuringTheKeychainReadIsNotOvertakenByIt() async throws {
    let steam = try FakeSteam(item: itemID, files: [:])
    let store = GatedSteamTokenStore(SteamTestToken.token())
    let session = steam.session(store: store)

    let restoring = Task { await session.restore() }
    // Opened however the test ends, so a failed wait never leaves the read suspended.
    defer { store.gate.open() }
    try await waitUntil { store.isReading }
    session.beginQRSignIn()
    store.gate.open()
    await restoring.value

    XCTAssertFalse(session.isSignedIn, "the code on screen, not the old account, decides the sign-in")
    session.cancelQRSignIn()
  }

  func testChangeAccountLeavesAQRSignedDownloadAlone() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: [:])
    steam.answersLogOn = false
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()), timeout: .seconds(60))
    await session.restore()
    let downloader = WorkshopDownloadManager(
      sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
      downloadRegion: { .steamsChoice })
    let store = WorkshopStore(
      downloader: downloader, supportDirectory: root, defaults: try TemporaryDefaults.make(for: self).defaults,
      runtimeProvider: ShellRuntimeProvider(), nativeSession: session)
    downloader.startNative(item: item(), session: session, library: root.appendingPathComponent("Library")) {}
    let job = try XCTUnwrap(downloader.download(for: String(itemID)))

    await store.changeDownloadAccount(id: job.id)

    XCTAssertTrue(job.isPending, "the job goes on signing in")
    XCTAssertTrue(store.downloadRequests.isEmpty, "no refused request asks for an account the QR sign-in ignores")
    downloader.cancel(job)
    try await waitUntil { !downloader.isRunning }
    await store.steamCMDSetup.shutdown()
  }

  func testASteamCMDPartialDownloadGoesOnlyOnceTheNativeJobIsQueued() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: [
      "project.json": Data(#"{"type":"video","file":"movie.mp4"}"#.utf8), "movie.mp4": Data("frames".utf8),
    ])
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()))
    await session.restore()
    let queue = root.appendingPathComponent("Queue")
    let checkpoint = queue.appendingPathComponent(String(itemID))
    try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
    func manager() -> WorkshopDownloadManager {
      let manager = WorkshopDownloadManager(
        sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
        downloadRegion: { .steamsChoice })
      manager.configurePersistence(at: queue)
      return manager
    }

    // A queue that is shutting down takes no job, so SteamCMD's partial download stays.
    let closing = manager()
    await closing.shutdown()
    closing.startNative(item: item(), session: session, library: root.appendingPathComponent("Library")) {}
    XCTAssertNil(closing.download(for: String(itemID)))
    XCTAssertTrue(FileManager.default.fileExists(atPath: checkpoint.path))

    let open = manager()
    open.startNative(item: item(), session: session, library: root.appendingPathComponent("Library")) {}
    XCTAssertNotNil(open.download(for: String(itemID)))
    XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path), "the native job starts over without it")
    try await waitUntil { !open.isRunning }
  }

  private static func challenge() -> SteamProto.Writer {
    var challenge = SteamProto.Writer()
    challenge.varint(1, 7)
    challenge.string(2, "https://s.team/q/1/7")
    challenge.bytes(3, Data([1]))
    challenge.fixed32(4, Float(1).bitPattern)
    return challenge
  }

  func testAnAccountWithoutWallpaperEngineIsToldSoBeforeAnyContentIsFetched() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: ["project.json": Data("{}".utf8)])
    steam.depotKeyResult = 15
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()))
    await session.restore()
    let manager = WorkshopDownloadManager(
      sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
      downloadRegion: { .steamsChoice })
    manager.startNative(item: item(), session: session, library: root.appendingPathComponent("Library")) {}
    let job = try XCTUnwrap(manager.download(for: String(itemID)))
    try await waitUntil { !manager.isRunning }

    XCTAssertEqual(job.worker.wallpaperEngineOwnership, .notOwned)
    XCTAssertFalse(job.worker.completedSuccessfully)
    XCTAssertEqual(steam.fetcher.requests, [], "neither the manifest nor a chunk is fetched")
  }

  func testAQRSignInLetsARequestRefusedForItsAccountGoAgain() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: [:])
    var challenge = SteamProto.Writer()
    challenge.varint(1, 7)
    challenge.string(2, "https://s.team/q/1/7")
    challenge.bytes(3, Data([1]))
    challenge.fixed32(4, Float(1).bitPattern)
    steam.api.reply("BeginAuthSessionViaQR", challenge)
    var approved = SteamProto.Writer()
    approved.string(3, SteamTestToken.jwt())
    approved.string(6, "someone")
    steam.api.reply("PollAuthSessionStatus", approved)
    let session = steam.session(store: MemorySteamTokenStore())
    let requests = root.appendingPathComponent("Downloads/workshop-requests.json")
    try FileManager.default.createDirectory(at: requests.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode([
      WorkshopDownloadRequest(
        id: String(itemID), item: item(), account: "", rememberSession: true, includesResources: false,
        refused: true)
    ]).write(to: requests)
    let store = WorkshopStore(
      downloader: WorkshopDownloadManager(
        sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
        downloadRegion: { .steamsChoice }),
      supportDirectory: root, defaults: try TemporaryDefaults.make(for: self).defaults,
      runtimeProvider: ShellRuntimeProvider(), nativeSession: session)

    session.beginQRSignIn()
    try await waitUntil { session.isSignedIn }

    let request = try XCTUnwrap(store.downloadRequests.first)
    XCTAssertFalse(request.refused, "the QR sign-in answers what the account form was waiting for")
    XCTAssertEqual(store.stage(for: request), .ready)
    await store.steamCMDSetup.shutdown()
  }

  func testNativeFailuresReadAsAFewPlainPhrases() {
    let unreachable = NativeWorkshopDownloader.message(for: URLError(.notConnectedToInternet))
    XCTAssertEqual(NativeWorkshopDownloader.message(for: SteamCMConnection.Failure.timedOut("the sign-in")), unreachable)
    XCTAssertEqual(NativeWorkshopDownloader.message(for: SteamWebAPIError(method: "x", status: 502, eresult: nil)), unreachable)

    let unavailable = NativeWorkshopDownloader.message(for: SteamContentClient.Failure.itemUnavailable(1, eresult: 9))
    XCTAssertEqual(NativeWorkshopDownloader.message(for: SteamContentClient.Failure.wrongApp(1, app: 480)), unavailable)
    XCTAssertEqual(NativeWorkshopDownloader.message(for: SteamContentClient.Failure.notDepotContent(1)), unavailable)

    let servers = NativeWorkshopDownloader.message(for: SteamContentClient.Failure.noContentServers)
    XCTAssertEqual(
      NativeWorkshopDownloader.message(for: SteamContentClient.Failure.http(status: 503, url: URL(string: "https://cdn.test/")!)),
      servers)

    let mismatch = NativeWorkshopDownloader.message(for: SteamContentClient.Failure.chunkMismatch("ab"))
    XCTAssertEqual(NativeWorkshopDownloader.message(for: SteamProto.DecodingError(reason: "bad")), mismatch)

    XCTAssertEqual(
      NativeWorkshopDownloader.message(
        for: SteamCMConnection.Failure.requestFailed(SteamContentClient.itemDetailsMethod, eresult: 9)),
      unavailable)
    XCTAssertEqual(
      NativeWorkshopDownloader.message(
        for: SteamCMConnection.Failure.requestFailed("the manifest request code", eresult: 2)),
      servers)

    // Steam answered, so none of these is the internet connection's fault.
    let limited = NativeWorkshopDownloader.message(for: SteamCMConnection.Failure.logOnRefused(eresult: 84))
    let refused = NativeWorkshopDownloader.message(for: SteamCMConnection.Failure.logOnRefused(eresult: 2))
    let ended = NativeWorkshopDownloader.message(for: SteamCMConnection.Failure.loggedOff(eresult: 6))

    let phrases = [unreachable, unavailable, servers, mismatch, limited, refused, ended]
    XCTAssertEqual(Set(phrases).count, phrases.count)
    for message in phrases {
      XCTAssertFalse(message.contains("EResult"), message)
    }
    XCTAssertTrue(NativeWorkshopDownloader.meansNotOwned(
      SteamCMConnection.Failure.requestFailed(SteamContentClient.depotKeyRequest, eresult: 15)))
    XCTAssertFalse(NativeWorkshopDownloader.meansNotOwned(
      SteamCMConnection.Failure.requestFailed(SteamContentClient.depotKeyRequest, eresult: 84)),
      "a rate limit says nothing about ownership")
    XCTAssertFalse(NativeWorkshopDownloader.meansNotOwned(
      SteamCMConnection.Failure.requestFailed(SteamContentClient.depotKeyRequest, eresult: 2)),
      "a plain Fail, or a reply without a result, proves nothing about ownership")
    XCTAssertFalse(NativeWorkshopDownloader.meansNotOwned(
      SteamCMConnection.Failure.requestFailed(SteamContentClient.itemDetailsMethod, eresult: 15)))
    XCTAssertTrue(
      NativeWorkshopDownloader.message(for: SteamCMConnection.Failure.requestFailed("the depot key", eresult: 15))
        .contains("does not own Wallpaper Engine"))
    XCTAssertTrue(
      NativeWorkshopDownloader.message(for: SteamContentClient.Failure.insufficientSpace(needed: 2_000_000_000, available: 1_000))
        .hasPrefix("Not enough free disk space"))
    XCTAssertEqual(NativeWorkshopDownloader.message(for: SteamNativeSession.Failure.signInExpired),
                   SteamNativeSession.Failure.signInExpired.localizedDescription)
  }

  func testAQRSignInSkipsSteamCMDSetupAndTheAccountName() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let steam = try FakeSteam(item: itemID, files: [:])
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()))
    await session.restore()
    let store = WorkshopStore(
      downloader: WorkshopDownloadManager(
        sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
        downloadRegion: { .steamsChoice }),
      supportDirectory: root, defaults: try TemporaryDefaults.make(for: self).defaults,
      runtimeProvider: ShellRuntimeProvider(), nativeSession: session)
    let request = WorkshopDownloadRequest(
      id: String(itemID), item: item(), account: "", rememberSession: true, includesResources: false)
    XCTAssertNil(store.steamCMDSetup.selectedRuntime)
    XCTAssertEqual(store.stage(for: request), .ready)

    try session.signOut()
    XCTAssertEqual(store.stage(for: request), .setup, "without the QR sign-in, SteamCMD is needed again")
    await store.steamCMDSetup.shutdown()
  }

  /// The prerequisite every request in `stageRows` waits for on one real store, in each state of
  /// `stageColumns` in turn.
  func testARequestWaitsForTheFirstPrerequisiteItStillNeeds() async throws {
    XCTAssertEqual(Set(Self.stageRows.map { Self.name($0.request) }).count, Self.stageRows.count, "every request, once")
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = try makeRuntime("exit 0")
    defer { try? FileManager.default.removeItem(at: runtime) }
    let executable = runtime.appendingPathComponent("runtime/steamcmd")
    let steam = try FakeSteam(item: itemID, files: [:])
    let session = steam.session(store: MemorySteamTokenStore(SteamTestToken.token()))
    let store = WorkshopStore(
      downloader: WorkshopDownloadManager(
        sessionDirectory: root.appendingPathComponent("SteamSession"), runtimeProvider: ShellRuntimeProvider(),
        downloadRegion: { .steamsChoice }),
      supportDirectory: root, defaults: try TemporaryDefaults.make(for: self).defaults,
      runtimeProvider: ShellRuntimeProvider(), sceneAssetsAvailable: { _ in false }, nativeSession: session)

    assertStages(of: store, column: 0)
    await session.restore()
    assertStages(of: store, column: 1)
    store.steamCMDSetup.selectExisting(at: executable)
    try await waitUntil { store.steamCMDSetup.selectedRuntime != nil && !store.steamCMDSetup.isBusy }
    assertStages(of: store, column: 2)
    try session.signOut()
    assertStages(of: store, column: 3)
    // Checking the runtime again keeps it selected, and the setup is busy until the check runs.
    store.steamCMDSetup.selectExisting(at: executable)
    XCTAssertTrue(store.steamCMDSetup.isBusy && store.steamCMDSetup.selectedRuntime != nil)
    assertStages(of: store, column: 4)
    try await waitUntil { !store.steamCMDSetup.isBusy }
    await store.steamCMDSetup.shutdown()
  }

  /// The states the store is brought through, in this order: the columns of `stageRows`.
  private static let stageColumns = [
    "no QR sign-in and no SteamCMD", "a QR sign-in and no SteamCMD", "a QR sign-in and SteamCMD",
    "SteamCMD and no QR sign-in", "SteamCMD checked again and no QR sign-in",
  ]

  private static let video = WorkshopItem(
    id: "222", title: "Video", creator: "Test", summary: "", previewURL: nil, tags: ["Video"], size: 0,
    subscriptions: 0)
  /// The shared assets are missing, so it needs them.
  private static let scene = WorkshopItem(
    id: "111", title: "Scene", creator: "Test", summary: "", previewURL: nil, tags: ["Scene"], size: 0,
    subscriptions: 0)

  /// Every combination of a refused request, an account name, consent to the shared assets and an
  /// item that needs them; then an account name of blanks, and the shared assets themselves.
  private static let stageRows: [(request: WorkshopDownloadRequest, stages: [WorkshopDownloadStage])] = [
    (request(video), [.setup, .ready, .ready, .ready, .setup]),
    (request(video, consent: true), [.setup, .ready, .ready, .ready, .setup]),
    (request(video, account: ""), [.setup, .ready, .ready, .account, .setup]),
    (request(video, account: "", consent: true), [.setup, .ready, .ready, .account, .setup]),
    (request(video, refused: true), [.setup, .account, .account, .account, .setup]),
    (request(video, refused: true, consent: true), [.setup, .account, .account, .account, .setup]),
    (request(video, account: "", refused: true), [.setup, .account, .account, .account, .setup]),
    (request(video, account: "", refused: true, consent: true), [.setup, .account, .account, .account, .setup]),
    (request(scene), [.setup, .resources, .resources, .resources, .setup]),
    (request(scene, consent: true), [.setup, .ready, .ready, .ready, .setup]),
    (request(scene, account: ""), [.setup, .resources, .resources, .account, .setup]),
    (request(scene, account: "", consent: true), [.setup, .ready, .ready, .account, .setup]),
    (request(scene, refused: true), [.setup, .account, .account, .account, .setup]),
    (request(scene, refused: true, consent: true), [.setup, .account, .account, .account, .setup]),
    (request(scene, account: "", refused: true), [.setup, .account, .account, .account, .setup]),
    (request(scene, account: "", refused: true, consent: true), [.setup, .account, .account, .account, .setup]),
    (request(video, account: " \n"), [.setup, .ready, .ready, .account, .setup]),
    (request(nil), [.setup, .resources, .resources, .resources, .setup]),
    (request(nil, consent: true), [.setup, .ready, .ready, .ready, .setup]),
  ]

  /// A request for `item`, or for the shared assets without one.
  private static func request(
    _ item: WorkshopItem?, account: String = "someone", refused: Bool = false, consent: Bool = false
  ) -> WorkshopDownloadRequest {
    WorkshopDownloadRequest(
      id: item?.id ?? WorkshopStore.sceneAssetsRequestID, item: item, account: account, rememberSession: true,
      includesResources: consent, refused: refused)
  }

  private static func name(_ request: WorkshopDownloadRequest) -> String {
    let item = request.item.map { "a \($0.kind.rawValue.lowercased())" } ?? "the shared assets"
    return "\(item), account \(request.account.debugDescription), refused \(request.refused), "
      + "consent \(request.includesResources)"
  }

  private func assertStages(of store: WorkshopStore, column: Int, line: UInt = #line) {
    for row in Self.stageRows {
      XCTAssertEqual(
        store.stage(for: row.request), row.stages[column], "\(Self.stageColumns[column]): \(Self.name(row.request))",
        line: line)
    }
  }

  func testAnApprovedQRSignInIsSavedAndAnExpiredOneIsNotRestored() async throws {
    let steam = try FakeSteam(item: itemID, files: [:])
    var challenge = SteamProto.Writer()
    challenge.varint(1, 7)
    challenge.string(2, "https://s.team/q/1/7")
    challenge.bytes(3, Data([1]))
    challenge.fixed32(4, Float(1).bitPattern)
    steam.api.reply("BeginAuthSessionViaQR", challenge)
    var approved = SteamProto.Writer()
    approved.string(3, SteamTestToken.jwt())
    approved.string(6, "someone")
    steam.api.reply("PollAuthSessionStatus", approved)
    let store = MemorySteamTokenStore()
    let session = steam.session(store: store)
    var changes = 0
    session.onChange = { changes += 1 }

    session.beginQRSignIn()
    try await waitUntil { session.isSignedIn }
    XCTAssertEqual(session.accountName, "someone")
    XCTAssertEqual(store.token?.accountName, "someone")
    XCTAssertEqual(session.qr, .idle)
    XCTAssertEqual(changes, 1)

    try session.signOut()
    XCTAssertNil(store.token)
    let expired = MemorySteamTokenStore(
      try SteamRefreshToken(SteamTestToken.jwt(expires: Date(timeIntervalSinceNow: -60)), accountName: "old"))
    let restored = steam.session(store: expired)
    await restored.restore()
    XCTAssertFalse(restored.isSignedIn)
    XCTAssertNil(expired.token)
  }
}
