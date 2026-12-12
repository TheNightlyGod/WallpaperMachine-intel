import SwiftUI

/// Settings › Library & Steam: where wallpapers live, the folders the library follows, SteamCMD, the shared scene resources, the
/// Workshop updates check, how many downloads run at once, background rendering of sharper previews, and the Steam account.
struct LibrarySettingsSection: View {
  private static let folder = SettingsItem.Group("folder")
  private static let linked = SettingsItem.Group("linked-folders", title: "Linked folders")
  private static let steamCMD = SettingsItem.Group("steamcmd", title: "SteamCMD")
  private static let scene = SettingsItem.Group("scene", title: "Shared scene resources")
  private static let updates = SettingsItem.Group("updates", title: "Workshop updates")
  private static let downloads = SettingsItem.Group("downloads", title: "Downloads")
  private static let previews = SettingsItem.Group("previews", title: "Sharper previews")
  private static let account = SettingsItem.Group("account")

  static let libraryFolder = SettingsItem(
    id: "library.folder", section: .library, group: folder, title: "Wallpaper library",
    keywords: ["Show in Finder", "Change in Storage…"])

  static let linkedFolders = SettingsItem(
    id: "library.linked-folders", section: .library, group: linked, title: "Link a folder",
    note:
      "Wallpapers you put in a linked folder are added to the library. With Mirror deletions on, a file you delete there leaves the library too; otherwise its wallpaper stays.",
    keywords: ["Link Folder…", "Mirror deletions", "Unlink"])

  static let steamStatus = SettingsItem(
    id: "library.steamcmd-status", section: .library, group: steamCMD, title: "Installation",
    keywords: [
      "Not installed", "Checking SteamCMD…", "Downloading SteamCMD…", "Extracting SteamCMD…",
      "Validating SteamCMD…", "Saving installation…", "Ready", "Installation cancelled",
      "Setup needs attention", "SteamCMD installation progress",
    ])
  static let steamActions = SettingsItem(
    id: "library.steamcmd-actions", section: .library, group: steamCMD, title: "Install SteamCMD",
    note: "Installation changes are unavailable while downloads are running.",
    keywords: [
      "Reinstall…", "Continue installation", "Cancel installation", "Locate…",
      "Allow this SteamCMD…",
    ])
  static let steamCandidate = SettingsItem(
    id: "library.steamcmd-candidate", section: .library, group: steamCMD,
    title: "Downloaded installation", keywords: ["Show in Finder", "Discard…"])

  static let sceneStatus = SettingsItem(
    id: "library.scene-status", section: .library, group: scene, title: "Installation",
    keywords: [
      "Waiting for SteamCMD setup.", "Waiting for your Steam sign-in.",
      "Waiting for your go-ahead on the download.", "Installed. Scene wallpapers can play.",
      "Not installed. Scene wallpapers cannot play yet.", "Shared resources download progress",
    ])
  static let sceneActions = SettingsItem(
    id: "library.scene-actions", section: .library, group: scene, title: "Download from Steam…",
    note:
      "Steam downloads the full Windows version to a temporary folder, and only the shared resources are kept. No Windows programs are run. You need several GB of free space and a Steam account that owns Wallpaper Engine.",
    keywords: [
      "Download again…", "Finish sign-in…", "Cancel queued download", "Cancel download",
      "Continue setup…", "Remove request", "Locate an installation…",
    ])

  static let updatesDaily = SettingsItem(
    id: "library.updates-daily", section: .library, group: updates, title: "Check once a day",
    note:
      "Asks Steam which of your installed Workshop wallpapers have changed since you got them. Only their ids are sent, and no sign-in is needed."
  )
  static let updatesCheck = SettingsItem(
    id: "library.updates-check", section: .library, group: updates, title: "Last check",
    keywords: [
      "Check Now", "Checking…", "Not checked yet.",
      "\("12:00"): everything is up to date.",
      "View in Installed", "Update All (\(1))",
    ])

  static let downloadsAtOnce = SettingsItem(
    id: "library.downloads-at-once", section: .library, group: downloads,
    title: "Downloads at once",
    note:
      "Each download signs in to Steam on its own. More at once mostly helps batches of small wallpapers; large ones share your connection.",
    keywords: [
      "Steam ended one of the sessions, so downloads run one at a time until you reopen the app."
    ])

