import Foundation

/// What the inspector tells about an installed Workshop wallpaper whose author changed it since it
/// was installed, or whose update is on its way: one click downloads the new version, which
/// replaces the installed one once it has arrived whole.
struct WorkshopUpdateNotice: Equatable {
  /// Where the update is, once it has been asked for.
  enum Progress: Equatable {
    case paused
    case waiting
    case downloading(percent: Int?)

    @MainActor
    var announcement: String {
      switch self {
      case .paused: L("Download paused")
      case .waiting: L("The update is waiting to download.")
      case .downloading: L("Downloading the update…")
      }
    }
  }

  /// The notice's one button.
  enum Action: Equatable {
    /// The update is under way: look at the Downloads list.
    case showInDownloads
    /// The update's request waits for SteamCMD or the account: reopen the dialog.
    case continueSetup
    case resume
    /// Ask for the update.
    case update

    @MainActor
    var title: String {
      switch self {
      case .showInDownloads: L("Show in downloads")
      case .continueSetup: L("Continue setup")
      case .resume: L("Resume download")
      case .update: L("Update")
      }
    }
  }

  /// When the author last changed it, if Steam said.
  let updatedAt: Date?
  let setupStage: WorkshopDownloadStage?
  /// Nil until the update is asked for.
  let progress: Progress?
  var action: Action {
    switch progress {
    case .paused: .resume
    case .waiting, .downloading: .showInDownloads
    case nil: setupStage == nil ? .update : .continueSetup
    }
  }
  /// The item's change notes page on the Steam Workshop, when its id is a numeric Workshop id.
  let changelogURL: URL?

  /// An update that has not started downloading yet can be skipped until an even newer revision arrives.
  var canDismiss: Bool { action == .update }

  /// The notice for an installed wallpaper, or nil when it has no update and none is downloading.
  /// `update` is the Workshop's newer version, `request` and `job` the update's own download.
  static func make(
    update: WorkshopItem?, request: DownloadRequestRow?, job: DownloadRow?, id: String? = nil,
    effectiveUpdatedAt: Date? = nil
  ) -> WorkshopUpdateNotice? {
    let underway = job?.isPending == true
    guard update != nil || underway else { return nil }
    var progress: Progress?
    if let job, underway {
      let percent = job.clampedProgress.map { Int(($0 * 100).rounded()) }
      progress = job.isQueued ? .waiting : .downloading(percent: percent)
    } else if let request {
      if request.stage == .ready { progress = request.isPaused ? .paused : .waiting }
    } else if job?.isPaused == true {
      progress = .paused
    }
    let publishedFileID = id ?? update?.id ?? request?.id ?? job?.id
    return WorkshopUpdateNotice(
      updatedAt: effectiveUpdatedAt ?? update?.timeUpdated, setupStage: underway ? nil : request?.stage,
      progress: progress,
      changelogURL: publishedFileID.flatMap(ExternalLink.workshopChangelog(id:)))
  }

  /// The notice's sentence. The date is the numeric one of `locale`.
  @MainActor
  func message(locale: Locale? = nil) -> String {
    if case .downloading(let percent?) = progress {
      return L("Downloading the update… \(percent)%")
    }
    if let progress { return progress.announcement }
    guard let updatedAt else { return L("Its author updated it on the Workshop.") }
    let locale = locale ?? PanelLocale.shared.locale
    let date = updatedAt.formatted(Date.FormatStyle(date: .numeric, time: .omitted).locale(locale))
    return L("Its author updated it on the Workshop on \(date).")
  }
}
