import XCTest

@testable import WallpaperMachine

/// The inspector's sentences: the energy line and its conditions, the audio and media status, the
/// Compatibility summary, the Black bars findings and the values of sliders. None of these had a
/// page-level test; each is pinned here with the rule it follows.
@MainActor
final class InspectorWordingTests: InspectorTestCase {
  private let english = Locale(identifier: "en_US")

  // MARK: Header

  func testTheMetaLineIsTheTypeAndTheSizeOnceMeasured() {
    XCTAssertEqual(InspectorWording.meta(for: row(kind: .video, size: 1_258_291), locale: english), "Video · 1.2 MB")
    XCTAssertEqual(InspectorWording.meta(for: row(kind: .scene), locale: english), "Scene", "unmeasured: no size")
    XCTAssertEqual(InspectorWording.meta(for: row(kind: .web, size: 0), locale: english), "Web")
    XCTAssertEqual(InspectorWording.meta(for: row(kind: .unknown, size: 512), locale: english), "Unknown · 512 B")
  }

  func testDateAddedUsesTheCalendarDateInTheRequestedLocale() {
    let added = Date(timeIntervalSince1970: 1_700_000_000)
    for locale in [english, Locale(identifier: "en_GB"), Locale(identifier: "ja_JP")] {
      let formatter = DateFormatter()
      formatter.locale = locale
      formatter.setLocalizedDateFormatFromTemplate("yMMMd")
      XCTAssertEqual(InspectorWording.dateAdded(added, locale: locale), formatter.string(from: added), locale.identifier)
    }
  }