  static let stillRendering = SettingsItem(
    id: "library.still-rendering", section: .library, group: previews,
    title: "Render sharper previews in the background",
    note:
      "Draws each wallpaper once, out of sight, and keeps a sharp picture of it for the wallpaper carousel. Web wallpapers are drawn without internet access. It uses the GPU while it runs, and waits while the Mac is on battery, in Low Power Mode or hot.",
    keywords: ["Wallpaper carousel", "Pause", "Resume"])

  static let steamAccount = SettingsItem(
    id: "library.steam-account", section: .library, group: account, title: "Steam account",
    note: "You sign in when a download starts.", keywords: ["Log out…", "Not signed in"])
  static let workshopAccount = SettingsItem(
    id: "library.workshop-account", section: .library, group: account, title: "Steam Workshop account",
    note: "Workshop browsing uses a separate sign-in from downloads.",
    keywords: ["Sign in to Steam…", "Show sign-in window", "Sign out of Steam"])
  static let context = SettingsItem(
    id: "library.context", section: .library, group: account,
    title: "Setup, compatibility & account privacy",
    keywords: ["Wallpaper Engine on Steam", "macOS app security"])

  static let items = [
    libraryFolder, linkedFolders, steamStatus, steamActions, steamCandidate, sceneStatus, sceneActions,
    updatesDaily, updatesCheck, downloadsAtOnce, stillRendering, steamAccount, workshopAccount, context,
  ]

  @Environment(PanelController.self) private var controller

  var body: some View {
    SettingsPage(.library) {
      SettingsGroup(Self.folder, in: .library) { LibraryFolderRow() }
      SettingsGroup(Self.linked, in: .library) { LibraryLinkedFolderRows() }
      SettingsGroup(Self.steamCMD, in: .library) { LibrarySteamCMDRows() }
      SettingsGroup(Self.scene, in: .library) { LibrarySceneRows() }
      SettingsGroup(Self.updates, in: .library) { LibraryUpdatesRows() }
      SettingsGroup(Self.downloads, in: .library) { LibraryDownloadsRow() }
      if controller.stillRenderingRow != nil {
        SettingsGroup(Self.previews, in: .library) { LibraryStillRenderingRow() }
      }
      SettingsGroup(Self.account, in: .library) {
        LibraryAccountRow()
        LibraryWorkshopAccountRow()
        SettingsDisclosure(Self.context) { LibraryContextContent() }
      }
    }
    // Row buttons, menus and switches share one size across Settings, the left-aligned action
    // rows (SteamCMD, scene resources) included.
    .controlSize(.small)
  }
}

// MARK: - Sharper previews

/// The switch that allows rendering a still of each wallpaper in the background, how far the
/// rendering is, and Pause or Resume while wallpapers are left.
private struct LibraryStillRenderingRow: View {
  @Environment(PanelController.self) private var controller

  var body: some View {
    if let row = controller.stillRenderingRow {
      DisplaysRow(
        item: LibrarySettingsSection.stillRendering, details: row.status.map { [$0] } ?? [], labelsControl: false
      ) {
        HStack(spacing: 8) {
          if row.offersPause {
            Button {
              controller.launch(PanelActionCoordinator.key("stillRenderingPause"), policy: .latestWins) {
                try await controller.setStillRenderingPaused(!row.isPaused)
              }
            } label: {
              if row.isPaused { Text("Resume") } else { Text("Pause") }
            }
            .buttonStyle(.panelSecondary(size: .small))
            .accessibilityIdentifier("library.still-rendering.pause")
          }
          Toggle(
            noLabel,
            isOn: Binding(
              get: { row.isOn },
              set: { on in
                controller.launch(PanelActionCoordinator.key("stillRendering"), policy: .latestWins) {
                  try await controller.setStillRendering(on)
                }
              })
          )
          .labelsHidden()
          .toggleStyle(.switch)
          .accessibilityLabel(Text("Render sharper previews in the background"))
          .accessibilityIdentifier("library.still-rendering.toggle")
        }
      }
      .announcesChanges(of: row.status)
    }
  }
}

// MARK: - Library folder

