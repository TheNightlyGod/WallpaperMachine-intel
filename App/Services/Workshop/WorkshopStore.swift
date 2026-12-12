import Foundation
import Observation

struct WorkshopQuery: Hashable, Sendable {
  let text: String
  let kind: WorkshopKind
  let sort: WorkshopSort
  /// Steam `requiredtags[]`: every one must be on an item.
  var tags: [String] = []
  /// Steam `excludedtags[]`: an item carrying any of them is dropped.
  var excludedTags: [String] = []
  /// Where the tiles come from; only the browse and collections lists read `text` and `sort`.
  var source: WorkshopSource = .browse
  /// The order of the favorites list; no other source reads it.
  var favoritesOrder: WorkshopFavoritesOrder = .dateFavorited
  /// The words as typed when `text` is their English translation; Steam never sees it.
  var translation: WorkshopSearchTranslation? = nil

  /// The Workshop item a pasted link or id names. Only the wallpapers list takes it: the
  /// other sources read `text` as words to search for.
  var itemID: String? { source == .browse ? WorkshopLink.itemID(in: text) : nil }
}

struct WorkshopRequest: Hashable, Sendable {
  let query: WorkshopQuery
  let page: Int
}

/// A retained download intent. One click keeps the wallpaper the user asked for while
/// the runtime, the Steam account, and shared scene assets are resolved in turn.
struct WorkshopDownloadRequest: Identifiable, Codable, Sendable {
  /// Workshop item id, or `WorkshopStore.sceneAssetsRequestID` for the shared assets download.
  let id: String
  var item: WorkshopItem?
  var account: String
  var rememberSession: Bool
  /// Explicit consent to download Wallpaper Engine's multi-gigabyte shared assets.
  var includesResources: Bool
  /// The downloader rejected these inputs; only a fresh continuation may retry them, so
  /// automatic resumption cannot spin on the same rejected account.
  var refused = false
  /// Restored requests wait for an explicit continuation after relaunch.
  var isPaused = false
}

/// The choice behind **Download and apply**: apply the wallpaper to this display once it has
/// arrived, if the user has not chosen anything else for that display in the meantime. It lives
/// in memory only, so a relaunch never applies anything the user did not see arrive.
struct ApplyOnArrival: Equatable, Sendable {
  let displayID: String
  /// The display's count of the user's own choices when the click was made, the click included;
  /// any later choice of theirs for that display, another click on **Download and apply**
  /// among them, changes it and withdraws this one.
  let userRevision: UInt64
  let created: Date
  /// The files are installed and only the shared scene assets they need are still downloading.
  var awaitsAssets = false
}

@MainActor
@Observable
final class WorkshopStore {
  var searchText = ""
  /// The English words a search typed in another language was translated into. The search
  /// sends them instead of `searchText` while that text is the one they translate.
  var searchTranslation: WorkshopSearchTranslation?
  /// The text whose translation the person turned down (**Search “…” instead**): it is searched
  /// as typed until another text is searched. Kept here, with the app's search, so a reopened
  /// panel keeps it too.
  var declinedTranslationText: String?
  var kind: WorkshopKind = .all
  var sort: WorkshopSort = .trendingYear
  var tags: [String] = []
  var excludedTags: [String] = WorkshopStore.defaultExcludedTags
  /// Wallpaper Engine's own defaults: the sidebar lists every Type, Age rating, Resolution and
  /// Genre tag as a checkbox and unchecking one excludes it. Out of the box only Everyone is
  /// rated in, genre-less items are hidden, and Application / Asset start excluded.
  static let defaultExcludedTags = ["Application", "Asset", "Questionable", "Mature", "Unspecified"]
  var selectedItem: WorkshopItem?
  /// The order Steam lists the account's favorites in.
  var favoritesOrder: WorkshopFavoritesOrder = .dateFavorited
  /// Where the next search looks. Opening an author or a collection keeps the list it was
  /// opened from as it was left, so Back can show it again.
  var source: WorkshopSource = .browse
  /// The lists Back returns through, nearest last, with their pages while those are kept.
  private var history: [BrowsingState] = []
  /// The sources Back returns through, nearest last.
  var sourceHistory: [WorkshopSource] { history.map(\.query.source) }
  /// How many lists Back can return through. Beyond it the oldest is let go, so a long chain of
  /// authors and collections does not hold every page it read.
  static let maxHistory = 10
  /// The shown source's own name when it has one Steam gave, such as an author's.
  private(set) var sourceTitle: String?
  /// The Steam Community session subscriptions are read with. `webSessions` keeps it between
  /// launches; it ends on Sign Out, or when Steam refuses to renew it.
  private(set) var steamWebSession: SteamWebSession? {
    // Steam lists nearly every source differently for each account, so the pages Back keeps were
    // read for an account that is no longer the one signed in: Back reads those lists again.
    didSet {
      guard steamWebSession?.steamID != oldValue?.steamID else { return }
      for index in history.indices { history[index].kept = nil }
    }
  }
  /// What the signed-in account subscribes to on Steam, which the Workshop tiles mark: read
  /// by `refreshSubscribedIDs`, then kept by what `setSubscribed` changed. Empty signed out.
  private(set) var subscribedIDs: Set<String> = []
  /// The SteamID whose subscriptions `subscribedIDs` holds since a read of them succeeded.
  private var subscriptionsReadFor: String?
  /// Whether `subscribedIDs` says what the signed-in account subscribes to: Steam has answered a
  /// read for this account. Until then a wallpaper missing from it may be subscribed after all.
  var subscriptionsKnown: Bool {
    steamWebSession.map { $0.steamID == subscriptionsReadFor } ?? false
  }
  /// Where the session is kept between launches; nil keeps it in memory only.
  @ObservationIgnored private let webSessions: (any SteamWebSessionStoring)?
  @ObservationIgnored private var webSessionRestore: Task<Void, Never>?
  /// Subscription reads in flight, and the changes Steam accepted while any was: a read lays
  /// those made after it started over what Steam sent. Emptied once no read is in flight.
  @ObservationIgnored private var subscriptionReads = 0
  @ObservationIgnored private var editsDuringReads: [(id: String, subscribed: Bool)] = []
  /// The renewal in flight, which every reader of an expired session waits for.
  @ObservationIgnored private var webSessionRenewal: Task<SteamWebSession, Error>?
  /// The persona-name fetch in flight and the session cookie it was attempted for, so a missing
  /// or unreachable profile never retries in a loop for the same sign-in.
  @ObservationIgnored private var personaTask: Task<Void, Never>?
  @ObservationIgnored private var personaAttemptedCookie: String?
  private(set) var isSigningInToSteamWeb = false
  private(set) var sceneAssetsReady: Bool
  /// Where scene wallpapers read the shared assets from. Finding it probes up to four
  /// folders, so it is found with the readiness, not for every page snapshot.
  private(set) var sceneAssetsURL: URL
  @ObservationIgnored private let sceneAssetsLocation: @MainActor () -> URL
  @ObservationIgnored private let sceneAssetsAvailable: @MainActor (URL) -> Bool

  /// Runs whenever the panel comes forward, so an assignment that changes nothing is
  /// skipped: every assignment would wake this store's observers.
  func refreshSceneAssetsReadiness() {
    let url = sceneAssetsLocation()
    let ready = sceneAssetsAvailable(url)
    if url != sceneAssetsURL { sceneAssetsURL = url }
    if ready != sceneAssetsReady { sceneAssetsReady = ready }
  }
  private(set) var items: [WorkshopItem] = []
  private(set) var page = 1
  private(set) var totalPages = 1
  private(set) var totalCount = 0
  /// Results Steam can actually serve for the committed query: its result count capped by
  /// its 1,000 pages of 30, so the last page never asks for an unreachable item.
  private(set) var reachableCount = 0
  /// A panel page is one Steam page: 30 tiles, and never more than 1,000 pages. The grid lays
  /// those tiles out in as many columns as its width holds and scrolls the rest, so a window
  /// resize only reflows the tiles and never changes what a page holds. Collections screened
  /// for a hidden age rating are the exception: see `filledPage`.
  static let pageSize = WorkshopService.pageSize
  static let maxPages = WorkshopService.maxPages
  private(set) var isLoading = false
  private(set) var hasLoaded = false
  /// The list on show was found from the links on a Steam page this app could no longer read
  /// the usual way, so it may be incomplete and its page count is an estimate.
  private(set) var isDegraded = false
  var errorMessage: String?
  let downloader: WorkshopDownloadManager
  let steamCMDSetup: SteamCMDSetupStore
  /// The QR-code sign-in. While it is signed in, downloads use the app's own Steam client
  /// instead of SteamCMD; nil in tests that never touch the keychain.
  let nativeSession: SteamNativeSession?
  /// Which installed Workshop wallpapers have updates; an update downloads like any item.
  let updates: WorkshopUpdateStore
  @ObservationIgnored private let service: WorkshopService
  @ObservationIgnored private let defaults: UserDefaults
  nonisolated static let concurrentDownloadsKey = "WallpaperMachine.concurrentDownloads"
  /// The sort and filters of the last search, kept across launches (and so across updates).
  static let browseFiltersKey = "WallpaperMachine.workshopBrowseFilters"
  var username = ""
  var selectedDownloadID: String?
  var showsDownloadDetails = false
  private(set) var downloadRequests: [WorkshopDownloadRequest] = []
  private(set) var downloadPersistenceError: String?
  /// Wallpapers whose download was started with **Download and apply**, by item id. Never
  /// written to disk: a relaunch restores jobs paused and unapplied.
  private(set) var applyIntents: [String: ApplyOnArrival] = [:]
  /// Why a wallpaper that arrived was not applied after all, by item id, in words for the
  /// person. Kept until the item is requested again or the finished downloads are cleared.
  private(set) var applyNotes: [String: String] = [:]
  /// How long a click on **Download and apply** stays good. A download that takes longer than
  /// this has outlived whatever the person had in mind.
  static let applyIntentLifetime: TimeInterval = 3600
  @ObservationIgnored private let now: @MainActor () -> Date
  @ObservationIgnored private var applyTasks: [String: Task<Void, Never>] = [:]
  @ObservationIgnored private let requestFile: URL
  @ObservationIgnored private weak var downloadBridge: BridgeStore?
  @ObservationIgnored private var observingDownloads = false
  /// Jobs whose sign-in ended for no reason Steam gave, waiting for the SteamCMD check it calls for.
  @ObservationIgnored private var awaitingSteamCMDCheck: Set<String> = []
  /// Jobs already tried again after such a check updated SteamCMD: a second failure is the user's.
  @ObservationIgnored private var retriedAfterSteamCMDUpdate: Set<String> = []
  /// That check is running; the failure and the end of downloads both ask for it, and one is enough.
  @ObservationIgnored private var checkingSteamCMD = false
  /// Runs that check: `SteamCMDSetupStore.updateIfOutdated`, which says whether SteamCMD changed.
  /// Tests stand in for Valve's servers here.
  @ObservationIgnored var updateSteamCMD: @MainActor (TimeInterval) async -> Bool = { _ in false }