  func testTheUsageLineCoversUnusedCountsAndEveryDurationRange() {
    XCTAssertEqual(InspectorWording.usageLine(WallpaperUsageStats()), "Not used yet")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 1, totalSeconds: 0)),
      "1 time · < 1 min")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 1, totalSeconds: 59)),
      "1 time · < 1 min")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 2, totalSeconds: 60)),
      "2 times · 1 min")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 3, totalSeconds: 45 * 60)),
      "3 times · 45 min")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 4, totalSeconds: 3_600)),
      "4 times · 1 hr")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 4, totalSeconds: 2 * 3_600)),
      "4 times · 2 hr")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 5, totalSeconds: 2 * 3_600 + 15 * 60)),
      "5 times · 2 hr 15 min")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 6, totalSeconds: 24 * 3_600)),
      "6 times · 1 day")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 7, totalSeconds: 28 * 3_600)),
      "7 times · 1 day 4 hr")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 8, totalSeconds: 48 * 3_600)),
      "8 times · 2 days")
    XCTAssertEqual(
      InspectorWording.usageLine(WallpaperUsageStats(useCount: 9, totalSeconds: 53 * 3_600)),
      "9 times · 2 days 5 hr")
  }

  private func rating(
    level: EnergyLevel = .medium, milliwatts: Double = 1_200, displays: Int = 1, cap: Int? = 60,
    scale: Double = 0.75, battery: Double? = nil
  ) -> LibraryEnergyRating {
    var snapshot: [String: Any] = [
      "level": level.rawValue, "milliwatts": milliwatts, "displays": displays, "renderScale": scale,
    ]
    if let cap { snapshot["frameRateCap"] = cap }
    if let battery { snapshot["batteryPercentPerHour"] = battery }
    return LibraryEnergyRating(snapshot: snapshot)!
  }

  func testTheEnergyLineNamesTheGradeThePowerAndTheConditionsItWasMeasuredUnder() {
    XCTAssertEqual(
      InspectorWording.energyLine(rating(), locale: english),
      "Medium energy use, about 1.2 W. Measured while it played alone on 1 display at 60 fps, 75% render scale, with this window closed."
    )
    XCTAssertEqual(
      InspectorWording.energyLine(
        rating(level: .low, milliwatts: 340, displays: 2, cap: nil, scale: 1), locale: english),
      "Low energy use, about 340 mW. Measured while it played alone on 2 displays at each display’s own frame rate, 100% render scale, with this window closed."
    )
  }

  func testTheBatterySentenceIsInsertedOnlyForAMacWithABattery() {
    XCTAssertEqual(
      InspectorWording.energyLine(rating(battery: 3.4), locale: english),
      "Medium energy use, about 1.2 W. About 3% of a full battery charge per hour. Measured while it played alone on 1 display at 60 fps, 75% render scale, with this window closed."
    )
    XCTAssertTrue(
      InspectorWording.energyLine(rating(battery: 0.4), locale: english)
        .contains("Less than 1% of a full battery charge per hour."))
    XCTAssertFalse(
      InspectorWording.energyLine(rating(), locale: english).contains("battery"),
      "a desktop Mac has no battery sentence")
  }

  // MARK: Audio and media

  private func options(
    kind: BridgeWallpaperKind = .webpage, audio: Bool = true, media: Bool = true,
    delivery: InspectorOptions.DeliveryReport = .unobserved
  ) -> InspectorOptions {
    InspectorOptions(
      wallpaperID: "wp", kind: kind, isSupported: true, isDirty: false, hasUnsentChanges: false,
      isLocked: false, volume: 1, isMuted: false, audioResponseEnabled: audio,
      mediaIntegrationEnabled: media, hiddenModified: false, delivery: delivery, displays: [],
      properties: [])
  }

  func testTheAudioStatusFollowsTheSettingThenTheKindThenWhatTheHostObserved() {
    XCTAssertEqual(InspectorWording.audioStatus(options(audio: false)), "Off. No audio is captured.")
    XCTAssertEqual(
      InspectorWording.audioStatus(options(kind: .projectScene)),
      "On. Parts of the wallpaper made to react to sound will respond.")
    XCTAssertEqual(
      InspectorWording.audioStatus(options(kind: .video)),
      "On. Parts of the wallpaper made to react to sound will respond.")
    func web(_ audio: InspectorOptions.DeliveryReport.Audio) -> String {
      InspectorWording.audioStatus(
        options(delivery: .init(audio: audio, media: .unknown, webOutput: nil)))
    }
    XCTAssertEqual(web(.delivering), "On. The wallpaper is receiving audio.")
    XCTAssertEqual(web(.subscribed), "On. Waiting for an audio frame.")
    XCTAssertEqual(web(.connecting), "On. Connecting to audio…")
    XCTAssertEqual(
      web(.failed), "Audio could not be connected. Turn Audio response off and on to retry.")
    XCTAssertEqual(web(.idle), "On, but this wallpaper doesn’t use audio.")
    XCTAssertEqual(
      web(.inactive), "On. Apply the wallpaper to see whether it uses audio.",
      "a host with nothing for this wallpaper says nothing was observed")
    XCTAssertEqual(
      web(.unknown), "On. Apply the wallpaper to see whether it uses audio.",
      "no host: nothing was observed either")
    XCTAssertEqual(
      InspectorWording.audioStatus(
        options(audio: false, delivery: .init(audio: .delivering, media: .unknown, webOutput: nil))),
      "Off. No audio is captured.", "the setting is never overwritten by what is delivered")
  }

  func testTheMediaStatusKeepsTheSettingTheAvailabilityAndTheReasonApart() {
    func status(
      media: Bool = true, _ report: InspectorOptions.DeliveryReport.Media
    ) -> String {
      InspectorWording.mediaStatus(
        options(media: media, delivery: .init(audio: .unknown, media: report, webOutput: nil)))
    }
    XCTAssertEqual(status(media: false, .available), "Off. The wallpaper gets no track information.")
    XCTAssertEqual(
      status(.available), "On. The wallpaper gets the track details macOS reports.")
    XCTAssertEqual(
      status(.unavailable(reason: "Spotify is not running.")),
      "On, but track information is unavailable: Spotify is not running.")
    XCTAssertEqual(
      status(.unavailable(reason: nil)),
      "On, but track information is unavailable: the system declined to report what is playing.")
    XCTAssertEqual(
      status(.unknown), "On. Apply the wallpaper to see whether track information is available.")
  }

  func testTheWebOutputSentencesNameWhatVolumeAndMuteReachAndWhatIsNotYetKnown() {
    typealias Output = InspectorOptions.DeliveryReport.WebOutput
    XCTAssertTrue(InspectorWording.webVolumeStatus(.mediaElements).hasPrefix("Volume sets the level"))
    XCTAssertTrue(InspectorWording.webVolumeStatus(.mediaElements).contains("only Mute does"))
    XCTAssertEqual(
      InspectorWording.webVolumeStatus(.unavailable),
      "Media volume cannot be changed for this page on this version of macOS.")
    XCTAssertEqual(
      InspectorWording.webVolumeStatus(.unknown),
      "How far Volume reaches is confirmed once the wallpaper is running.")
    XCTAssertEqual(
      InspectorWording.webMuteStatus(.available),
      "Mute silences the whole page, including sound made with Web Audio.")
    XCTAssertEqual(
      InspectorWording.webMuteStatus(.unavailable),
      "Whole-page mute is not available on this version of macOS, so this page cannot be muted reliably."
    )
    XCTAssertEqual(
      InspectorWording.webMuteStatus(.unknown),
      "Whether the whole page can be muted is confirmed once the wallpaper is running.")
  }

  // MARK: Sliders

  func testASliderShowsTheValueWithTheDecimalsItsStepAndPrecisionNeed() {
    func text(_ value: Double, step: Double?, precision: Int) -> String {
      InspectorWording.sliderValue(value, step: step, precision: precision, locale: english)
    }
    XCTAssertEqual(text(120, step: 10, precision: 0), "120")
    XCTAssertEqual(text(0.65, step: 0.05, precision: 2), "0.65")
    XCTAssertEqual(text(0.5, step: 0.05, precision: 0), "0.50", "the step needs two decimals")
    XCTAssertEqual(text(0.5, step: nil, precision: 1), "0.5")
    XCTAssertEqual(text(1_200, step: 1, precision: 0), "1200", "no grouping separators in a number field")
    XCTAssertEqual(text(.nan, step: nil, precision: 2), "")
    XCTAssertEqual(InspectorWording.percent(0.4, locale: english), "40%")
    XCTAssertEqual(InspectorWording.percent(1, locale: english), "100%")
    XCTAssertEqual(InspectorWording.zoom(1.5, locale: english), "1.50×")
    XCTAssertEqual(InspectorWording.zoom(3, locale: english), "3.00×")
    XCTAssertEqual(InspectorWording.factor(1.3400001, locale: english), "1.34")
    XCTAssertEqual(InspectorWording.factor(2, locale: english), "2")
    XCTAssertEqual(InspectorWording.factor(1.5, locale: english), "1.5")
  }

  // MARK: Compatibility

  private func compatibility(
    _ statuses: [WallpaperCompatibilityCheck.Status], checking: Bool = false, backend: String? = nil,
    reason: String? = nil, kind: WallpaperCompatibilityContext.Kind = .scene
  ) -> CompatibilityState {
    CompatibilityState(
      wallpaperID: "a", displayID: "primary", kind: kind, isChecking: checking,
      checks: statuses.enumerated().map {
        WallpaperCompatibilityCheck(id: "c\($0.offset)", status: $0.element, title: "t", detail: "d")
      }, backend: backend, fallbackReason: reason, canCheck: true)
  }

  func testTheSummaryCountsWhatIsWrongInOrderAndSaysWhenNothingIs() {
    XCTAssertNil(InspectorWording.compatibilitySummary(compatibility([])), "before the first check")
    XCTAssertEqual(
      InspectorWording.compatibilitySummary(compatibility([], checking: true)), "Checking…")
    XCTAssertEqual(
      InspectorWording.compatibilitySummary(compatibility([.ok, .ok])), "No problems found")
    XCTAssertEqual(
      InspectorWording.compatibilitySummary(compatibility([.unavailable, .warning, .unknown])),
      "1 unavailable · 1 warning · 1 unknown")
    XCTAssertEqual(
      InspectorWording.compatibilitySummary(
        compatibility([.warning, .warning, .unknown, .unknown, .unknown, .ok])),
      "2 warnings · 3 unknown")
    XCTAssertEqual(
      InspectorWording.compatibilitySummary(
        compatibility([.unavailable, .unavailable], checking: true)), "Checking…",
      "a check in progress replaces the counts")
  }

  /// The card says in words what draws the wallpaper; the renderer's own id stays word for word on
  /// the detail line a problem report can quote.
  func testTheBackendLineSaysWhatDrawsItInWordsAndKeepsTheRenderersIdInTheDetail() throws {
    let metal = try XCTUnwrap(InspectorWording.backendLine(compatibility([], backend: "native_metal")))
    let video = try XCTUnwrap(InspectorWording.backendLine(compatibility([], backend: "native")))
    let other = try XCTUnwrap(InspectorWording.backendLine(compatibility([], backend: "legacy")))
    for (line, id) in [(metal, "native_metal"), (video, "native"), (other, "legacy")] {
      XCTAssertFalse(line.text.isEmpty)
      XCTAssertNotEqual(line.text, id, "\(id) is said in words, not as the bridge's id")
      XCTAssertTrue(try XCTUnwrap(line.detail).contains(id), "the detail keeps \(id) as it is")
    }
    XCTAssertFalse(metal.text.contains("native_metal"))
    XCTAssertFalse(other.text.contains("legacy"))
    XCTAssertEqual(Set([metal.text, video.text, other.text]).count, 3, "each reads differently")
    XCTAssertEqual(
      InspectorWording.backendLine(compatibility([], backend: "native", reason: "")), video,
      "an empty reason is no reason")
  }

  /// The only reason the bridge reports is a video whose file cannot be found, still named `native`,
  /// which nothing plays: the card leads with that problem in the text it draws in full, never says
  /// the video plays, and keeps only the renderer's id on the detail line.
  func testAReportedProblemLeadsTheBackendLineAndIsNeverSaidToPlay() throws {
    let reason = "the project's video file could not be found"
    let plays = try ["native_metal", "native", "legacy"].map {
      try XCTUnwrap(InspectorWording.backendLine(compatibility([], backend: $0, kind: .video))).text
    }
    for id in ["native", "native_metal", "legacy"] {
      let line = try XCTUnwrap(
        InspectorWording.backendLine(compatibility([], backend: id, reason: reason, kind: .video)))
      XCTAssertTrue(line.text.contains(reason), "\(id): the problem is in the line the card leads with")
      for sentence in plays {
        XCTAssertFalse(line.text.hasPrefix(sentence.dropLast()), "\(id): not said to play")
      }
      XCTAssertEqual(line.detail, InspectorWording.backendLine(compatibility([], backend: id))?.detail)
      XCTAssertFalse(try XCTUnwrap(line.detail).contains(reason), "\(id): said once, in the text")
    }
  }

  func testNothingIsNamedBeforeTheRuntimeReportsWhatDrawsIt() {
    XCTAssertNil(
      InspectorWording.backendLine(compatibility([])),
      "the absence of a report is never read as a backend")
    XCTAssertNil(InspectorWording.backendLine(compatibility([], backend: "")))
    XCTAssertNil(
      InspectorWording.backendLine(compatibility([], backend: "unknown")),
      "the engine's unknown names nothing")
  }

  /// A scene's renderer and a video's player report what draws them once they play, so their card
  /// says the line comes then. A web page's web view never reports, and a wallpaper of unknown type
  /// never plays: their card promises nothing.
  func testOnlyAScenesOrAVideosCardWaitsForTheRuntimeToSayWhatDrawsIt() {
    XCTAssertTrue(compatibility([], kind: .scene).reportsWhatDrawsIt)
    XCTAssertTrue(compatibility([], kind: .video).reportsWhatDrawsIt)
    XCTAssertFalse(compatibility([], kind: .web).reportsWhatDrawsIt)
    XCTAssertFalse(compatibility([], kind: .unknown).reportsWhatDrawsIt)
  }

  /// A scene held by Native Metal only has no backend drawing it, so the card says so, with the stage in
  /// words and the renderer's reason, instead of naming "unknown" as if it were a renderer.
  func testTheBackendLineOfAHeldSceneSaysItIsNotDrawnAndWhy() {
    var state = compatibility([], backend: "unknown")
    state.failure = SceneFailureReport(stage: .compile, reason: "the shader did not link")
    XCTAssertEqual(
      InspectorWording.backendLine(state)?.text,
      "Not drawn — its shaders didn't compile for Metal (reason: the shader did not link). Showing its last picture.")
    XCTAssertNil(InspectorWording.backendLine(state)?.detail, "nothing draws it, so no renderer is named")
    state.failure = SceneFailureReport(stage: .unsupported, reason: nil)
    XCTAssertEqual(
      InspectorWording.backendLine(state)?.text,
      "Not drawn — it uses something Native Metal can't draw. Showing its last picture.")
  }

  /// Port of `ControlPanelLibraryTests.testCompatibilityCardOffersReinstallOnlyWhenTheInstalledFilesAreWhatIsUnavailable`:
  /// only the installed files are what a fresh copy repairs, for a wallpaper whose type is known.
  func testReinstallIsOfferedOnlyForUnavailableInstalledFiles() {
    func state(_ checks: [(String, WallpaperCompatibilityCheck.Status)], kind: WallpaperCompatibilityContext.Kind = .scene)
      -> CompatibilityState
    {
      CompatibilityState(
        wallpaperID: "a", displayID: "primary", kind: kind, isChecking: false,
        checks: checks.map { WallpaperCompatibilityCheck(id: $0.0, status: $0.1, title: "t", detail: "d") },
        backend: nil, fallbackReason: nil, canCheck: true)
    }
    XCTAssertTrue(state([("project", .unavailable)]).installedFilesAreUnavailable)
    XCTAssertTrue(state([("entry", .unavailable)]).installedFilesAreUnavailable)
    for other in ["lockScreen", "target", "nativeVideo", "sharedResources", "sceneCapability"] {
      XCTAssertFalse(
        state([(other, .unavailable)]).installedFilesAreUnavailable,
        "\(other) is unavailable for a reason a reinstall leaves as it is")
    }
    XCTAssertFalse(state([("project", .warning)]).installedFilesAreUnavailable)
    XCTAssertFalse(state([("project", .unavailable)], kind: .unknown).installedFilesAreUnavailable)
  }

  // MARK: Black bars

  private func letterbox(
    _ outcome: LetterboxState.Outcome, mode: BridgeScalingMode? = .fill, factor: Double? = 1
  ) -> LetterboxState {
    LetterboxState(
      wallpaperID: "a", displayID: "primary", isEligible: true, scalingMode: mode,
      scalingFactor: factor, outcome: outcome)
  }

  func testAFindingNamesTheSidesAndTheWidestBarInPercent() {
    typealias Bars = LetterboxDetector.Bars
    XCTAssertEqual(
      InspectorWording.letterboxFinding(
        LetterboxState.layout(of: Bars(top: 0.1, bottom: 0.12, left: 0.05, right: 0.04))),
      "Black bars found on all four sides, up to 12% of the picture.")
    XCTAssertEqual(
      InspectorWording.letterboxFinding(
        LetterboxState.layout(of: Bars(top: 0, bottom: 0, left: 0.125, right: 0.125))),
      "Black bars found at the left and right, about 13% of the picture on each side.")
    XCTAssertEqual(
      InspectorWording.letterboxFinding(
        LetterboxState.layout(of: Bars(top: 0.1, bottom: 0.1, left: 0, right: 0))),
      "Black bars found at the top and bottom, about 10% of the picture on each side.")
    XCTAssertEqual(
      InspectorWording.letterboxFinding(
        LetterboxState.layout(of: Bars(top: 0.001, bottom: 0.001, left: 0, right: 0))),
      "Black bars found at the top and bottom, about 1% of the picture on each side.",
      "never less than 1%")
  }

  func testWhatFillWouldDoDependsOnTheModeAndTheSuggestion() {
    let bars = LetterboxDetector.Bars(top: 0, bottom: 0, left: 0.125, right: 0.125)
    func detail(_ suggestion: LetterboxState.Suggestion?, mode: BridgeScalingMode?) -> String? {
      InspectorWording.letterboxResult(
        letterbox(
          .bars(bars, suggestion: suggestion, stage: .init(isAvailable: true, isApplied: false, isPending: false)),
          mode: mode)
      )?.detail
    }
    XCTAssertEqual(
      detail(.factor(1.34), mode: .fill), "With Fill on this display, a scale factor of ×1.34 hides them.")
    XCTAssertEqual(detail(.alreadyHidden, mode: .fill), "Fill on this display already crops them out.")
    XCTAssertEqual(
      detail(.implausible, mode: .fill), "The bars look too large to be reliable, so nothing is suggested.")
    XCTAssertEqual(
      detail(nil, mode: .match),
      "This display uses Fit scaling. Black bars can be hidden with Fill and a scale factor.")
    XCTAssertEqual(
      detail(nil, mode: BridgeScalingMode.none),
      "This display uses Original size scaling. Black bars can be hidden with Fill and a scale factor.")
    XCTAssertNil(detail(nil, mode: nil), "a display that cannot be found has nothing to say")
    XCTAssertNil(detail(nil, mode: .fill))
    XCTAssertNil(detail(nil, mode: .fillBlurred))
    XCTAssertEqual(InspectorWording.scalingModeName(.fillBlurred), L("Fill with blurred backdrop"))
  }

  /// Port of `ControlPanelLetterboxTests.testCardShowsTheMeasuredBars...` (the card's words and
  /// glyphs for every finished outcome).
  func testEveryFinishedOutcomeHasItsWordsAndItsGlyph() {
    func result(_ outcome: LetterboxState.Outcome) -> InspectorWording.LetterboxResult? {
      InspectorWording.letterboxResult(letterbox(outcome))
    }
    XCTAssertNil(result(.idle))
    XCTAssertNil(result(.checking))
    XCTAssertEqual(result(.none)?.glyph, .ok)
    XCTAssertEqual(result(.none)?.headline, "No black bars found.")
    XCTAssertEqual(
      result(.uneven(.init(top: 0.1, bottom: 0, left: 0, right: 0)))?.headline,
      "The bars are uneven, so a scale factor could not hide them without cutting into the picture.")
    XCTAssertEqual(result(.uneven(.zero))?.glyph, .info)
    let unclear: [(LetterboxState.Unclear, String)] = [
      (.dark, "The sampled frames are too dark to tell."),
      (.disagree, "The sampled frames do not agree on where the bars are."),
      (.fewFrames, "Too few different frames could be sampled to tell."),
      (.implausible, "The bars look too large to be reliable, so nothing is suggested."),
    ]
    for (reason, words) in unclear {
      XCTAssertEqual(result(.unclear(reason))?.headline, words)
      XCTAssertEqual(result(.unclear(reason))?.glyph, .unclear)
    }
    let failures: [(LetterboxState.Failure, String)] = [
      (.timedOut, "Reading the video took too long."),
      (.changed, "The video changed while it was being checked. Look again."),
      (.unreadable, "This video cannot be read here, so it cannot be checked."),
      (.noVideo, "This video cannot be read here, so it cannot be checked."),
    ]
    for (failure, words) in failures {
      XCTAssertEqual(result(.failed(failure))?.headline, words)
      XCTAssertEqual(result(.failed(failure))?.glyph, .failed)
    }
  }

  func testTheStagingButtonAndItsNoteFollowTheStageOfTheFactor() {
    let bars = LetterboxDetector.Bars(top: 0, bottom: 0, left: 0.125, right: 0.125)
    func state(_ stage: LetterboxState.Stage, factor: Double? = 1.34) -> LetterboxState {
      letterbox(.bars(bars, suggestion: .factor(1.34), stage: stage), factor: factor)
    }
    let available = LetterboxState.Stage(isAvailable: true, isApplied: false, isPending: false)
    XCTAssertEqual(InspectorWording.stageableFactor(state(available)), 1.34)
    XCTAssertEqual(InspectorWording.letterboxStageNote(state(available)), .explains)

    let pending = LetterboxState.Stage(isAvailable: false, isApplied: true, isPending: true)
    XCTAssertNil(InspectorWording.stageableFactor(state(pending)), "already set: no button")
    XCTAssertEqual(
      InspectorWording.letterboxStageNote(state(pending)), .pending(factor: 1.34),
      "the factor this card set and that still waits for Apply changes")

    let saved = LetterboxState.Stage(isAvailable: false, isApplied: true, isPending: false)
    XCTAssertNil(InspectorWording.stageableFactor(state(saved)))
    XCTAssertEqual(
      InspectorWording.letterboxStageNote(state(saved)), .none,
      "a factor that was already saved stays quiet however many other edits the draft holds")

    XCTAssertNil(InspectorWording.stageableFactor(letterbox(.none)))
    XCTAssertEqual(InspectorWording.letterboxStageNote(letterbox(.none)), .none)
    XCTAssertEqual(
      InspectorWording.letterboxStageNote(
        letterbox(.bars(bars, suggestion: .alreadyHidden, stage: available))), .none)
  }

  // MARK: Displays

  /// A collapsed display card's line names its scaling mode, its scale factor only when that is not
  /// 1, its frame rate or the ceiling that holds it below it (never both), no frame rate for a clip
  /// the native player plays at its own rate, Not applied while a setting waits, and Disabled for a
  /// display that does not play the wallpaper.
  func testACollapsedDisplaySaysItsScalingAndItsFrameRateAndLeavesWhatWaitsToTheMark() {
    func display(
      mode: BridgeScalingMode = .fill, factor: Double = 1, enabled: Bool = true, staged: Bool = false,
      ceiling: FrameRateCeiling? = nil, nativePlayer: Bool = false
    ) -> InspectorOptions.DisplayRow {
      var inputs = InspectorOptions.Inputs()
      inputs.frameRateCeiling = ceiling
      inputs.nativePlayerDisplays = nativePlayer ? [1] : []
      let options = InspectorOptions.make(
        BridgeSnapshotFixtures.options(
          wallpaperId: "clip", kind: .video,
          displayConfigurations: [
            InspectorRenderFixture.config(
              "primary", "Studio Display (1 - Primary)", mode: mode, factor: factor, pan: (0.5, 0.5),
              enabled: enabled, staged: staged)
          ]), inputs: inputs)
      return options.displays[0]
    }
    let fps = L("\(30) fps")
    let plain = InspectorWording.displaySummary(display(), locale: english)
    XCTAssertTrue(plain.contains(InspectorWording.scalingModeName(.fill)), plain)
    XCTAssertTrue(plain.contains(fps), plain)
    XCTAssertFalse(plain.contains("×"), "a factor of 1 is not named: \(plain)")
    XCTAssertFalse(plain.contains(L("Not applied")), plain)

    let zoomed = InspectorWording.displaySummary(display(mode: .match, factor: 1.2), locale: english)
    XCTAssertTrue(zoomed.contains(InspectorWording.scalingModeName(.match)), zoomed)
    XCTAssertTrue(zoomed.contains(InspectorWording.factor(1.2, locale: english)), zoomed)

    let ceiling = FrameRateCeiling(savedCap: 24, effectiveCap: 24, causes: [])!
    let held = InspectorWording.displaySummary(display(ceiling: ceiling), locale: english)
    XCTAssertTrue(held.contains(ceiling.note), "the setting that holds it is named: \(held)")
    XCTAssertFalse(held.contains(fps), "never the frame rate the ceiling overrides: \(held)")

    let native = InspectorWording.displaySummary(display(nativePlayer: true), locale: english)
    XCTAssertTrue(native.contains(InspectorWording.scalingModeName(.fill)), native)
    XCTAssertFalse(native.contains(fps), "the clip plays at its own rate: \(native)")

    // A value that waits is the card's Not applied mark, drawn apart from the line, which can be
    // cut short: the line stays the same.
    let staged = display(factor: 1.5, staged: true)
    XCTAssertTrue(staged.hasStagedChanges)
    XCTAssertEqual(
      InspectorWording.displaySummary(staged, locale: english),
      InspectorWording.displaySummary(display(factor: 1.5), locale: english))

    XCTAssertEqual(InspectorWording.displaySummary(display(enabled: false), locale: english), L("Disabled"))
    let switchedOff = display(enabled: false, staged: true)
    XCTAssertTrue(switchedOff.hasStagedChanges)
    XCTAssertEqual(InspectorWording.displaySummary(switchedOff, locale: english), L("Disabled"))
  }
}