private struct LibraryFolderRow: View {
  @Environment(PanelController.self) private var controller

  var body: some View {
    let path = controller.librarySteamSettings.libraryPath
    DisplaysRow(
      item: LibrarySettingsSection.libraryFolder, note: "", details: [path.isEmpty ? L("Unavailable") : path],
      labelsControl: false
    ) {
      HStack(spacing: 8) {
        Button("Change in Storage…") {
          controller.launch(PanelActionCoordinator.key("navigate"), policy: .latestWins) {
            try await controller.openSettings(.storage)
          }
        }
        .buttonStyle(.panelSecondary(size: .small))
        .accessibilityIdentifier("library.folder.openStorage")
        Button("Show in Finder") {
          controller.launch(PanelActionCoordinator.key("showLibrary")) { try await controller.showLibrary() }
        }
        .buttonStyle(.panelSecondary(size: .small))
        .disabled(controller.isStoreBusy)
      }
    }
  }
}

// MARK: - Linked folders

/// One row per linked folder, the go-ahead a mass removal waits for under it, and Link Folder….
private struct LibraryLinkedFolderRows: View {
  @Environment(PanelController.self) private var controller

  var body: some View {
    let rows = controller.linkedFolderRows
    ForEach(rows) { row in
      LinkedFolderRowView(row: row)
    }
    let linkKey = PanelActionCoordinator.key("linkFolder")
    DisplaysRow(item: LibrarySettingsSection.linkedFolders, note: rows.isEmpty ? nil : "", labelsControl: false) {
      Button("Link Folder…") {
        controller.launch(linkKey) { try await controller.linkFolder() }
      }
      .buttonStyle(.panelSecondary(size: .small))
      .disabled(controller.isBusy(linkKey))
      .accessibilityIdentifier("library.linkedFolders.link")
    }
  }
}

private struct LinkedFolderRowView: View {
  let row: LinkedFolderRow

  @Environment(PanelController.self) private var controller

  var body: some View {
    let id = row.id.uuidString
    DisplaysRow(
      item: LibrarySettingsSection.linkedFolders, title: row.path, note: "", details: details,
      isPath: true, warnings: warnings, identity: id, labelsControl: false
    ) {
      HStack(spacing: 8) {
        Toggle(
          "Mirror deletions",
          isOn: Binding(
            get: { row.mirrorsDeletions },
            set: { on in
              controller.launch(PanelActionCoordinator.key("linkedFolderMirror", id: id), policy: .latestWins) {
                try await controller.setLinkedFolderMirrorsDeletions(on, for: row.id)
              }
            })
        )
        .toggleStyle(.switch)
        Button("Unlink") {
          controller.launch(PanelActionCoordinator.key("unlinkFolder", id: id)) {
            try await controller.unlinkFolder(row.id)
          }
        }
        .buttonStyle(.panelSecondary(size: .small))
      }
    }
    if row.heldCount > 0 {
      DisplaysRow(
        item: LibrarySettingsSection.linkedFolders,
        title: L("\(row.heldCount) wallpapers left this folder at once. Move them to the Trash too?"),
        note: "", identity: id + ".held", labelsControl: false
      ) {
        HStack(spacing: 8) {
          Button("Move to Trash", role: .destructive) {
            controller.launch(PanelActionCoordinator.key("linkedFolderRemoveHeld", id: id)) {
              try await controller.removeHeldLinkedFolderWallpapers(row.id)
            }
          }
          .buttonStyle(.panelSecondary(size: .small))
          Button("Keep") {
            controller.launch(PanelActionCoordinator.key("linkedFolderKeepHeld", id: id)) {
              try await controller.keepHeldLinkedFolderWallpapers(row.id)
            }
          }
          .buttonStyle(.panelSecondary(size: .small))
        }
      }
    }
  }

  private var details: [String] {
    var lines = [L("\(row.wallpaperCount) wallpapers")]
    if row.missingCount > 0 { lines.append(L("\(row.missingCount) kept after leaving the folder")) }
    return lines
  }

  private var warnings: [String] {
    var lines: [String] = []
    if row.isUnavailable {
      lines.append(L("The folder can’t be read right now. Nothing is removed until it’s back."))
    }
    if let failure = row.failure { lines.append(failure) }
    return lines
  }
}