  static let sceneAssetsRequestID = "scene-assets"

  var hasDownloadActivity: Bool { !downloader.downloads.isEmpty || !downloadRequests.isEmpty }
  var selectedDownload: WorkshopDownload? {
    downloader.downloads.first { $0.id == selectedDownloadID }
      ?? downloader.downloads.first { $0.isPending }
      ?? downloader.downloads.last
  }

  /// A finished wallpaper download stays valid even when the shared assets job fails, so the
  /// missing scene readiness needs its own standing warning instead of a transient job error.
  var sceneAssetsFailure: String? {
    guard !sceneAssetsReady, let job = downloader.download(for: nil), !job.isPending else {
      return nil
    }
    if job.isCancelled {
      return String(
        localized: "Shared scene assets were not installed, so scene wallpapers cannot play yet.")
    }
    return job.worker.errorMessage.map {
      String(
        localized:
          "Shared scene assets are still missing, so scene wallpapers cannot play yet: \($0)")
    }
  }

  convenience init(service: WorkshopService = WorkshopService()) {
    self.init(
      service: service, downloader: WorkshopDownloadManager(), storageDirectory: ClientPaths.storageURL,
      webSessions: KeychainSteamWebSessionStore(), nativeSession: SteamNativeSession())
  }

  /// `storageDirectory` holds the partial downloads, beside the library (`ClientPaths.storageURL`);
  /// nil keeps them in `supportDirectory`, as a test's single temporary folder wants.
  init(
    service: WorkshopService = WorkshopService(), downloader: WorkshopDownloadManager,
    supportDirectory: URL = ClientPaths.supportURL, storageDirectory: URL? = nil,
    defaults: UserDefaults = ClientPreferences.defaults,
    runtimeProvider: any SteamCMDRuntimeProviding = SteamCMDRuntimeService(),
    updates: WorkshopUpdateStore? = nil,
    sceneAssetsLocation: @escaping @MainActor () -> URL = { ClientPaths.assetsURL },
    sceneAssetsAvailable: @escaping @MainActor (URL) -> Bool = { ClientPaths.hasSceneAssets(at: $0) },
    webSessions: (any SteamWebSessionStoring)? = nil,
    nativeSession: SteamNativeSession? = nil,
    now: @escaping @MainActor () -> Date = Date.init
  ) {
    self.service = service
    self.webSessions = webSessions
    self.nativeSession = nativeSession
    self.now = now
    requestFile = supportDirectory.appendingPathComponent("Downloads/workshop-requests.json")
    self.downloader = downloader
    self.updates = updates ?? WorkshopUpdateStore(defaults: defaults)
    self.defaults = defaults
    self.sceneAssetsLocation = sceneAssetsLocation
    self.sceneAssetsAvailable = sceneAssetsAvailable
    let assetsURL = sceneAssetsLocation()
    sceneAssetsURL = assetsURL
    sceneAssetsReady = sceneAssetsAvailable(assetsURL)
    if let saved = defaults.object(forKey: Self.concurrentDownloadsKey) as? Int {
      downloader.setMaximumConcurrentDownloads(saved)
    }
    self.steamCMDSetup = SteamCMDSetupStore(
      downloader: downloader, supportDirectory: supportDirectory,
      defaults: defaults, runtimeProvider: runtimeProvider)
    downloader.configurePersistence(at: ClientPaths.workshopDownloadsURL(in: storageDirectory ?? supportDirectory))
    if let data = try? Data(contentsOf: requestFile),
      let saved = try? JSONDecoder().decode([WorkshopDownloadRequest].self, from: data)
    {
      // Only the shared assets are requested without an item; any other item-less request has
      // nothing to download and must not be taken for them.
      downloadRequests = saved.filter { $0.item != nil || $0.id == Self.sceneAssetsRequestID }.map {
        var request = $0
        request.isPaused = true
        return request
      }
      // A crash between queue handoff writes may leave both records; the retained request wins.
      for request in downloadRequests { downloader.transferPausedToRequest(id: request.id) }
    }
    restoreBrowseFilters()
    updateSteamCMD = { [steamCMDSetup] in await steamCMDSetup.updateIfOutdated(within: $0) }
    downloader.onUnexplainedSignInFailure = { [weak self] job in self?.checkSteamCMD(after: job) }
    downloader.onRateLimit = { [weak self] in self?.pauseQueuedRequests() }
    nativeSession?.onChange = { [weak self] in self?.steamQRSignInChanged() }
  }

  /// A QR sign-in takes the place of the account form, so requests the queue refused for the
  /// account they named may go again: the prerequisite observer starts them. One the queue
  /// refuses once more stays refused, so nothing retries in a loop.
  private func steamQRSignInChanged() {
    guard nativeSession?.isSignedIn == true else { return }
    var changed = false
    for index in downloadRequests.indices where downloadRequests[index].refused {
      downloadRequests[index].refused = false
      changed = true
    }
    if changed { persistDownloadRequests() }
  }

  func showDownload(_ job: WorkshopDownload) {
    guard downloader.downloads.contains(where: { $0 === job }) else { return }
    selectedDownloadID = job.id
    showsDownloadDetails = true
  }

  /// How many Workshop downloads may run at once; kept across launches.
  func setConcurrentDownloads(_ count: Int) {
    downloader.setMaximumConcurrentDownloads(count)
    defaults.set(downloader.maximumConcurrentDownloads, forKey: Self.concurrentDownloadsKey)
  }

  /// The entry point for a single click: start immediately when every prerequisite is met,
  /// otherwise retain the intent and report which prerequisite it is waiting on.
  ///
  /// With `displayID` the wallpaper is applied to that display once it has arrived, unless the
  /// person chooses something else for the display first ([ApplyOnArrival]). Only a wallpaper
  /// that can be applied there gets that: an Application or a collection, or a display that is
  /// gone, disabled or mirroring, is downloaded like any other item.
  func requestDownload(
    item: WorkshopItem?, rememberSession: Bool, bridge: BridgeStore, applyTo displayID: String? = nil
  ) {
    let id = item?.id ?? Self.sceneAssetsRequestID
    if let job = downloader.download(for: item?.id), job.isPending {
      showDownload(job)
      return
    }
    let existing = downloadRequests.first { $0.id == id }
    if let item, let displayID, canApply(item, to: displayID, bridge: bridge) {
      // Asking is choosing for the display, and the latest ask wins: an earlier Download and
      // apply for it is withdrawn, whichever of the two arrives first, and no two asks share a
      // revision for the first apply to arrive to move out from under the other.
      let slot = BridgeStore.activationSlot(displayId: displayID)
      bridge.commands.noteUserChoice(in: [slot])
      applyIntents[id] = ApplyOnArrival(
        displayID: displayID, userRevision: bridge.commands.userRevision(for: slot), created: now())
      if applyNotes[id] != nil { applyNotes[id] = nil }
    } else if existing == nil {
      // A plain download asks for no apply, whatever an earlier attempt asked. A request that
      // is retained keeps the choice it was made with.
      dropApplyChoice(id)
    }
    let retained = existing?.account ?? ""
    resolve(
      WorkshopDownloadRequest(
        id: id, item: item ?? existing?.item,
        account: retained.isEmpty ? suggestedAccount : retained,
        // A retained request keeps the choice it was continued with.
        rememberSession: existing?.rememberSession ?? rememberSession,
        includesResources: existing?.includesResources ?? false),
      bridge: bridge)
  }

