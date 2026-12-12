import AppKit
import SwiftUI
import XCTest

@testable import WallpaperMachine

/// The Settings controls as they are drawn, in a window that is never shown: what VoiceOver calls
/// each one and hints with, how the Quality preset shows Custom, and what the frame-rate slider draws
/// and sends. A page is hosted on its own rather than in its scrolling column, whose content offscreen
/// exposes only its AppKit controls to the accessibility tree.
@MainActor
final class SettingsControlsRenderTests: PanelTestCase {
  /// A Mac on battery with a Reduced quality choice (so the reduced profile's rows are drawn), a
  /// frame-rate limit and render scale that match no preset, and a login item that waits for the
  /// user's approval in System Settings.
  private func prepare(_ panel: PanelFixture) {
    panel.store.snapshotRevision = 1
    var settings = BridgeSnapshotFixtures.settings(
      displays: panel.store.settingsSnapshot.displays, batteryMode: .reducedQuality,
      renderScale: 1, preferredRenderScale: 1, frameRateCap: 45, onBatteryPower: true)
    settings.launchAtLoginAvailable = true
    settings.launchAtLoginNeedsApproval = true
    panel.store.settingsSnapshot = settings
  }

  /// `page` in an unordered window, its accessibility tree once it has settled, then the window is
  /// closed again.
  private func withPage(
    _ page: some View, _ controller: PanelController, height: CGFloat = 1_000,
    _ body: (NSHostingController<AnyView>, AccessibilityElement) async throws -> Void
  ) async throws {
    let hosting = NSHostingController(
      rootView: AnyView(
        page.environment(controller)
          .panelTheme(theme: controller.theme, locale: PanelLocale.shared)))
    hosting.sizingOptions = []
    let window = ControlPanelWindow.make(contentViewController: hosting, delegate: nil)
    defer {
      window.contentViewController = nil
      window.close()
    }
    window.setContentSize(NSSize(width: 700, height: height))
    hosting.view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(250))
    hosting.view.layoutSubtreeIfNeeded()
    XCTAssertFalse(window.isVisible, "Rendering stays offscreen")
    try await body(hosting, AccessibilityElement(object: hosting.view))
  }

  /// The row of `item` in the tree, failing the test when it is not drawn.
  private func row(
    _ item: SettingsItem, in tree: AccessibilityElement, file: StaticString = #filePath,
    line: UInt = #line
  ) throws -> AccessibilityElement {
    try XCTUnwrap(tree.first(identifier: item.id), "\(item.id) is not drawn", file: file, line: line)
  }

  /// The lead of a note: the part under the row's title, which is the control's hint.
  private func lead(_ note: String) -> String { SettingsNote.parts(note).lead }

  func testAboutOffersCheckNowOrShowUpdateWithoutStartingEitherOnItsOwn() async throws {
    try pinPanelLanguageToEnglish()
    try await withPanel { panel in
      let updater = panel.controller.updater
      let requests = SettingsCallCounter()
      updater.checkNow = requests.bump
      updater.isAvailable = true
      updater.canCheck = true
      try await withPage(AboutSettingsSection(), panel.controller) { hosting, tree in
        @MainActor func button() -> AccessibilityElement? {
          tree.first(identifier: AboutSettingsSection.updateActions.id)?.first(role: "AXButton")
        }
        let now = try XCTUnwrap(button())
        XCTAssertEqual(now.text, L("Check Now"))
        XCTAssertEqual(requests.count, 0)
        _ = now.object.perform(NSSelectorFromString("accessibilityPerformPress"))
        try await panel.waitUntil { requests.count == 1 }

        updater.waitingVersion = "2.0.0"
        try await panel.waitUntil {
          hosting.view.layoutSubtreeIfNeeded()
          return button()?.text == L("Show Update…")
        }
        XCTAssertEqual(requests.count, 1, "finding an update doesn't open its window")
        let show = try XCTUnwrap(button())
        _ = show.object.perform(NSSelectorFromString("accessibilityPerformPress"))
        try await panel.waitUntil { requests.count == 2 }
      }
    }
  }

  func testNativeSourceRowsShowIndependentValuesAndKeepAMissingWallpaperVisible() async throws {
    try pinPanelLanguageToEnglish()
    try await withRecordingPanel { panel, _ in
      prepare(panel)
      panel.store.librarySnapshot.wallpapers = [
        OrganizationFixtures.wallpaper("chosen", title: "Ocean <img src=x>"),
      ]
      try await withNativeWallpaperService(panel) { service in
        let controller = panel.controller
        try await withPage(DesktopSettingsSection(), controller) { hosting, tree in
          @MainActor func control(_ item: SettingsItem) throws -> AccessibilityElement {
            let infoLabel = L("More about \(controller.settings.text(item.title))")
            return try XCTUnwrap(
              row(item, in: tree).all().first { $0.role == "AXButton" && $0.label != infoLabel })
          }
          for item in [DesktopSettingsSection.lockScreenSource, DesktopSettingsSection.screenSaverSource] {
            let button = try control(item)
            XCTAssertEqual(button.label, controller.settings.text(item.title))
            XCTAssertEqual(button.value, "Same as desktop")
          }

          try await controller.setNativeWallpaperSource("chosen", for: .lockScreen)
          try await panel.waitUntil { !service.isBusy }
          try await Task.sleep(for: .milliseconds(250))
          hosting.view.layoutSubtreeIfNeeded()
          XCTAssertEqual(try control(DesktopSettingsSection.lockScreenSource).value, "Ocean <img src=x>")
          XCTAssertEqual(try control(DesktopSettingsSection.screenSaverSource).value, "Same as desktop")

          panel.store.librarySnapshot.wallpapers = []
          try await Task.sleep(for: .milliseconds(250))
          hosting.view.layoutSubtreeIfNeeded()
          XCTAssertEqual(try control(DesktopSettingsSection.lockScreenSource).value, "Unavailable wallpaper: chosen")
          XCTAssertEqual(service.lockScreenWallpaperID, "chosen")
          XCTAssertNil(service.screenSaverWallpaperID)
        }
      }
    }
  }

  func testNativeSourceControlsLayOutWithLongAndMissingNamesInEveryLanguage() async throws {
    addTeardownBlock { @MainActor in PanelLocale.shared.bind(to: .testHost) }
    try await withRecordingPanel { panel, _ in
      prepare(panel)
      let title = String(repeating: "Ocean <img src=x> — 長い壁紙名 ", count: 8)
      panel.store.librarySnapshot.wallpapers = [OrganizationFixtures.wallpaper("chosen", title: title)]
      try await withNativeWallpaperService(panel) { service in
        try await panel.controller.setNativeWallpaperSource("chosen", for: .lockScreen)
        service.setWallpaper("missing-library-wallpaper", lockScreen: false)
        try await panel.waitUntil { !service.isBusy }
        for language in AppLanguage.supported {
          let locale = AppLanguageStore(
            defaults: try TemporaryDefaults.make(for: self).defaults, systemLanguages: [language.tag])
          PanelLocale.shared.bind(to: locale)
          for kind in [LockScreenState.Kind.lockScreen, .screenSaver] {
            let item = kind == .lockScreen
              ? DesktopSettingsSection.lockScreenSource : DesktopSettingsSection.screenSaverSource
            let content = SettingsRow(item) { NativeWallpaperSourceControl(kind: kind) }
            try await withPage(content, panel.controller) { hosting, _ in
              for width: CGFloat in [436, 800] {
                let size = hosting.sizeThatFits(in: NSSize(width: width, height: 10_000))
                XCTAssertLessThanOrEqual(size.width, width + 1, "\(language.tag) \(kind)")
                XCTAssertGreaterThan(size.height, 20)
              }
            }
          }
        }
      }
    }
  }

  func testNativeSourcePickerShowsDesktopAndLibraryChoicesWithoutMarkup() async throws {
    try pinPanelLanguageToEnglish()
    try await withRecordingPanel { panel, _ in
      prepare(panel)
      panel.store.librarySnapshot.wallpapers = [
        OrganizationFixtures.wallpaper("chosen", title: "Ocean <img src=x>"),
        OrganizationFixtures.wallpaper("unsupported", supported: false),
      ]
      try await withNativeWallpaperService(panel) { _ in
        try await withPage(NativeWallpaperSourcePicker(kind: .screenSaver, dismiss: {}), panel.controller) { hosting, _ in
          let elements = AccessibilityElement.everything(in: hosting.view)
          let buttons = elements.filter { $0.role == "AXButton" }.map(\.text)
          XCTAssertTrue(buttons.contains("Same as desktop"))
          XCTAssertTrue(buttons.contains("Ocean <img src=x>"))
          XCTAssertFalse(buttons.contains("unsupported"))
          XCTAssertTrue(elements.contains { $0.role == "AXTextField" }, "The library choices can be searched")
        }
      }
    }
  }

  // MARK: VoiceOver

  /// Every control carries its row's name and the note under it as its hint, as the web page's
  /// `aria-label` and `aria-describedby` did, including a switch or a field that shares its row with
  /// another control, where the row's own label names the group around them. A pop-up is named
  /// once, not "Language, Language".
  func testEveryControlIsNamedAfterItsRowAndHintedWithTheNoteUnderIt() async throws {
    try pinPanelLanguageToEnglish()
    try await withRecordingPanel { panel, _ in
      prepare(panel)
      let controller = panel.controller
      let settings = controller.settings

      try await withPage(GeneralSettingsSection(), controller) { _, tree in
        // Launch at login waits for approval: Open Login Items… sits beside the switch.
        let login = try row(GeneralSettingsSection.launchAtLogin, in: tree)
        let toggle = try XCTUnwrap(login.first(role: "AXCheckBox"), "the switch of Launch at login")
        XCTAssertEqual(toggle.label, settings.text(GeneralSettingsSection.launchAtLogin.title))
        XCTAssertEqual(toggle.help, lead(try XCTUnwrap(controller.generalSettings.launchAtLogin.note)))

        let language = try XCTUnwrap(
          row(GeneralSettingsSection.language, in: tree).first(role: "AXPopUpButton"))
        XCTAssertEqual(language.label, settings.text(GeneralSettingsSection.language.title))
        XCTAssertEqual(
          language.help, lead(settings.text(try XCTUnwrap(GeneralSettingsSection.language.note))))

        let menuBarIcon = try XCTUnwrap(
          row(GeneralSettingsSection.showMenuBarIcon, in: tree).first(role: "AXCheckBox"))
        XCTAssertEqual(menuBarIcon.label, settings.text(GeneralSettingsSection.showMenuBarIcon.title))
        XCTAssertEqual(
          menuBarIcon.help, lead(settings.text(try XCTUnwrap(GeneralSettingsSection.showMenuBarIcon.note))))
      }

      try await withPage(PlaybackSettingsSection(), controller) { _, tree in
        // The number field shares its row with its unit.
        let fps = try XCTUnwrap(
          row(PlaybackSettingsSection.batteryFps, in: tree).first(role: "AXTextField"),
          "the field of Frame rate when reduced")
        XCTAssertEqual(fps.label, settings.text(PlaybackSettingsSection.batteryFps.title))

        for item in [PlaybackSettingsSection.desktopCovered, PlaybackSettingsSection.displaySleep] {
          let menu = try XCTUnwrap(row(item, in: tree).first(role: "AXPopUpButton"), item.id)
          XCTAssertEqual(menu.label, settings.text(item.title), "\(item.id) is named once")
          XCTAssertEqual(menu.help, lead(settings.text(try XCTUnwrap(item.note))), item.id)
        }
      }

      try await withPage(PerformanceSettingsSection(), controller) { _, tree in
        let item = PerformanceSettingsSection.frameRateLimit
        let slider = try XCTUnwrap(row(item, in: tree).first(role: "AXSlider"))
        XCTAssertEqual(slider.label, settings.text(item.title))
        XCTAssertEqual(slider.help, lead(settings.text(try XCTUnwrap(item.note))))
      }
    }
  }

  // MARK: Quality preset

  /// Custom is the state when the saved values match no preset: it is drawn as the selection, yet it
  /// is never a control VoiceOver or the keyboard can press, while Low, Medium and High are.
  func testCustomIsShownAsTheQualityInForceButIsNeverAButton() async throws {
    try pinPanelLanguageToEnglish()
    try await withRecordingPanel { panel, _ in
      prepare(panel)
      let controller = panel.controller
      XCTAssertNil(controller.performanceSettings.activePreset, "45 fps at full scale is no preset")
      try await withPage(PerformanceSettingsSection(), controller) { _, tree in
        let preset = try row(PerformanceSettingsSection.preset, in: tree).all()
        let buttons = preset.filter { $0.role == "AXButton" }.map(\.text)
        for choice in QualityPreset.allCases {
          XCTAssertTrue(buttons.contains(choice.title), "\(choice.title) can be chosen: \(buttons)")
        }
        let custom = try XCTUnwrap(
          preset.first { $0.text == QualityPreset.customTitle }, "Custom is drawn")
        XCTAssertNotEqual(custom.role, "AXButton", "Custom is a state, not a choice")
      }
    }
  }

  // MARK: Frame rate limit

  /// The slider draws no tick marks, the dotted line a stepped SwiftUI slider draws under its track.
  /// An arrow key moves it one frame rate and is sent at once; a drag is sent once, where it is let
  /// go.
  func testTheFrameRateSliderDrawsNoTicksStepsOneRatePerKeyAndSendsADragWhereItStops() async throws {
    try await withRecordingPanel { panel, bridge in
      prepare(panel)
      let controller = panel.controller
      try await withPage(PerformanceSettingsSection(), controller) { hosting, _ in
        let slider = try XCTUnwrap(
          PanelNSSlider.all(in: hosting.view).first, "the frame-rate slider is drawn")
        XCTAssertEqual(slider.numberOfTickMarks, 0)
        XCTAssertEqual(slider.doubleValue, 45)

        slider.keyDown(with: Self.key(124))  // right
        try await panel.waitUntil { !bridge.frameRateCapCalls.isEmpty }
        XCTAssertEqual(bridge.frameRateCapCalls, [46], "One frame rate, sent at once")

        try await panel.waitUntil { controller.settings.drafts.isEmpty }
        slider.beginPointer()
        for value in [40.4, 33.2, 30.0] {
          slider.doubleValue = value
          slider.valueDidChange(nil)
          try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(bridge.frameRateCapCalls, [46], "Nothing is sent while the slider is dragged")
        slider.endPointer()
        try await panel.waitUntil { bridge.frameRateCapCalls.count == 2 }
        XCTAssertEqual(bridge.frameRateCapCalls, [46, 30], "The drag is sent where it stopped")
      }
    }
  }

  // MARK: Button sizes

  /// Every row action button in Settings › Storage (primary and secondary alike, including Setup
  /// Pack, Sync Folder and Backup) shares the small panel button height (20 pt) and never falls
  /// back to an unstyled system push button.
  func testStorageSettingsRowButtonsShareSmallPanelHeightWithoutSystemPushButtons() async throws {
    try pinPanelLanguageToEnglish()
    try await withRecordingPanel { panel, _ in
      prepare(panel)
      let expectedHeight = PrimaryButtonStyle.Size.small.height
      try await withPage(StorageSettingsSection(), panel.controller, height: 1_800) { hosting, tree in
        func pushButtons(in view: NSView) -> [NSButton] {
          let own = (view as? NSButton).flatMap { $0 is NSPopUpButton ? nil : [$0] } ?? []
          return own + view.subviews.flatMap(pushButtons(in:))
        }
        XCTAssertTrue(
          pushButtons(in: hosting.view).isEmpty,
          "Storage row buttons must use panel styles rather than unstyled system NSButtons")

        let buttons = tree.all().filter { $0.role == "AXButton" }
        let requiredTitles = [
          "Show in Finder", "Move…", "Clear…", "Clear history",
          "Scan library…", "Export…", "Import…", "Choose folder…",
          "Push now", "Pull & Review…", "Choose backup…", "What is sent",
        ]
        for title in requiredTitles {
          let matches = buttons.filter { $0.text == title }
          XCTAssertFalse(matches.isEmpty, "Missing Storage button '\(title)'")
          for button in matches {
            XCTAssertEqual(
              button.frame.height, expectedHeight, accuracy: 1.0,
              "Storage button '\(title)' must be \(expectedHeight) pt tall, got \(button.frame.height)")
          }
        }
      }
    }
  }

  /// Wallpaper chooser triggers and Storage sheet footer buttons share the small panel button
  /// height (20 pt) so Cancel matches its neighbouring primary button and row triggers match
  /// surrounding Settings controls.
  func testSettingsChooserTriggersAndStorageSheetsUseSmallPanelButtons() async throws {
    try pinPanelLanguageToEnglish()
    try await withRecordingPanel { panel, _ in
      prepare(panel)
      let controller = panel.controller
      let expectedHeight = PrimaryButtonStyle.Size.small.height
      let triggerSize = NSHostingController(
        rootView: WallpaperChooserTrigger(
          title: "Ocean", popoverTitle: "Choose", wallpapers: [], selected: nil, onSelect: { _ in }
        )
        .environment(controller)
        .panelTheme(theme: controller.theme, locale: PanelLocale.shared)
      ).sizeThatFits(in: NSSize(width: 400, height: 200))
      XCTAssertEqual(
        triggerSize.height, expectedHeight, accuracy: 1.0,
        "WallpaperChooserTrigger should match small Settings row button height")

      let nativeSize = NSHostingController(
        rootView: NativeWallpaperSourceControl(kind: .lockScreen)
          .environment(controller)
          .panelTheme(theme: controller.theme, locale: PanelLocale.shared)
      ).sizeThatFits(in: NSSize(width: 400, height: 200))
      XCTAssertEqual(
        nativeSize.height, expectedHeight, accuracy: 1.0,
        "NativeWallpaperSourceControl should match small Settings row button height")

      let packPreview = SetupPackPreview(
        fileName: "setup.wmpack", document: SetupPackDocument(), byteCount: 128, digest: "abc",
        installedWorkshopItems: [], missingWorkshopItems: [], sourceDisplays: [],
        suggestedDisplayMapping: [:], notes: [])
      try await withPage(
        SetupPackImportSheet(preview: packPreview, onApplied: { _ in }, onCancel: {}), controller
      ) { _, tree in
        let buttons = tree.all().filter { $0.role == "AXButton" }
        let cancel = try XCTUnwrap(buttons.first { $0.text == "Cancel" })
        let apply = try XCTUnwrap(buttons.first { $0.text == "Apply Setup Pack" })
        XCTAssertEqual(cancel.frame.height, expectedHeight, accuracy: 1.0)
        XCTAssertEqual(apply.frame.height, expectedHeight, accuracy: 1.0)
      }

      let syncPreview = SyncFolderPullPreview(
        folderURL: FileManager.default.temporaryDirectory, snapshot: SyncFolderSnapshot(),
        byteCount: 256, digest: "def", categoryDiffs: [], installedWorkshopItems: [],
        missingWorkshopItems: [], sourceDisplays: [], suggestedDisplayMapping: [:], notes: [])
      try await withPage(
        SyncFolderPullSheet(preview: syncPreview, onApplied: { _ in }, onCancel: {}), controller
      ) { _, tree in
        let buttons = tree.all().filter { $0.role == "AXButton" }
        let cancel = try XCTUnwrap(buttons.first { $0.text == "Cancel" })
        let apply = try XCTUnwrap(buttons.first { $0.text == "Apply Sync" })
        XCTAssertEqual(cancel.frame.height, expectedHeight, accuracy: 1.0)
        XCTAssertEqual(apply.frame.height, expectedHeight, accuracy: 1.0)
      }
    }
  }

  private static func key(_ code: UInt16) -> NSEvent {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
      context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
  }
}

extension PanelNSSlider {
  /// The panel sliders inside `view`, in drawing order.
  @MainActor
  static func all(in view: NSView) -> [PanelNSSlider] {
    ((view as? PanelNSSlider).map { [$0] } ?? []) + view.subviews.flatMap { all(in: $0) }
  }
}