// MARK: - SteamCMD

private struct LibrarySteamCMDRows: View {
  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    let setup = controller.steamSetup
    let hasDownload = controller.steamDownloadRows.contains(where: \.isPending)
    let presentation = LibrarySteamCMDPresentation.make(
      setup: setup, hasPendingDownload: hasDownload, isStoreBusy: controller.isStoreBusy)

    // The status is the row's value, which VoiceOver reads after the title.
    DisplaysRow(item: LibrarySettingsSection.steamStatus, note: "", labelsControl: false) {
      Text(verbatim: setup.status)
        .font(.system(size: 12))
        .foregroundStyle(theme.surface.muted.color)
        .accessibilityAddTraits(.updatesFrequently)
    }
    if setup.isBusy, let progress = setup.progress {
      ProgressView(value: min(max(progress, 0), 1))
        .progressViewStyle(.linear)
        .accessibilityLabel(Text("SteamCMD installation progress"))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
    if let detail = setup.errorDetail {
      DisplaysMessageRow(text: detail, isError: true)
    }
    actions(presentation)
    if presentation.showsCandidate, let path = setup.candidatePath {
      DisplaysRow(
        item: LibrarySettingsSection.steamCandidate, details: [path], labelsControl: false
      ) {
        HStack(spacing: 8) {
          Button("Show in Finder") {
            controller.launch(PanelActionCoordinator.key("setupRevealCandidate")) {
              try await controller.revealSteamCMDCandidate()
            }
          }
          .buttonStyle(.panelSecondary(size: .small))
          .disabled(presentation.revealIsDisabled)
          Button("Discard…", role: .destructive) {
            controller.launch(PanelActionCoordinator.key("setupDiscardCandidate")) {
              try await controller.discardSteamCMDCandidate()
            }
          }
          .buttonStyle(.panelSecondary(size: .small))
          .disabled(presentation.discardIsDisabled)
        }
      }
    }
    if presentation.showsDownloadsNote {
      DisplaysItemNote(item: LibrarySettingsSection.steamActions, forced: true)
    }
    // An empty view that is always there, so the error is read out when it arrives.
    Color.clear.frame(height: 0).accessibilityHidden(true).announcesChanges(of: setup.errorDetail)
  }