  /// Downloads an installed Workshop wallpaper again, to repair a damaged copy or take the
  /// Workshop's current one. It is the update path: the item is asked of Steam, so what is
  /// downloaded is what Steam serves now, and the new folder replaces the installed one only once
  /// it has arrived whole, so a failed download leaves the installed copy as it was. Everything
  /// after the lookup (SteamCMD, account, consent, progress) is an ordinary download.
  ///
  /// Nothing happens when a download or a retained request for the item already exists: that is
  /// where the user continues it.
  func requestReinstall(id: String, rememberSession: Bool, bridge: BridgeStore) async throws {
    guard WallpaperImportService.workshopID(id) != nil else {
      throw WallpaperActionError(message: String(localized: "Choose a valid numeric Workshop item identifier."))
    }
    if let job = downloader.download(for: id), job.isPending {
      showDownload(job)
      return
    }
    guard !downloadRequests.contains(where: { $0.id == id }) else { return }
    let item = try await service.details(ids: [id]).first { $0.id == id && $0.collectionSize == nil }
    guard let item else {
      throw WallpaperActionError(
        message: String(localized: "Steam no longer serves this wallpaper, so it can’t be reinstalled."))
    }
    guard item.kind != .application else {
      throw WallpaperActionError(
        message: String(
          localized:
            "Choose a valid Workshop wallpaper. Application wallpapers execute Windows programs and cannot be used on macOS."))
    }
    requestDownload(item: item, rememberSession: rememberSession, bridge: bridge)
  }

  /// Supplies the account and the consent a retained request is waiting on, then resumes it.
  /// Returns `false` when the id names neither a retained request nor a known Workshop item.
  @discardableResult
  func continueDownload(
    id: String, account: String, rememberSession: Bool,
    includeResources: Bool, bridge: BridgeStore
  ) -> Bool {
    let existing = downloadRequests.first { $0.id == id }
    let itemless = id == Self.sceneAssetsRequestID
    let item = itemless ? nil : updates.available[id] ?? existing?.item ?? workshopItem(id: id)
    guard itemless || item != nil else { return false }
    username = account
    resolve(
      WorkshopDownloadRequest(
        id: id, item: item, account: account,
        rememberSession: rememberSession,
        includesResources: existing?.includesResources == true || includeResources),
      bridge: bridge)
    return true
  }

  /// A failed SteamCMD sign-in returns to the account choice instead of immediately starting
  /// the same sign-in again. A QR session acquired since the failure can serve the retry directly.
  func retryDownload(_ job: WorkshopDownload, rememberSession: Bool, bridge: BridgeStore) {
    guard !job.isPending else { return }
    let request = WorkshopDownloadRequest(
      id: job.id, item: job.item, account: job.account,
      rememberSession: rememberSession, includesResources: false, refused: true)
    if job.steamCMD?.canRetryAuthentication == true, nativeEngine(for: request) == nil {
      resolve(request, bridge: bridge)
    } else {
      continueDownload(
        id: job.id, account: job.account, rememberSession: rememberSession,
        includeResources: false, bridge: bridge)
    }
  }

  func removeDownloadRequest(id: String) {
    removeDownloadRequests(downloadRequests.filter { $0.id == id })
  }

  private func removeDownloadRequests(_ requests: [WorkshopDownloadRequest]) {
    guard !requests.isEmpty else { return }
    let ids = Set(requests.map(\.id))
    downloadRequests.removeAll { ids.contains($0.id) }
    for id in ids {
      dropApplyChoice(id)
      downloader.discardRetainedCheckpoint(id: id)
    }
    persistDownloadRequests()
  }

  func cancelDownload(id: String) {
    dropApplyChoice(id)
    removeDownloadRequest(id: id)
    if let job = downloader.downloads.first(where: { $0.id == id }) { downloader.cancel(job) }
  }

  func pauseAllDownloads() {
    pauseQueuedRequests()
    downloader.pauseAll()
  }

  private func pauseQueuedRequests() {
    let waiting = downloadRequests.indices.filter { isQueued(downloadRequests[$0]) }
    for index in waiting { downloadRequests[index].isPaused = true }
    if !waiting.isEmpty { persistDownloadRequests() }
  }

  /// Cancels every waiting download without disturbing active transfers, dropping their apply intents.
  func cancelQueuedDownloads() {
    removeDownloadRequests(downloadRequests.filter(isQueued))
    for id in downloader.cancelQueued() { dropApplyChoice(id) }
  }

  private func isQueued(_ request: WorkshopDownloadRequest) -> Bool {
    !request.isPaused && stage(for: request) == .ready
  }

  /// "Change account" stops exactly this job and keeps its wallpaper as an intent with no
  /// account, so nothing signs in again under the name the user rejected. Consent already
  /// given for shared assets is preserved; other queued jobs are untouched.
  func changeDownloadAccount(id: String) async {
    // Only SteamCMD takes an account per job; the QR sign-in's account changes in Settings.
    guard let job = downloader.downloads.first(where: { $0.id == id }), job.steamCMD != nil else { return }
    let item = job.item
    let rememberSession = downloader.rememberSessionWhileRunning ?? true
    downloader.cancel(job)
    await job.worker.shutdown()
    // The rejected name must not survive as the suggestion for this or any new intent.
    if Self.normalizedAccount(username) == Self.normalizedAccount(job.account) { username = "" }
    upsert(
      WorkshopDownloadRequest(
        id: id, item: item, account: "",
        rememberSession: rememberSession, includesResources: true,
        refused: true))
  }

  /// The app owns this observation for its whole lifetime, including while the panel is closed.
  func startDownloadLifecycle(bridge: BridgeStore) {
    downloadBridge = bridge
    guard !observingDownloads else { return }
    observingDownloads = true
    observeDownloadPrerequisites()
  }