  /// Install, Reinstall… or Continue, Locate… and Allow this SteamCMD…; Cancel while setup works.
  private func actions(_ presentation: LibrarySteamCMDPresentation) -> some View {
    HStack(spacing: 8) {
      if presentation.showsCancel {
        Button("Cancel installation") {
          controller.launch(PanelActionCoordinator.key("setupCancel")) {
            try await controller.cancelSteamCMDSetup()
          }
        }
        .buttonStyle(.panelSecondary(size: .small))
        .disabled(presentation.cancelIsDisabled)
      }
      if let primary = presentation.primary {
        button(title(of: primary), prominent: presentation.primaryIsProminent) {
          controller.launch(PanelActionCoordinator.key("setupInstall")) {
            try await controller.installSteamCMD()
          }
        }
        .disabled(presentation.primaryIsDisabled)
      }
      if presentation.showsLocate {
        Button("Locate…") {
          controller.launch(PanelActionCoordinator.key("setupLocate")) {
            try await controller.locateSteamCMD()
          }
        }
        .buttonStyle(.panelSecondary(size: .small))
        .disabled(presentation.locateIsDisabled)
      }
      if presentation.showsApprove {
        Button("Allow this SteamCMD…") {
          controller.launch(PanelActionCoordinator.key("setupApprove")) {
            try await controller.approveSteamCMD()
          }
        }
        .buttonStyle(.panelSecondary(size: .small))
        .disabled(presentation.approveIsDisabled)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  private func title(of primary: LibrarySteamCMDPresentation.Primary) -> LocalizedStringKey {
    switch primary {
    case .install: "Install SteamCMD"
    case .reinstall: "Reinstall…"
    case .continueInstallation: "Continue installation"
    }
  }

  @ViewBuilder
  private func button(_ title: LocalizedStringKey, prominent: Bool, _ action: @escaping () -> Void)
    -> some View
  {
    if prominent {
      Button(title, action: action).buttonStyle(.panelPrimary(size: .small))
    } else {
      Button(title, action: action).buttonStyle(.panelSecondary(size: .small))
    }
  }
}

// MARK: - Shared scene resources

private struct LibrarySceneRows: View {
  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    let presentation = LibrarySceneResourcesPresentation.make(
      scene: controller.steamDownloadRow(for: WorkshopStore.sceneAssetsRequestID),
      request: controller.downloadRequestRow(for: WorkshopStore.sceneAssetsRequestID),
      isInstalled: controller.workshop.sceneAssetsReady,
      assetsWarning: controller.workshop.sceneAssetsFailure,
      setupIsBusy: controller.steamSetup.isBusy, isStoreBusy: controller.isStoreBusy)

    DisplaysRow(item: LibrarySettingsSection.sceneStatus, note: "", labelsControl: false) {
      Text(verbatim: presentation.status)
        .font(.system(size: 12))
        .foregroundStyle(theme.surface.muted.color)
        .multilineTextAlignment(.trailing)
        .accessibilityAddTraits(.updatesFrequently)
    }
    if presentation.isPending {
      ProgressBar(value: presentation.progress)
        .accessibilityLabel(Text("Shared resources download progress"))
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
    if let error = presentation.error { DisplaysMessageRow(text: error, isError: true) }
    ForEach(presentation.warnings, id: \.self) { DisplaysMessageRow(text: $0) }
    actions(presentation)
    DisplaysItemNote(item: LibrarySettingsSection.sceneActions, forced: true)
      .announcesChanges(of: presentation.error)
  }

  private func actions(_ presentation: LibrarySceneResourcesPresentation) -> some View {
    let busy = controller.isStoreBusy
    return HStack(spacing: 8) {
      ForEach(presentation.actions.indices, id: \.self) { index in
        let action = presentation.actions[index]
        let prominent = presentation.isProminent(action)
        Group {
          if prominent {
            Button(title(of: action)) { run(action) }.buttonStyle(.panelPrimary(size: .small))
          } else if action == .removeRequest {
            Button(title(of: action), role: .destructive) { run(action) }
              .buttonStyle(.panelSecondary(size: .small))
          } else {
            Button(title(of: action)) { run(action) }.buttonStyle(.panelSecondary(size: .small))
          }
        }
        .disabled(action == .locate ? presentation.locateIsDisabled : busy)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  private func title(of action: LibrarySceneResourcesPresentation.Action) -> LocalizedStringKey {
    switch action {
    case .finishSignIn: "Finish sign-in…"
    case .cancelQueuedDownload: "Cancel queued download"
    case .cancelDownload: "Cancel download"
    case .continueSetup: "Continue setup…"
    case .removeRequest: "Remove request"
    case .download(let installed): installed ? "Download again…" : "Download from Steam…"
    case .locate: "Locate an installation…"
    }
  }

  private func run(_ action: LibrarySceneResourcesPresentation.Action) {
    let id = WorkshopStore.sceneAssetsRequestID
    switch action {
    case .finishSignIn, .continueSetup:
      controller.downloads.openDialog(for: nil)
    case .cancelQueuedDownload, .cancelDownload:
      controller.downloads.perform(.cancel, forItem: id)
    case .removeRequest:
      controller.launch(PanelActionCoordinator.key("removeDownloadRequest", id: id)) {
        try await controller.removeDownloadRequest(id: id)
      }
    case .download:
      // The dialog opens unless the download is already on its way.
      controller.downloads.requestSceneAssets()
    case .locate:
      controller.launch(PanelActionCoordinator.key("locateAssets")) {
        try await controller.locateSceneAssets()
      }
    }
  }
}

// MARK: - Workshop updates

private struct LibraryUpdatesRows: View {
  @Environment(PanelController.self) private var controller
  @Environment(\.locale) private var locale

  var body: some View {
    let model = controller.displaysSettings
    let settings = controller.librarySteamSettings
    let updates = controller.workshopUpdates
    let busy = controller.isStoreBusy
    let updateAllKey = PanelActionCoordinator.key("workshopUpdateAll")
    let presentation = LibraryUpdatesPresentation.make(
      updates: updates, isUpdatingAll: controller.isBusy(updateAllKey), isStoreBusy: busy)

    SettingsRow(LibrarySettingsSection.updatesDaily) {
      Toggle(
        noLabel,
        isOn: model.binding(
          PanelActionCoordinator.key("setting", detail: "workshopUpdateChecks"),
          current: settings.workshopUpdateChecks
        ) { try await controller.setWorkshopUpdateChecks($0) }
      )
      .toggleStyle(.switch)
      .labelsHidden()
      .disabled(busy)
    }
    DisplaysRow(
      item: LibrarySettingsSection.updatesCheck, note: LibraryUpdatesNote.text(updates, locale: locale),
      labelsControl: false
    ) {
      Button(updates.isChecking ? "Checking…" : "Check Now") {
        controller.launch(PanelActionCoordinator.key("workshopCheckUpdates")) {
          try await controller.checkWorkshopUpdates()
        }
      }
      .buttonStyle(.panelSecondary(size: .small))
      .disabled(busy || updates.isChecking)
    }
    .announcesChanges(of: updates.errorMessage)
    if presentation.showsActions && controller.settings.search.shows(LibrarySettingsSection.updatesCheck) {
      TagFlow(spacing: 8, centersRows: true) {
        Button("Update All (\(presentation.updateCount))") {
          controller.launch(updateAllKey) {
            try await controller.updateAllWorkshopItems()
          }
        }
        .buttonStyle(.panelPrimary(size: .small))
        .disabled(presentation.updateAllIsDisabled)
        .accessibilityIdentifier("library.updates.updateAll")
        Button("View in Installed") {
          controller.launch(PanelActionCoordinator.key("navigate"), policy: .latestWins) {
            try await controller.showInstalledUpdates()
          }
        }
        .buttonStyle(.panelSecondary(size: .small))
        .accessibilityIdentifier("library.updates.viewInInstalled")
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
    }
    if let error = updates.errorMessage, !error.isEmpty {
      DisplaysMessageRow(text: error, isError: true)
    }
  }
}

// MARK: - Downloads at once

private struct LibraryDownloadsRow: View {
  @Environment(PanelController.self) private var controller

  var body: some View {
    let model = controller.displaysSettings
    let settings = controller.librarySteamSettings
    let account = controller.steamAccount
    // The setting is the ceiling; after Steam ends a session downloads run one at a time.
    let serialNow = settings.concurrentDownloads > 1 && account.downloadsRunOneAtATimeAfterConflict
    SettingsRow(
      LibrarySettingsSection.downloadsAtOnce,
      note: serialNow
        ? L("Steam ended one of the sessions, so downloads run one at a time until you reopen the app.")
        : nil
    ) {
      Picker(
        noLabel,
        selection: model.binding(
          PanelActionCoordinator.key("setting", detail: "concurrentDownloads"),
          current: settings.concurrentDownloads
        ) { try await controller.setConcurrentDownloads($0) }
      ) {
        ForEach(LibraryDownloadsMenu.choices(settings), id: \.self) { Text(verbatim: "\($0)").tag($0) }
      }
      .displaysMenu()
      .disabled(controller.isStoreBusy)
    }
  }
}

// MARK: - Steam account

private struct LibraryWorkshopAccountRow: View {
  @Environment(PanelController.self) private var controller

  var body: some View {
    let session = controller.workshop.steamWebSession
    let identity = LibraryWorkshopAccountNote.identity(
      isSignedIn: session != nil, personaName: session?.personaName)
    DisplaysRow(
      item: LibrarySettingsSection.workshopAccount,
      details: identity.map { [$0] } ?? [],
      labelsControl: false
    ) {
      if session != nil {
        Button("Sign out of Steam") { controller.workshopBrowser.signOutOfSteam() }
          .buttonStyle(.panelSecondary(size: .small))
      } else if controller.workshop.isSigningInToSteamWeb {
        Button("Show sign-in window") { controller.workshopBrowser.signInToSteam() }
          .buttonStyle(.panelSecondary(size: .small))
      } else {
        Button("Sign in to Steam…") { controller.workshopBrowser.signInToSteam() }
          .buttonStyle(.panelSecondary(size: .small))
      }
    }
    .task(id: session?.steamID) {
      guard session != nil, session?.personaName == nil else { return }
      controller.launch(PanelActionCoordinator.key("steamWebPersona")) {
        try await controller.refreshSteamWebPersonaName()
      }
    }
  }
}

private struct LibraryAccountRow: View {
  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme
  @State private var showsQRSignIn = false

  var body: some View {
    let account = controller.steamAccount.saved
    let hasDownload = controller.steamDownloadRows.contains(where: \.isPending)
    DisplaysRow(
      item: LibrarySettingsSection.steamAccount,
      note: LibraryAccountNote.text(account: account, hasPendingDownload: hasDownload), labelsControl: false
    ) {
      if account != nil {
        Button("Log out…", role: .destructive) {
          controller.launch(PanelActionCoordinator.key("logOutSteam")) {
            try await controller.logOutSteam()
          }
        }
        .buttonStyle(.panelSecondary(size: .small))
        .disabled(hasDownload || controller.isStoreBusy)
      } else if let qr = controller.steamQRSession {
        Button("Sign in with a QR code…") {
          showsQRSignIn = true
          if qr.qr == .idle {
            controller.launch(PanelActionCoordinator.key("startSteamQRSignIn")) { try await controller.startSteamQRSignIn() }
          }
        }
        .buttonStyle(.panelSecondary(size: .small))
        .disabled(hasDownload)
        .popover(isPresented: $showsQRSignIn) {
          SteamQRSignInSection(session: qr) { showsQRSignIn = false }
            .padding(14)
            .frame(width: 340)
            .panelPresentationLocale()
            .onDisappear {
              guard !qr.isSignedIn else { return }
              controller.launch(PanelActionCoordinator.key("cancelSteamQRSignIn")) { try await controller.cancelSteamQRSignIn() }
            }
        }
      } else {
        Text("Not signed in")
          .font(.system(size: 12))
          .foregroundStyle(theme.surface.muted.color)
      }
    }
  }
}

/// The disclosure's paragraphs, where the shared assets are, and the two pages that explain more.
/// The paragraphs and the path are in the quiet colour; the links are links, in the link colour with
/// the arrow of a page that opens outside the app.
private struct LibraryContextContent: View {
  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    let path = controller.workshop.sceneAssetsURL.path
    VStack(alignment: .leading, spacing: 8) {
      paragraphs(path: path)
        .font(.system(size: 12))
        .foregroundStyle(theme.surface.muted.color)
      // The links wrap where the narrowest page cannot hold them side by side.
      TagFlow(spacing: 16) {
        link("Wallpaper Engine on Steam", ExternalLink.wallpaperEngineStore)
        link("macOS app security", ExternalLink.macOSAppSecurity)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
  }

  private func link(_ title: LocalizedStringKey, _ url: URL) -> some View {
    Button { ExternalLink.open(url) } label: {
      HStack(spacing: 3) {
        Text(title)
        Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
      }
      .font(.system(size: 12))
    }
    .buttonStyle(.panelLink)
  }

  private func paragraphs(path: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(
        "Scene wallpapers need shared resources from a purchased Wallpaper Engine installation. Videos do not. Locate its assets folder or download the shared assets once through Steam. Scene support is experimental; effects and scripts may differ from Windows."
      )
      Text(
        "Steam downloads the Windows version to temporary storage; only shared assets are kept. Windows programs are never run. Allow several GB of temporary space. Imports are copied; original files and your Steam library stay untouched."
      )
      Text(
        "SteamCMD is Valve’s download tool; installing it doesn’t require signing in. Downloading requires a Steam account that owns Wallpaper Engine. Your password and Steam Guard codes go straight to SteamCMD and are not saved by this app. “Keep me signed in” stores Steam’s sign-in on this Mac. Logging out only affects this Mac; other devices stay signed in."
      )
      Text(
        "Approve Steam Guard in the Steam mobile app, or enter the fresh code when requested. Steam may require a new sign-in after expiry or security changes. If Steam reports too many attempts, wait before retrying."
      )
      Text(
        "Allowing SteamCMD applies only to the downloaded copy you confirmed. Gatekeeper and signature checks stay on."
      )
      if !path.isEmpty {
        Text(verbatim: path)
          .font(.system(size: 11.5, design: .monospaced))
          .lineLimit(2)
          .truncationMode(.middle)
      }
    }
  }
}