  private func observeDownloadPrerequisites() {
    withObservationTracking {
      _ = steamCMDSetup.isBusy
      _ = steamCMDSetup.selectedRuntime
      _ = sceneAssetsReady
      _ = username
      _ = downloader.savedAccount
      // A QR sign-in made anywhere (Settings, the dialog) lets waiting requests go.
      _ = nativeSession?.isSignedIn
      _ = downloader.isRunning
      _ = downloadRequests
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, let bridge = self.downloadBridge else { return }
        self.resumeDownloadRequests(bridge: bridge)
        self.settleApplyIntentsAwaitingAssets(bridge: bridge)
        self.runPendingSteamCMDCheck()
        self.observeDownloadPrerequisites()
      }
    }
  }

  /// Prerequisites can complete with no panel attached.
  func resumeDownloadRequests(bridge: BridgeStore) {
    for request in downloadRequests where !request.isPaused {
      var request = request
      let suggestion = suggestedAccount
      // A rejected account must not be refilled from the saved or typed suggestion.
      if !request.refused, request.account.isEmpty, !suggestion.isEmpty {
        request.account = suggestion
        upsert(request)
      }
      if stage(for: request) == .ready, canUseRunningSession(request) { resolve(request, bridge: bridge) }
    }
  }

  func stage(for request: WorkshopDownloadRequest) -> WorkshopDownloadStage {
    let facts = WorkshopDownloadStage.Facts(
      signedInWithQR: nativeEngine(for: request) != nil, refused: request.refused,
      hasAccount: !Self.normalizedAccount(request.account).isEmpty, includesResources: request.includesResources)
    return WorkshopDownloadStage.classify(
      facts, needsSetup: { steamCMDSetup.isBusy || steamCMDSetup.selectedRuntime == nil },
      needsResources: { needsResources(request) })
  }

  /// Resolves an item id against browsing results, the retained selection, retained requests,
  /// and running jobs, so an intent survives searching and paging away from the item.
  func workshopItem(id: String) -> WorkshopItem? {
    if let item = items.first(where: { $0.id == id }) { return item }
    if let selectedItem, selectedItem.id == id { return selectedItem }
    if let item = downloadRequests.first(where: { $0.id == id })?.item { return item }
    if let item = downloader.downloads.first(where: { $0.item?.id == id })?.item { return item }
    return updates.available[id]
  }

  /// One item's current details from Steam's public endpoint, nil when Steam no longer serves it.
  func lookUpItem(id: String) async throws -> WorkshopItem? {
    try await service.details(ids: [id]).first { $0.id == id }
  }

  /// A running session pins the account every queued job reuses; a name typed elsewhere must
  /// not seed an intent that would sign in as somebody else.
  var suggestedAccount: String {
    if let active = downloader.downloads.last(where: { $0.isPending })?.account { return active }
    let typed = username.trimmingCharacters(in: .whitespacesAndNewlines)
    return typed.isEmpty ? downloader.savedAccount ?? "" : typed
  }

  private var sharedAssetsPending: Bool { downloader.download(for: nil)?.isPending == true }

  /// Downloading Wallpaper Engine's shared assets is always an explicit choice, even when a
  /// copy is already installed. A scene only needs that consent while the assets are missing
  /// and no shared job is already running for it to ride.
  private func needsResources(_ request: WorkshopDownloadRequest) -> Bool {
    guard let item = request.item else { return true }
    return item.kind == .scene && !sceneAssetsReady && !sharedAssetsPending
  }

  private func needsSharedAssets(_ item: WorkshopItem) -> Bool {
    item.kind == .scene && !sceneAssetsReady
  }

  @discardableResult
  private func persistDownloadRequests() -> Bool {
    do {
      try FileManager.default.createDirectory(at: requestFile.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(downloadRequests).write(to: requestFile, options: .atomic)
      downloadPersistenceError = nil
      return true
    } catch {
      downloadPersistenceError = String(localized: "Could not save the download queue: \(error.localizedDescription)")
      AppLog.warn("Could not save pending Workshop downloads: \(error.localizedDescription)")
      return false
    }
  }

  @discardableResult
  func resumeDownloadRequest(id: String, updatingWith item: WorkshopItem? = nil, bridge: BridgeStore) -> Bool {
    guard var request = downloadRequests.first(where: { $0.id == id && $0.isPaused }) else { return false }
    request.item = item ?? updates.available[id] ?? request.item
    request.isPaused = false
    resolve(request, bridge: bridge)
    return true
  }

  func resumeDownload(_ job: WorkshopDownload, updatingWith item: WorkshopItem? = nil, bridge: BridgeStore) {
    guard job.isPaused, !job.isPending else { return }
    username = job.account
    // Resuming does not authorize a separate shared-assets download.
    let request = WorkshopDownloadRequest(
      id: job.id, item: item ?? updates.available[job.id] ?? job.item, account: job.account,
      rememberSession: job.rememberSession, includesResources: false)
    resolve(request, bridge: bridge)
  }

  @discardableResult
  private func upsert(_ request: WorkshopDownloadRequest) -> Bool {
    if let index = downloadRequests.firstIndex(where: { $0.id == request.id }) {
      downloadRequests[index] = request
    } else {
      downloadRequests.append(request)
    }
    return persistDownloadRequests()
  }

  /// The QR sign-in that serves `request`, when there is one.
  private func nativeEngine(for request: WorkshopDownloadRequest) -> SteamNativeSession? {
    guard let nativeSession, nativeSession.isSignedIn else { return nil }
    return nativeSession
  }

  private func canUseRunningSession(_ request: WorkshopDownloadRequest) -> Bool {
    guard let running = downloader.rememberSessionWhileRunning else { return true }
    return running == (nativeEngine(for: request) != nil || request.rememberSession)
  }

  private func retain(_ request: WorkshopDownloadRequest) {
    let previous = downloadRequests
    if upsert(request) {
      downloader.transferPausedToRequest(id: request.id)
    } else if downloader.downloads.contains(where: { $0.id == request.id && $0.isPaused }) {
      // Keep the durable paused owner when its replacement request could not be saved.
      downloadRequests = previous
    }
  }

  private func resolve(_ request: WorkshopDownloadRequest, bridge: BridgeStore) {
    startDownloadLifecycle(bridge: bridge)
    let native = nativeEngine(for: request)
    // Downloads never let SteamCMD update itself, and Steam stops accepting a client that falls
    // behind, so a daily check against Valve's newest comes first. The request waits for it as
    // for setup, and the prerequisite observer resumes it once the check is over.
    if native == nil { steamCMDSetup.startUpdateCheck() }
    let runtime = steamCMDSetup.selectedRuntime
    guard stage(for: request) == .ready, canUseRunningSession(request), native != nil || runtime != nil else {
      retain(request)
      return
    }
    if let item = request.item {
      // Shared assets are queued first and only once: other scenes ride the same job.
      if needsSharedAssets(item), !sharedAssetsPending {
        installAssets(request, runtime: runtime, native: native)
      }
      // A wallpaper already in the library is being updated: its new files replace the old,
      // and a display showing it loads them again.
      let replacing = bridge.librarySnapshot.wallpapers.contains { $0.id == item.id }
      let imported: @MainActor () async throws -> Void = { [weak self] in
        try await self?.finishInstall(item: item, replacing: replacing, bridge: bridge)
      }
      if let native {
        downloader.startNative(item: item, session: native, library: ClientPaths.libraryURL, onImported: imported)
      } else if let runtime {
        downloader.start(
          item: item, username: request.account, executable: runtime.executableURL,
          library: ClientPaths.libraryURL, rememberSession: request.rememberSession, onImported: imported)
      }
    } else {
      installAssets(request, runtime: runtime, native: native)
    }
    let started = downloader.download(for: request.item?.id)
    if let job = started, job.isPending {
      // Persist the started job before deleting its retained intent so a crash cannot lose both.
      downloadRequests.removeAll { $0.id == request.id }
      persistDownloadRequests()
      selectedDownloadID = job.id
    } else if downloader.errorMessage != nil {
      // The downloader refused the inputs; keep the intent so the user can correct them.
      var refused = request
      refused.refused = true
      upsert(refused)
    }
  }

  /// SteamCMD ended a job before Steam accepted the sign-in and Steam said nothing about why,
  /// which is how a SteamCMD Steam no longer accepts fails. Once no job runs, Valve's newest is
  /// looked for without waiting for the daily check, and when a different SteamCMD was installed
  /// every job that failed this way is tried again, once.
  private func checkSteamCMD(after job: WorkshopDownload) {
    guard !retriedAfterSteamCMDUpdate.contains(job.id) else { return }
    awaitingSteamCMDCheck.insert(job.id)
    runPendingSteamCMDCheck()
  }

  /// Jobs still running would end the same way if SteamCMD is to blame, so the check waits for
  /// downloads to stop, however the last one ends; the prerequisite observer calls this then.
  private func runPendingSteamCMDCheck() {
    guard !awaitingSteamCMDCheck.isEmpty, !downloader.isRunning, !checkingSteamCMD else { return }
    checkingSteamCMD = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      let updated = await self.updateSteamCMD(SteamCMDSetupStore.failureUpdateCheckInterval)
      self.checkingSteamCMD = false
      let failed = self.awaitingSteamCMDCheck
      self.awaitingSteamCMDCheck = []
      guard updated, let bridge = self.downloadBridge else { return }
      for id in failed.sorted() {
        guard let job = self.downloader.downloads.first(where: { $0.id == id }),
          !job.isPending, !job.isPaused, !job.isCancelled, job.errorMessage != nil
        else { continue }
        self.retriedAfterSteamCMDUpdate.insert(id)
        AppLog.info("Workshop download \(id): trying again after SteamCMD was updated")
        self.continueDownload(
          id: id, account: job.account, rememberSession: job.rememberSession,
          includeResources: false, bridge: bridge)
      }
    }
  }

  private func installAssets(_ request: WorkshopDownloadRequest, runtime: SteamCMDRuntime?, native: SteamNativeSession?) {
    let destination = ClientPaths.managedAssetsURL
    let installed: @MainActor () throws -> Void = {
      try ClientPaths.configureAssetsFolder(at: destination)
      self.refreshSceneAssetsReadiness()
      if let bridge = self.downloadBridge { self.settleApplyIntentsAwaitingAssets(bridge: bridge) }
    }
    if let native {
      downloader.installAssetsNative(session: native, destination: destination, onInstalled: installed)
    } else if let runtime {
      downloader.installAssets(
        username: request.account, executable: runtime.executableURL,
        destination: destination, rememberSession: request.rememberSession, onInstalled: installed)
    }
  }

  /// Takes back the QR sign-in saved by an earlier launch. The keychain is read off the main thread.
  func restoreSteamQRSignIn() {
    guard let nativeSession else { return }
    Task { await nativeSession.restore() }
  }

  /// What follows a Workshop item arriving in the library: record it, rescan, load a replaced
  /// wallpaper's new files on the displays showing it, and apply it if that is what was asked.
  func finishInstall(item: WorkshopItem, replacing: Bool, bridge: BridgeStore) async throws {
    // The files are already in the library, so the install counts even if the refresh fails.
    updates.recordInstalled(item.id)
    updates.rememberDetails(item)
    if !replacing { bridge.supportPrompt?.recordDownload(wallpaperID: item.id) }
    do {
      try await bridge.refreshLibraryAsync()
    } catch {
      // The download reports that the library did not refresh, and what is not in the library
      // cannot be applied.
      applyIntents[item.id] = nil
      throw error
    }
    if replacing {
      do {
        try await bridge.reloadWallpaperAsync(id: item.id)
      } catch {
        AppLog.warn("Workshop item \(item.id) was updated but could not be reloaded: \(error.localizedDescription)")
      }
    }
    bridge.scheduleCompatibilityPrecheck(wallpaperIDs: [item.id])
    scheduleApplyOnArrival(item, bridge: bridge)
  }

  private func canApply(_ item: WorkshopItem, to displayID: String, bridge: BridgeStore) -> Bool {
    guard item.kind != .application, item.collectionSize == nil else { return false }
    return (try? bridge.validateActivationTarget(displayID)) != nil
  }

  private func dropApplyChoice(_ id: String) {
    if applyIntents[id] != nil { applyIntents[id] = nil }
    if applyNotes[id] != nil { applyNotes[id] = nil }
  }

  /// Whether `id` is to be applied when its download finishes, for the panel to say so.
  func appliesOnArrival(_ id: String) -> Bool { applyIntents[id] != nil }

  /// The apply in flight for `id`, which a test awaits instead of sleeping.
  func applyInFlight(_ id: String) -> Task<Void, Never>? { applyTasks[id] }

  /// A scene needs Wallpaper Engine's shared assets to play: when they are still downloading
  /// the apply waits for them, and otherwise it goes ahead and says why it cannot.
  private func scheduleApplyOnArrival(_ item: WorkshopItem, bridge: BridgeStore) {
    guard var intent = applyIntents[item.id] else { return }
    if item.kind == .scene {
      refreshSceneAssetsReadiness()
      if !sceneAssetsReady, sharedAssetsPending {
        intent.awaitsAssets = true
        applyIntents[item.id] = intent
        return
      }
    }
    startApply(item.id, bridge: bridge)
  }

  /// Settles the applies that were waiting for the shared scene assets: they go ahead once the
  /// assets are there, and are withdrawn, with a note, when the job that was to install them
  /// is over without having done so.
  func settleApplyIntentsAwaitingAssets(bridge: BridgeStore) {
    for (id, intent) in applyIntents where intent.awaitsAssets {
      if sceneAssetsReady {
        var released = intent
        released.awaitsAssets = false
        applyIntents[id] = released
        startApply(id, bridge: bridge)
      } else if !sharedAssetsPending {
        applyIntents[id] = nil
        let reason = sceneAssetsFailure
          ?? String(localized: "Shared scene assets were not installed, so scene wallpapers cannot play yet.")
        applyNotes[id] = String(localized: "Downloaded, but it could not be applied: \(reason)")
      }
    }
  }

  /// Applies from a task of its own, so a slow activation never holds a download slot.
  private func startApply(_ id: String, bridge: BridgeStore) {
    applyTasks[id] = Task { @MainActor [weak self] in
      await self?.applyOnArrival(id, bridge: bridge)
      self?.applyTasks[id] = nil
    }
  }

  /// Applies `id` as the person's own choice, unless they have chosen something else for the
  /// display since they asked. The choice is checked in the same step that joins the display's
  /// command line, so nothing can slip in between the two.
  private func applyOnArrival(_ id: String, bridge: BridgeStore) async {
    guard let intent = applyIntents.removeValue(forKey: id) else { return }
    let slot = BridgeStore.activationSlot(displayId: intent.displayID)
    guard bridge.commands.userRevision(for: slot) == intent.userRevision else {
      applyNotes[id] = Self.choseAnotherNote
      return
    }
    guard now().timeIntervalSince(intent.created) <= Self.applyIntentLifetime else {
      applyNotes[id] = String(localized: "Downloaded, but not applied because the download took more than an hour.")
      return
    }
    do {
      try bridge.validateActivationTarget(intent.displayID)
      let ran = try await bridge.commands.run(slot: slot, subject: id) {
        try await bridge.activateWallpaperAsync(id: id, displayId: intent.displayID, origin: .user)
      }
      // A newer choice of theirs took the display's turn while this one waited.
      if !ran { applyNotes[id] = Self.choseAnotherNote }
    } catch {
      applyNotes[id] = String(localized: "Downloaded, but it could not be applied: \(error.localizedDescription)")
    }
  }

  private static var choseAnotherNote: String {
    String(localized: "Downloaded, but not applied because you chose another wallpaper.")
  }

  func clearDownloadActivity() {
    downloader.clearCompleted()
    if !applyNotes.isEmpty { applyNotes = [:] }
    if !downloader.downloads.contains(where: { $0.id == selectedDownloadID }) {
      selectedDownloadID = nil
    }
    if !hasDownloadActivity { showsDownloadDetails = false }
  }

  static func normalizedAccount(_ account: String) -> String {
    account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }
  @ObservationIgnored private(set) var searchTask: Task<Void, Never>?
  @ObservationIgnored private var generation = UUID()
  private(set) var committedQuery: WorkshopQuery?
  private(set) var failedRequest: WorkshopRequest?
  /// The pages read for one query (`PageCache`), so paging back never touches the network, plus
  /// fetches still in flight: a panel page's keyed by its whole request, a screened Steam page's
  /// by Steam's page number. A search always starts a fresh cache, even for the same query.
  @ObservationIgnored private var cache = PageCache()
  @ObservationIgnored private var cacheID = UUID()
  /// The page asked for last, so `unload()` knows what a load still on its way was for.
  @ObservationIgnored private var lastRequest: WorkshopRequest?
  /// What `unload()` left: the page the list was on, read again by `loadIfNeeded()`.
  @ObservationIgnored private var resumeRequest: WorkshopRequest?
  @ObservationIgnored private var steamFetches: [WorkshopRequest: Task<WorkshopPage, Error>] = [:]
  @ObservationIgnored private var collectionFetch: Task<[String], Error>?
  @ObservationIgnored private var screenedFetches: [Int: Task<WorkshopPage, Error>] = [:]
  /// How many Steam pages a panel page may read before it is shown with what it found, so a
  /// search whose collections are nearly all screened out does not read Steam to its end.
  static let maxSteamPagesPerPage = 10
  /// Fetches the page after the one on show in the background, so paging forward is served
  /// from the cache like paging back. Off unless the owner opts in.
  @ObservationIgnored var prefetchesNextPage = false
  /// Told the preview URLs of every Steam page as it arrives, shown or prefetched, so the
  /// owner of the preview cache can start on them before the panel asks.
  @ObservationIgnored var onPreviewsAvailable: (@MainActor ([URL]) -> Void)?

  private var draftQuery: WorkshopQuery {
    let typed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    let translation = searchTranslation?.original == typed ? searchTranslation : nil
    return WorkshopQuery(
      text: translation?.english ?? typed, kind: kind, sort: sort,
      tags: tags, excludedTags: excludedTags, source: source, favoritesOrder: favoritesOrder,
      translation: translation)
  }

  /// The Steam page showing the current page's tiles.
  var browseURL: URL {
    let query = committedQuery ?? draftQuery
    switch query.source {
    case .browse, .collections:
      if let id = query.itemID { return WorkshopItem.pageURL(id: id) }
      let steamPage = Self.fillsPages(query) ? cache.pageStarts[page]?.page ?? page : page
      return WorkshopService.browseURL(
        search: query.text, kind: query.source == .browse ? query.kind : .all, sort: query.sort,
        page: steamPage, tags: query.tags, excludedTags: query.excludedTags,
        section: query.source == .browse ? "readytouseitems" : "collections")
    case .collection(let id, _):
      return WorkshopItem.pageURL(id: id)
    case .creator(let id, _):
      return WorkshopService.profileURL(steamID: id, list: .items, page: page)
    case .subscriptions, .favorites:
      let list: WorkshopProfileList =
        query.source == .favorites ? .favorites(query.favoritesOrder) : .subscriptions
      return steamWebSession.map { WorkshopService.profileURL(steamID: $0.steamID, list: list, page: page) }
        ?? URL(string: "https://steamcommunity.com/app/\(WorkshopApp.id)/workshop/")!
    }
  }

  func search() {
    persistBrowseFilters()
    resetCache(for: draftQuery)
    load(WorkshopRequest(query: draftQuery, page: 1))
  }

  /// Takes back the sort and filters an earlier launch searched with. A stored value this build
  /// cannot read, or one larger than a search accepts, leaves the defaults.
  private func restoreBrowseFilters() {
    guard let saved = defaults.dictionary(forKey: Self.browseFiltersKey) else { return }
    if let raw = saved["sort"] as? String, let stored = WorkshopSort(rawValue: raw) { sort = stored }
    let valid = { (list: [String], limit: Int) in list.count <= limit && list.allSatisfy { $0.count <= 128 } }
    if let stored = saved["tags"] as? [String], let excluded = saved["excludedTags"] as? [String],
      valid(stored, 32), valid(excluded, 64)
    {
      tags = stored
      excludedTags = excluded
    }
  }

  private func persistBrowseFilters() {
    let value: [String: Any] = ["sort": sort.rawValue, "tags": tags, "excludedTags": excludedTags]
    defaults.set(value, forKey: Self.browseFiltersKey)
  }

  /// Shows another source from its first page. An author or a collection is opened from what
  /// is on show, which Back returns to as it was left, `scrollOffset` being where the panel's
  /// grid was on it; choosing a list afresh starts a new history.
  func open(_ next: WorkshopSource, leavingAt scrollOffset: Double = 0) {
    switch next {
    case .creator, .collection:
      let current = committedQuery?.source ?? source
      // While the list opened last has not arrived, what is on show is the list Back already keeps
      // as it was first left; it is not kept a second time.
      if current != next, history.last?.query.source != current {
        // Back returns to what was asked for last: a search still on its way replaces the tiles on
        // show, so Back reads that search and not the list it was replacing.
        let asked = cache.query ?? committedQuery ?? draftQuery
        let isKept = asked == committedQuery && cache.steamPages[page] != nil
        let kept = isKept ? (page: page, cache: cache) : nil
        history.append(
          BrowsingState(query: asked, kept: kept, selectedItem: selectedItem, scrollOffset: scrollOffset))
        if history.count > Self.maxHistory { history.removeFirst() }
      }
    case .browse, .collections, .subscriptions, .favorites:
      history = []
    }
    source = next
    selectedItem = nil
    search()
  }

  /// Returns to the list the shown one was opened from, and answers where the panel's grid was on
  /// it. A list whose pages are kept comes back at once, without asking Steam: its page, search,
  /// sort, filters and selection as they were. One whose pages are not (none had arrived, or a
  /// sign-in or sign-out made them stale) is read again from its first page with its search, and
  /// answers nil. The search's translation is left as it is, so a translation switch turned off
  /// meanwhile still holds for the searches that follow.
  @discardableResult
  func back() -> Double? {
    guard let previous = history.popLast() else { return nil }
    let query = previous.query
    searchText = query.translation?.original ?? query.text
    kind = query.kind
    sort = query.sort
    tags = query.tags
    excludedTags = query.excludedTags
    favoritesOrder = query.favoritesOrder
    source = query.source
    guard let kept = previous.kept else {
      selectedItem = nil
      search()
      return nil
    }
    persistBrowseFilters()
    resetCache(for: nil)
    cache = kept.cache
    load(WorkshopRequest(query: query, page: kept.page))
    selectedItem = previous.selectedItem
    return previous.scrollOffset
  }

  /// Takes back the session saved by an earlier launch, once; a sign-in that finished first wins.
  /// The keychain is read off the main thread.
  func restoreSteamWebSession() {
    guard let webSessions, webSessionRestore == nil, steamWebSession == nil else { return }
    webSessionRestore = Task { [weak self] in
      let saved = await Task.detached(priority: .userInitiated) { webSessions.load() }.value
      // A sign-out while the keychain answered cancels this, and its session stays forgotten.
      guard let self, !Task.isCancelled, let saved, self.steamWebSession == nil,
        !self.isSigningInToSteamWeb
      else { return }
      self.steamWebSession = saved
      if self.source.isPersonal { self.search() }
    }
  }

  /// Signs in to Steam Community through Steam's own page, so subscriptions can be read. The
  /// app never sees the password: `obtainCookies` answers the cookies Steam set, or nil when the
  /// window was closed first. The session is saved for later launches; a save that fails (it is
  /// logged) leaves it signed in for this one.
  func signInToSteamWeb(obtainCookies: @MainActor () async -> WebSignInCookies?) async throws {
    guard !isSigningInToSteamWeb else { return }
    isSigningInToSteamWeb = true
    defer { isSigningInToSteamWeb = false }
    guard let cookies = await obtainCookies() else { return }
    guard let session = SteamWebSession(cookie: cookies.session, refresh: cookies.companion) else {
      throw WorkshopFailure(message: String(localized: "Steam’s sign-in finished without a session this app can use. Try signing in again."))
    }
    webSessionRenewal?.cancel()
    webSessionRenewal = nil
    steamWebSession = session
    // Steam lists any page differently for the account, so what is on show is read again.
    if source.isPersonal || committedQuery != nil || isLoading { search() }
    persist(session)
  }

  /// Forgets the Steam Community session, here and on this Mac; Steam's own sign-in window keeps
  /// no cookie either. An account's own list that is loading is stopped, and one on show is
  /// emptied, while another list already loading in its place goes on. Any other list on show
  /// is read again as anyone sees it. Throws, still signed in with the list on show, when the
  /// keychain keeps the saved session: the next launch would restore it.
  func signOutOfSteamWeb() throws {
    // First, so a session the keychain keeps stays signed in here too, list and all.
    try webSessions?.remove()
    dropSteamWebSession()
    let loadsPersonal = source.isPersonal
    let reads = committedQuery != nil || isLoading
    if loadsPersonal { cancelSearch() }
    if loadsPersonal || committedQuery?.source.isPersonal == true { clearResults() }
    if !loadsPersonal && reads { search() }
  }

  /// Empties the grid, so nothing of an earlier list stays on show in place of one that
  /// cannot be read; the panel then offers what the list needs, such as signing in.
  private func clearResults() {
    items = []
    page = 1
    totalCount = 0
    totalPages = 1
    reachableCount = 0
    committedQuery = nil
    sourceTitle = nil
    hasLoaded = false
    isDegraded = false
  }

  /// Reads every id the signed-in account subscribes to, after a saved sign-in still being
  /// restored, and answers the session it read with (nil when there was none). Signed out it
  /// does nothing; Steam ending the session forgets it and throws `SteamSignInRequired`.
  @discardableResult
  func refreshSubscribedIDs() async throws -> SteamWebSession? {
    var used: SteamWebSession?
    subscriptionReads += 1
    defer {
      subscriptionReads -= 1
      if subscriptionReads == 0 { editsDuringReads = [] }
    }
    do {
      guard let session = try await currentSteamWebSession() else { return nil }
      used = session
      let start = editsDuringReads.count
      let result = try await service.subscribedIDsAndName(account: session)
      rememberSteamWebPersonaName(result.name, for: session)
      // A sign-out or another sign-in while Steam answered keeps what that set; a subscribe
      // or unsubscribe made meanwhile is laid over what Steam sent.
      if steamWebSession?.hasSameCredentials(as: session) == true {
        var marked = Set(result.ids)
        for edit in editsDuringReads[start...] {
          if edit.subscribed { marked.insert(edit.id) } else { marked.remove(edit.id) }
        }
        subscribedIDs = marked
        subscriptionsReadFor = session.steamID
      }
      return steamWebSession?.hasSameCredentials(as: session) == true ? steamWebSession : session
    } catch is SteamSignInRequired {
      forgetSteamWebSession(endedWith: used)
      throw SteamSignInRequired()
    }
  }

  /// Caches the signed-in account's Steam Community display name on the current session (and in
  /// the keychain) when it matches the session still held and carries a new non-empty name.
  func rememberSteamWebPersonaName(_ name: String?, for session: SteamWebSession) {
    guard let cleaned = SteamWebSession.normalizedPersonaName(name),
      let current = steamWebSession, current.hasSameCredentials(as: session),
      current.personaName != cleaned
    else { return }
    let updated = current.withPersonaName(cleaned)
    steamWebSession = updated
    persist(updated)
  }

  /// Fetches the signed-in Steam Community account's persona name when not yet cached, at most
  /// once per session cookie. Transient network errors leave the session intact and fall back
  /// cleanly; an ended session is forgotten as anywhere else.
  func refreshSteamWebPersonaName() async {
    guard let current = steamWebSession, current.personaName == nil,
      personaAttemptedCookie != current.cookie
    else { return }
    if let existing = personaTask {
      await existing.value
      return
    }
    personaAttemptedCookie = current.cookie
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      var used: SteamWebSession?
      do {
        guard let session = try await self.currentSteamWebSession(),
          session.personaName == nil
        else { return }
        used = session
        let name = try await self.service.fetchPersonaName(account: session)
        self.rememberSteamWebPersonaName(name, for: session)
      } catch is SteamSignInRequired {
        self.forgetSteamWebSession(endedWith: used)
      } catch is CancellationError {
        if self.personaAttemptedCookie == current.cookie { self.personaAttemptedCookie = nil }
      } catch {
        AppLog.debug("Steam web persona name unavailable: \(error.localizedDescription)")
      }
    }
    personaTask = task
    await task.value
    if personaTask == task { personaTask = nil }
  }

  /// Subscribes the signed-in account to an item on Steam, or unsubscribes it, and marks what
  /// Steam accepted. Without a session, or once Steam has ended it, throws `SteamSignInRequired`.
  func setSubscribed(_ subscribed: Bool, itemID: String) async throws {
    var used: SteamWebSession?
    do {
      guard let session = try await currentSteamWebSession() else { throw SteamSignInRequired() }
      used = session
      try await service.setSubscribed(subscribed, itemID: itemID, account: session)
      if steamWebSession?.steamID == session.steamID {
        if subscribed { subscribedIDs.insert(itemID) } else { subscribedIDs.remove(itemID) }
        if subscriptionReads > 0 { editsDuringReads.append((itemID, subscribed)) }
        // The subscriptions Back keeps no longer list what the account subscribes to: Back reads them again.
        for index in history.indices where history[index].query.source == .subscriptions {
          history[index].kept = nil
        }
      }
    } catch is SteamSignInRequired {
      forgetSteamWebSession(endedWith: used)
      throw SteamSignInRequired()
    }
  }

  /// Comments on `item` starting at `start` from Steam's public thread; no sign-in is needed.
  func comments(for item: WorkshopItem, start: Int = 0, count: Int = 10) async throws -> WorkshopComments {
    guard let creator = item.creatorID else { return WorkshopComments(total: 0, comments: []) }
    return try await service.comments(itemID: item.id, creatorID: creator, start: start, count: count)
  }

  /// The ids of subscribed wallpapers not in `installed`, asking Steam for every page of
  /// subscriptions. Throws `SteamSignInRequired` when the session has ended.
  func missingSubscriptions(installed: Set<String>) async throws -> [WorkshopItem] {
    var used: SteamWebSession?
    do {
      guard let session = try await currentSteamWebSession() else { throw SteamSignInRequired() }
      used = session
      let result = try await service.subscribedIDsAndName(account: session)
      rememberSteamWebPersonaName(result.name, for: session)
      let ids = result.ids.filter { !installed.contains($0) }
      return try await service.details(ids: ids).filter { $0.collectionSize == nil }
    } catch is SteamSignInRequired {
      // Only the session Steam refused: a sign-in made while it answered stays.
      forgetSteamWebSession(endedWith: used)
      throw SteamSignInRequired()
    }
  }

  /// The favorite wallpapers not in `installed`, asking Steam for every page of favorites.
  /// Throws `SteamSignInRequired` when the session has ended.
  func missingFavorites(installed: Set<String>) async throws -> [WorkshopItem] {
    var used: SteamWebSession?
    do {
      guard let session = try await currentSteamWebSession() else { throw SteamSignInRequired() }
      used = session
      let result = try await service.favoriteIDsAndName(account: session, order: favoritesOrder)
      rememberSteamWebPersonaName(result.name, for: session)
      let ids = result.ids.filter { !installed.contains($0) }
      return try await service.details(ids: ids).filter { $0.collectionSize == nil }
    } catch is SteamSignInRequired {
      forgetSteamWebSession(endedWith: used)
      throw SteamSignInRequired()
    }
  }

  /// The wallpapers in collection `id` not in `installed`, in the collection's own order.
  func missingCollectionItems(id: String, installed: Set<String>) async throws -> [WorkshopItem] {
    let ids = try await service.collectionItemIDs(id: id).filter { !installed.contains($0) }
    return try await service.details(ids: ids).filter { $0.collectionSize == nil }
  }

  /// The session to read with: the one held, renewed first when its cookie has run out. Readers
  /// that arrive during a renewal wait for that one. Steam refusing the renewal throws
  /// `SteamSignInRequired`; the caller forgets the session.
  func currentSteamWebSession() async throws -> SteamWebSession? {
    if let webSessionRestore, steamWebSession == nil { await webSessionRestore.value }
    guard let session = steamWebSession else { return nil }
    guard session.needsRenewal(at: now()) else { return session }
    let renewal = webSessionRenewal ?? Task { [service] in try await service.renew(session) }
    webSessionRenewal = renewal
    do {
      let renewed = try await renewal.value
      if webSessionRenewal == renewal {
        webSessionRenewal = nil
        // A sign-out or another sign-in while Steam answered keeps what it set.
        if let current = steamWebSession, current.hasSameCredentials(as: session) {
          let merged = current.personaName.map(renewed.withPersonaName) ?? renewed
          steamWebSession = merged
          persist(merged)
        }
      }
      return steamWebSession
    } catch {
      if webSessionRenewal == renewal { webSessionRenewal = nil }
      throw error
    }
  }

  /// The session a page of `query` is read with. An account's own list needs one; any other is
  /// read with the session when there is one, so Steam lists what it shows that account (the
  /// age-rated items its preferences allow, as its region allows), and anonymously without.
  /// A session Steam refuses to renew is forgotten and such a list read anonymously.
  private func readingSession(for query: WorkshopQuery) async throws -> SteamWebSession? {
    if query.source.isPersonal { return try await currentSteamWebSession() }
    do {
      return try await currentSteamWebSession()
    } catch is SteamSignInRequired {
      if let held = steamWebSession, held.needsRenewal(at: now()) { forgetSteamWebSession(endedWith: held) }
      return nil
    }
  }

  /// Saves `session` for later launches. The store logs a failure.
  private func persist(_ session: SteamWebSession) {
    try? webSessions?.save(session)
  }

  /// Forgets `session` once Steam has ended it, unless another sign-in has replaced it since;
  /// nil (no request had a session yet) forgets the current one.
  private func forgetSteamWebSession(endedWith session: SteamWebSession?) {
    guard session == nil || steamWebSession?.hasSameCredentials(as: session) == true else { return }
    forgetSteamWebSession()
  }

  /// Drops the session Steam ended, and the saved one with it.
  private func forgetSteamWebSession() {
    dropSteamWebSession()
    if committedQuery?.source.isPersonal == true { clearResults() }
    // Steam ended it, so a saved copy the keychain keeps signs no one in; the store logs why.
    try? webSessions?.remove()
  }

  /// Drops the session here; the saved one is the caller's.
  private func dropSteamWebSession() {
    webSessionRestore?.cancel()
    webSessionRenewal?.cancel()
    webSessionRenewal = nil
    personaTask?.cancel()
    personaTask = nil
    personaAttemptedCookie = nil
    steamWebSession = nil
    subscribedIDs = []
    subscriptionsReadFor = nil
  }

  func loadPage(_ page: Int) {
    guard let committedQuery, page >= 1, page <= totalPages else { return }
    load(WorkshopRequest(query: committedQuery, page: page))
  }

  func retrySearch() {
    guard let failedRequest else { return }
    load(failedRequest)
  }

  /// Drops every in-flight fetch. Cached pages survive unless the query changed or the caller
  /// asked for fresh results; the new cache id keeps late completions of old fetches out.
  private func resetCache(for query: WorkshopQuery?) {
    for task in steamFetches.values { task.cancel() }
    for task in screenedFetches.values { task.cancel() }
    collectionFetch?.cancel()
    collectionFetch = nil
    steamFetches = [:]
    screenedFetches = [:]
    cacheID = UUID()
    if let query { cache = PageCache(query: query) }
  }

  /// Pages of the same collection share the ordered IDs, including while Steam is answering.
  private func collectionIDs(_ id: String) async throws -> [String] {
    try Task.checkCancellation()
    if let ids = cache.collectionIDs { return ids }
    if let collectionFetch { return try await collectionFetch.value }
    let cacheID = cacheID
    let fetch = Task {
      defer { if self.cacheID == cacheID { collectionFetch = nil } }
      try Task.checkCancellation()
      let ids = try await service.collectionItemIDs(id: id)
      try Task.checkCancellation()
      cache.collectionIDs = ids
      return ids
    }
    collectionFetch = fetch
    return try await fetch.value
  }

  /// One Steam page of `query`. When Steam refuses the held session on a public list, the ended
  /// session is forgotten and the page is read as anyone instead of failing.
  private func readPage(
    _ number: Int, query: WorkshopQuery, pendingMembership: Task<[String], Error>? = nil
  ) async throws -> WorkshopPage {
    let account = try await readingSession(for: query)
    // Replaced while a saved sign-in or a renewal was awaited: Steam is not asked at all.
    try Task.checkCancellation()
    let members: @Sendable (String) async throws -> [String] = { id in
      if let pendingMembership { return try await pendingMembership.value }
      return try await self.collectionIDs(id)
    }
    do {
      let page = try await service.page(for: query, page: number, account: account, collectionIDs: members)
      if let account { rememberSteamWebPersonaName(page.accountName, for: account) }
      return page
    } catch is SteamSignInRequired where !query.source.isPersonal && account != nil {
      forgetSteamWebSession(endedWith: account)
      try Task.checkCancellation()
      return try await service.page(for: query, page: number, account: nil, collectionIDs: members)
    }
  }

  /// Starts, or joins, the fetch of one panel page for the cache that asks, `cacheID`, which the
  /// caller takes when the page is asked for. A cache replaced since gets nothing, so a request
  /// made for an earlier search never reaches Steam or fills the new cache; and a fetch is only
  /// joined by the same request, never by another query's page of the same number.
  private func fetchSteamPage(_ request: WorkshopRequest, cacheID: UUID) -> Task<WorkshopPage, Error> {
    guard cacheID == self.cacheID else { return Task { throw CancellationError() } }
    if let task = steamFetches[request] { return task }
    let (number, query) = (request.page, request.query)
    // A page requested during a membership read shares its outcome even if Steam answers
    // before this page gets a turn to run. A retry requested after failure gets a fresh read.
    let task = Task { [weak self, pendingMembership = collectionFetch] in
      defer { if let self, self.cacheID == cacheID { self.steamFetches[request] = nil } }
      guard let self else { throw CancellationError() }
      try Task.checkCancellation()
      let result: WorkshopPage
      if Self.fillsPages(query) {
        result = try await self.filledPage(number, query: query, cacheID: cacheID)
      } else {
        result = try await self.readPage(number, query: query, pendingMembership: pendingMembership)
      }
      try Task.checkCancellation()
      // Only the cache that asked keeps the page; a superseded fetch is simply dropped.
      if self.cacheID == cacheID {
        self.cache.steamPages[number] = result
        self.onPreviewsAvailable?(result.items.compactMap(\.previewURL))
      }
      return result
    }
    steamFetches[request] = task
    return task
  }

  /// Whether a panel page is filled from several Steam pages: collections while an age rating
  /// is hidden, which Steam cannot apply to them, so its pages come back with gaps.
  private static func fillsPages(_ query: WorkshopQuery) -> Bool {
    query.source == .collections
      && WorkshopService.screensRatings(tags: query.tags, excludedTags: query.excludedTags)
  }

  /// A panel page of screened collections, filled from as many Steam pages as it takes, on from
  /// where the page before it stopped, so paging forward and back shows each collection once.
  /// A page jumped to before the one ahead of it was shown starts where the pages read so far
  /// suggest; that start, the page count and the result count are estimates.
  private func filledPage(_ number: Int, query: WorkshopQuery, cacheID: UUID) async throws -> WorkshopPage {
    let start = cache.pageStarts[number] ?? estimatedStart(of: number)
    var position: SteamPosition? = start
    var items: [WorkshopItem] = []
    var steamPageCount = 1
    var steamCount = 0
    var read = 0
    while let current = position, items.count < Self.pageSize, read < Self.maxSteamPagesPerPage {
      // A search, refresh or another list replaced this cache: read no more of Steam for it.
      guard self.cacheID == cacheID, !Task.isCancelled else { throw CancellationError() }
      // The next Steam page is likely needed too; asking for it now overlaps the two fetches.
      if let known = cache.screenedPages.values.first?.totalPages, current.page < min(Self.maxPages, known) {
        _ = fetchScreenedPage(current.page + 1, query: query, cacheID: cacheID)
      }
      let steam = try await fetchScreenedPage(current.page, query: query, cacheID: cacheID).value
      read += 1
      steamPageCount = min(Self.maxPages, max(1, steam.totalPages))
      steamCount = steam.totalCount
      let kept = steam.items.dropFirst(current.offset)
      let taken = kept.prefix(Self.pageSize - items.count)
      items += taken
      if taken.count < kept.count {
        position = SteamPosition(page: current.page, offset: current.offset + taken.count)
      } else {
        position = current.page < steamPageCount ? SteamPosition(page: current.page + 1, offset: 0) : nil
      }
    }
    guard self.cacheID == cacheID else { throw CancellationError() }
    if cache.pageStarts[number] == nil { cache.pageStarts[number] = start }
    cache.pageCounts[number] = items.count
    guard let next = position else {
      // A page cut short by the read limit holds fewer than 30, so count what each one showed.
      let before = (1..<number).reduce(0) { $0 + (cache.pageCounts[$1] ?? Self.pageSize) }
      return WorkshopPage(items: items, page: number, totalPages: number, totalCount: before + items.count)
    }
    if cache.pageStarts[number + 1] == nil { cache.pageStarts[number + 1] = next }
    let steamPagesPerPage = max(1, next.progress / Double(number))
    let remaining = Int(((Double(steamPageCount) - next.progress) / steamPagesPerPage).rounded())
    return WorkshopPage(
      items: items, page: number, totalPages: min(Self.maxPages, number + max(1, remaining)),
      totalCount: max(number * Self.pageSize, Int(Double(steamCount) / steamPagesPerPage)))
  }

  /// Where a panel page not reached from the one before it most likely starts: on from the
  /// nearest known start before it, at the rate the pages read so far consumed Steam's.
  private func estimatedStart(of number: Int) -> SteamPosition {
    let before = cache.pageStarts.filter { $0.key < number }.max { $0.key < $1.key } ?? (key: 1, value: .start)
    let furthest = cache.pageStarts.max { $0.key < $1.key } ?? (key: 1, value: .start)
    let rate = furthest.key > 1 ? max(1, furthest.value.progress / Double(furthest.key - 1)) : 1
    let page = Int(before.value.progress + Double(number - before.key) * rate) + 1
    let last = cache.screenedPages.values.first.map { min(Self.maxPages, max(1, $0.totalPages)) } ?? page
    return SteamPosition(page: min(page, last), offset: 0)
  }

  /// Starts, or joins, the fetch of one screened Steam page of collections for the cache that
  /// asks, `cacheID`. A cache that was replaced gets nothing, so its query never reaches the new one.
  private func fetchScreenedPage(_ number: Int, query: WorkshopQuery, cacheID: UUID) -> Task<WorkshopPage, Error> {
    guard cacheID == self.cacheID else { return Task { throw CancellationError() } }
    if let page = cache.screenedPages[number] { return Task { page } }
    if let task = screenedFetches[number] { return task }
    let task = Task { [weak self] in
      defer { if let self, self.cacheID == cacheID { self.screenedFetches[number] = nil } }
      guard let self else { throw CancellationError() }
      let result = try await self.readPage(number, query: query)
      try Task.checkCancellation()
      if self.cacheID == cacheID { self.cache.screenedPages[number] = result }
      return result
    }
    screenedFetches[number] = task
    return task
  }

  /// Steam's own `total_pages` is already clamped to 1,000; clamping again keeps the panel's
  /// page count within that limit whatever a page says, so no page beyond it is ever offered.
  private func publish(_ result: WorkshopPage, for request: WorkshopRequest, cacheID: UUID) {
    var seen = Set<String>()
    items = result.items.filter { seen.insert($0.id).inserted }
    totalCount = result.totalCount
    totalPages = min(Self.maxPages, max(1, result.totalPages))
    reachableCount = min(result.totalCount, totalPages * Self.pageSize)
    page = min(totalPages, request.page)
    hasLoaded = true
    isDegraded = result.isDegraded
    committedQuery = request.query
    sourceTitle = result.title
    failedRequest = nil
    // A failed prefetch is simply retried as an ordinary load when the user gets there.
    if prefetchesNextPage, page < totalPages, cache.steamPages[page + 1] == nil {
      _ = fetchSteamPage(WorkshopRequest(query: request.query, page: page + 1), cacheID: cacheID)
    }
  }

  private func load(_ request: WorkshopRequest) {
    lastRequest = request
    resumeRequest = nil
    searchTask?.cancel()
    // A cache built for another query holds nothing this one can use.
    if cache.query != request.query { resetCache(for: request.query) }
    let token = UUID()
    generation = token
    errorMessage = nil
    // The cache this request is made for, taken now: a search that replaces it before the task
    // below runs makes the request stale, and nothing of it reaches Steam or the new cache.
    let cacheID = cacheID
    // Paging back to a page already read shows it at once, never as loading.
    if let cached = cache.steamPages[request.page] {
      isLoading = false
      publish(cached, for: request, cacheID: cacheID)
      return
    }
    isLoading = true
    let fetch = fetchSteamPage(request, cacheID: cacheID)
    searchTask = Task { [weak self] in
      guard let self else { return }
      defer { if self.generation == token { self.isLoading = false } }
      do {
        let result = try await fetch.value
        guard self.generation == token, !Task.isCancelled else { return }
        self.publish(result, for: request, cacheID: cacheID)
      } catch {
        guard self.generation == token, !Task.isCancelled, !(error is CancellationError) else { return }
        AppLog.warn("Workshop \(request.query.source.key) page \(request.page) failed: \(error.localizedDescription)")
        if error is SteamSignInRequired {
          // The session ended: drop it and the stale tiles, so the panel offers signing in again.
          self.forgetSteamWebSession()
          self.clearResults()
        } else if self.committedQuery?.source != request.query.source {
          self.clearResults()
        }
        self.errorMessage = error.localizedDescription
        self.failedRequest = request
      }
    }
  }

  func cancelSearch() {
    searchTask?.cancel()
    resetCache(for: nil)
    generation = UUID()
    isLoading = false
  }

  /// The panel closed: the search, filters, selection, page and Back's lists stay, but not the
  /// pages read for them; `loadIfNeeded()` reads the page on show again on the next visit, and
  /// Back reads its lists again at the page each was left on. Where each panel page starts among
  /// screened Steam pages stays too, so a page read again holds what it held. A place an earlier
  /// close left stays until a visit reads it. Prefetching stops with the panel.
  func unload() {
    prefetchesNextPage = false
    onPreviewsAvailable = nil
    let resume = isLoading
      ? lastRequest
      : committedQuery.map { WorkshopRequest(query: $0, page: page) } ?? failedRequest ?? resumeRequest
    cancelSearch()
    cache.dropPages()
    for index in history.indices { history[index].kept?.cache.dropPages() }
    clearResults()
    failedRequest = nil
    errorMessage = nil
    resumeRequest = resume
  }

  /// A visit to Discover: shows the list `unload()` left at its page, or starts the first search,
  /// unless a list is already on show or loading.
  func loadIfNeeded() {
    guard !hasLoaded, !isLoading else { return }
    if let resumeRequest { load(resumeRequest) } else { search() }
  }

}

/// A place among Steam's screened pages: the page, and how many of the tiles it kept come before.
private struct SteamPosition: Equatable {
  static let start = SteamPosition(page: 1, offset: 0)
  var page: Int
  var offset: Int

  /// How many Steam pages lie before this place, a partly read one by the share read.
  var progress: Double { Double(page - 1) + Double(offset) / Double(WorkshopService.pageSize) }
}

/// The panel pages read for one query, which paging back is served from: what a search starts
/// afresh, and what Back puts back with the list it returns to.
private struct PageCache {
  /// The query the pages were read for; nil before the first search.
  var query: WorkshopQuery?
  var collectionIDs: [String]?
  /// Panel pages, keyed by page number.
  var steamPages: [Int: WorkshopPage] = [:]
  /// For panel pages filled from several Steam pages: the screened Steam pages, keyed by
  /// Steam's page number, and where each panel page starts.
  var screenedPages: [Int: WorkshopPage] = [:]
  var pageStarts: [Int: SteamPosition] = [1: .start]
  /// How many collections each filled panel page showed, for the count once the last is reached.
  var pageCounts: [Int: Int] = [:]

  /// Lets go of the pages read, keeping the query and where each panel page starts.
  mutating func dropPages() {
    collectionIDs = nil
    steamPages = [:]
    screenedPages = [:]
  }
}

/// A list Discover showed, kept so Back can show it again as it was left.
private struct BrowsingState {
  /// What was asked for last: the list on show, or a search on its way to replace it.
  let query: WorkshopQuery
  /// The page on show and the pages read for its query, which Back shows without asking Steam.
  /// Nil when none was on show, or once a sign-in or sign-out made them stale: Back then reads
  /// the list again from its first page.
  var kept: (page: Int, cache: PageCache)?
  let selectedItem: WorkshopItem?
  /// Where the panel's grid was on the list, in points from its top.
  let scrollOffset: Double
}
