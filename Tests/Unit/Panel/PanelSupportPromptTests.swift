import XCTest

@testable import WallpaperMachine

/// The first-wallpaper support offer: when the panel reports it, what spends it and what its buttons
/// open. Replaces the model half of `WebPanelSupportPromptTests`; whether the dialog may appear over
/// the welcome guide, a popover or a download dialog is the presenter's.
@MainActor
final class PanelSupportPromptTests: PanelTestCase {
  private func withPromptPanel(
    _ body: (PanelFixture, SupportPromptStore, UserDefaults) async throws -> Void
  ) async throws {
    let defaults = try TemporaryDefaults.make(for: self).defaults
    let prompt = SupportPromptStore(defaults: defaults)
    try await withPanel(supportPrompt: prompt) { panel in
      panel.controller.openSupportURL = { _ in
        XCTFail("Unexpected external link")
        return false
      }
      try await body(panel, prompt, defaults)
    }
  }

  /// Only a downloaded wallpaper that is then applied qualifies, and once the offer is shown it never
  /// returns, not even after a relaunch.
  func testAMatchingDownloadAndActivationOffersOnceAndTheOfferIsSpentForGood() async throws {
    try await withPromptPanel { panel, prompt, defaults in
      panel.show()
      let controller = panel.controller
      let dayAgo = Date() - SupportPromptStore.supportDelay - 3_600

      prompt.recordSuccessfulActivation(wallpaperID: "local-import", now: dayAgo)
      XCTAssertFalse(controller.supportPromptPending, "A local import does not qualify")

      prompt.recordDownload(wallpaperID: "downloaded")
      prompt.recordSuccessfulActivation(wallpaperID: "another-wallpaper", now: dayAgo)
      XCTAssertFalse(controller.supportPromptPending, "Another wallpaper than the downloaded one does not qualify")

      prompt.recordSuccessfulActivation(wallpaperID: "downloaded", now: dayAgo)
      XCTAssertTrue(controller.supportPromptPending)

      controller.supportPromptShown()
      XCTAssertFalse(prompt.isPending, "The shown offer is acknowledged durably")
      XCTAssertFalse(controller.supportPromptPending)
      let relaunched = SupportPromptStore(defaults: defaults)
      relaunched.recordDownload(wallpaperID: "second-download")
      relaunched.recordSuccessfulActivation(wallpaperID: "second-download")
      XCTAssertFalse(relaunched.isPending, "After a shown offer it never returns automatically")

      // A reopened panel does not bring it back either.
      let reopened = panel.buildController()
      XCTAssertFalse(reopened.supportPromptPending)
      reopened.stop()
    }
  }

  /// The apply that earns the offer does not bring it up: it waits a day, and then for the window
  /// to be shown again, so a window left open across the mark is not interrupted.
  func testTheOfferWaitsADayAndThenForTheWindowToBeShownAgain() async throws {
    try await withPromptPanel { panel, prompt, _ in
      let controller = panel.controller
      panel.show()
      prompt.recordDownload(wallpaperID: "downloaded")
      prompt.recordSuccessfulActivation(wallpaperID: "downloaded")
      XCTAssertTrue(prompt.isPending, "Earned")
      XCTAssertNil(controller.duePrompt, "but not offered on the apply that earned it")
      XCTAssertFalse(controller.supportPromptPending)
    }
    try await withPromptPanel { panel, prompt, _ in
      let controller = panel.controller
      // Earned a day and an hour ago; the window was shown two hours ago and is still open.
      prompt.qualifyForSupportOffer()
      panel.show(at: Date() - 7_200)
      XCTAssertNil(controller.duePrompt, "The day passed while the window stayed open")
      XCTAssertFalse(controller.supportPromptPending)
      panel.hide()
      panel.show()
      XCTAssertEqual(controller.pendingPrompt, .support, "Shown again, it offers")
    }
  }

  /// A hidden, minimised or covered panel must not report the offer, and showing it spends it, so a
  /// panel nobody can see never consumes it.
  func testAHiddenPanelDoesNotConsumeThePendingOffer() async throws {
    try await withPromptPanel { panel, prompt, defaults in
      let controller = panel.controller
      prompt.qualifyForSupportOffer()

      XCTAssertFalse(controller.supportPromptPending, "The window is not presented")
      controller.supportPromptShown()
      XCTAssertTrue(prompt.isPending, "A panel nobody can see cannot spend the offer")
      XCTAssertTrue(SupportPromptStore(defaults: defaults).isPending)

      panel.show()
      XCTAssertTrue(controller.supportPromptPending)
      panel.hide()
      XCTAssertFalse(controller.supportPromptPending, "Hiding the panel withdraws it again")
      panel.show()
      controller.supportPromptShown()
      XCTAssertFalse(prompt.isPending)
    }
  }

  func testTheOfferWaitsWhileAWallpaperSwitchRunsOrIsQueued() async throws {
    try await withPromptPanel { panel, prompt, _ in
      prompt.qualifyForSupportOffer()
      panel.show()
      XCTAssertFalse(panel.controller.supportPromptDeferredBySwitch)
      var release: CheckedContinuation<Void, Never>?
      let held = Task {
        try await panel.store.commands.run { await withCheckedContinuation { release = $0 } }
      }
      try await panel.waitUntil { release != nil }
      XCTAssertTrue(panel.controller.supportPromptDeferredBySwitch)
      release?.resume()
      _ = try await held.value
      XCTAssertFalse(panel.controller.supportPromptDeferredBySwitch)
    }
  }

  /// Star opens the repository and Sponsor on Open Collective MMFoundation's Collective, the same
  /// page in every language; either spends the offer.
  func testChoicesOpenTheRepositoryAndTheCollectiveThroughTheInjectedOpener() async throws {
    for (choice, language, destination) in [
      (SupportPromptChoice.star, "en", "https://github.com/WallpaperMachine/WallpaperMachine"),
      (.sponsor, "en", "https://opencollective.com/mmfoundation"),
      (.sponsor, "zh-Hans", "https://opencollective.com/mmfoundation"),
      (.sponsor, "zh-Hant", "https://opencollective.com/mmfoundation"),
      (.sponsor, "ja", "https://opencollective.com/mmfoundation"),
    ] {
      try await withPromptPanel { panel, prompt, _ in
        var opened = [URL]()
        panel.controller.openSupportURL = { opened.append($0); return true }
        try panel.controller.appLanguage.set(language)
        panel.show()
        prompt.qualifyForSupportOffer()
        try await panel.controller.supportPromptChoice(choice)
        XCTAssertEqual(opened.map(\.absoluteString), [destination], "\(choice) in \(language)")
        XCTAssertFalse(prompt.isPending)
      }
    }
  }

  func testNotNowSpendsTheOfferAndOpensNothing() async throws {
    try await withPromptPanel { panel, prompt, _ in
      panel.show()
      prompt.qualifyForSupportOffer()
      try await panel.controller.supportPromptChoice(.dismiss)
      XCTAssertFalse(prompt.isPending)
    }
  }

  /// A link the Mac refuses to open leaves the offer available for another try or Escape.
  func testAFailedLinkKeepsTheOfferAvailableForRetryOrEscape() async throws {
    try pinPanelLanguageToEnglish()
    for retry in [true, false] {
      try await withPromptPanel { panel, prompt, defaults in
        var allowsOpening = false
        var opened = [URL]()
        panel.controller.openSupportURL = { opened.append($0); return allowsOpening }
        panel.show()
        prompt.qualifyForSupportOffer()

        do {
          try await panel.controller.supportPromptChoice(.star)
          XCTFail("The link could not be opened")
        } catch let error as WallpaperActionError {
          XCTAssertEqual(error.localizedDescription, "The link could not be opened. Please try again.")
        }
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(prompt.isPending, "A failed link leaves the offer")
        XCTAssertTrue(panel.controller.supportPromptPending)

        if retry {
          allowsOpening = true
          try await panel.controller.supportPromptChoice(.star)
        } else {
          try await panel.controller.supportPromptChoice(.dismiss)
        }
        XCTAssertEqual(opened.count, retry ? 2 : 1)
        XCTAssertFalse(SupportPromptStore(defaults: defaults).isPending)
      }
    }
  }

  // MARK: The Discord invitation

  /// **Join Discord** opens MMFoundation's invite, the website's redirect and never the invite
  /// itself, in every interface language, Chinese included, and ends the invitation for good.
  func testJoinDiscordOpensTheInviteInEveryLanguageAndEndsTheInvitation() async throws {
    for language in ["en", "zh-Hans", "zh-Hant"] {
      try await withPromptPanel { panel, prompt, defaults in
        var opened = [URL]()
        panel.controller.openSupportURL = { opened.append($0); return true }
        try panel.controller.appLanguage.set(language)
        prompt.qualifyForDiscordInvitation()
        panel.show()
        XCTAssertEqual(panel.controller.pendingPrompt, .discord, language)

        try await panel.controller.supportPromptChoice(.joinDiscord, for: .discord)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://mmfoundation.dev/discord"], language)
        XCTAssertNil(
          SupportPromptStore(defaults: defaults).pendingPrompt(
            welcomeSeen: true, telemetryOn: true, now: Date() + 2 * 86_400), "\(language): invited once")
      }
    }
  }

  func testNotNowSpendsTheDiscordInvitationAndOpensNothing() async throws {
    try await withPromptPanel { panel, prompt, defaults in
      prompt.qualifyForDiscordInvitation()
      panel.show()
      XCTAssertEqual(panel.controller.pendingPrompt, .discord)
      try await panel.controller.supportPromptChoice(.dismiss, for: .discord)
      XCTAssertNil(
        SupportPromptStore(defaults: defaults).pendingPrompt(
          welcomeSeen: true, telemetryOn: true, now: Date() + 2 * 86_400))
    }
  }

  /// **Join Discord** in Settings › About opens the same invite and answers the invitation before it
  /// comes up; a link the Mac refuses to open answers nothing.
  func testJoiningFromAboutAnswersTheInvitation() async throws {
    try pinPanelLanguageToEnglish()
    try await withPromptPanel { panel, prompt, _ in
      var allowsOpening = false
      var opened = [URL]()
      panel.controller.openSupportURL = { opened.append($0); return allowsOpening }
      do {
        try await panel.controller.joinDiscord()
        XCTFail("The link could not be opened")
      } catch let error as WallpaperActionError {
        XCTAssertEqual(error.localizedDescription, "The link could not be opened. Please try again.")
      }
      prompt.qualifyForDiscordInvitation()
      panel.show()
      XCTAssertEqual(panel.controller.pendingPrompt, .discord, "A failed link joined nothing")

      allowsOpening = true
      try await panel.controller.joinDiscord()
      XCTAssertEqual(opened.map(\.absoluteString), Array(repeating: "https://mmfoundation.dev/discord", count: 2))
      XCTAssertNil(panel.controller.pendingPrompt, "Someone who joined is not invited")
    }
  }

  // MARK: The sponsor prompt

  /// **Sponsor on Open Collective** opens MMFoundation's Collective in every language and ends the
  /// sponsor prompt for good.
  func testSponsorPromptOpensOpenCollectiveInEveryLanguageAndEndsForGood() async throws {
    for language in ["en", "zh-Hans", "zh-Hant", "ja"] {
      try await withPromptPanel { panel, prompt, defaults in
        var opened = [URL]()
        panel.controller.openSupportURL = { opened.append($0); return true }
        try panel.controller.appLanguage.set(language)
        prompt.qualifyForSponsorPrompt()
        panel.show()
        XCTAssertEqual(panel.controller.pendingPrompt, .sponsor, language)

        try await panel.controller.supportPromptChoice(.sponsor, for: .sponsor)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://opencollective.com/mmfoundation"], language)
        XCTAssertNil(
          SupportPromptStore(defaults: defaults).pendingPrompt(
            welcomeSeen: true, telemetryOn: true, now: Date() + 60 * 86_400), "\(language): sponsored once")
      }
    }
  }

  /// Choosing **Sponsor on Open Collective** in the day-one support offer also answers the later
  /// sponsor prompt so it never comes up afterwards.
  func testSponsoringFromTheSupportOfferAnswersTheLaterSponsorPrompt() async throws {
    try await withPromptPanel { panel, prompt, defaults in
      var opened = [URL]()
      panel.controller.openSupportURL = { opened.append($0); return true }
      prompt.qualifyForSponsorPrompt()
      prompt.qualifyForSupportOffer()
      panel.show()
      XCTAssertEqual(panel.controller.pendingPrompt, .support)

      try await panel.controller.supportPromptChoice(.sponsor, for: .support)
      XCTAssertEqual(opened.map(\.absoluteString), ["https://opencollective.com/mmfoundation"])
      XCTAssertNil(
        SupportPromptStore(defaults: defaults).pendingPrompt(
          welcomeSeen: true, telemetryOn: true, now: Date() + 60 * 86_400))
    }
  }

  /// **Remind me later** snoozes the sponsor prompt for 30 days and opens nothing; **Don’t ask
  /// again** ends it for good and is rejected for other prompts.
  func testRemindMeLaterSnoozesAndDontAskAgainEndsTheSponsorPrompt() async throws {
    try await withPromptPanel { panel, prompt, defaults in
      prompt.qualifyForSponsorPrompt()
      panel.show()
      XCTAssertEqual(panel.controller.pendingPrompt, .sponsor)

      try await panel.controller.supportPromptChoice(.dismiss, for: .sponsor)
      let reloaded = SupportPromptStore(defaults: defaults)
      XCTAssertNil(
        reloaded.pendingPrompt(welcomeSeen: true, telemetryOn: true, now: Date() + 15 * 86_400),
        "still snoozed halfway through")
      XCTAssertEqual(
        reloaded.pendingPrompt(welcomeSeen: true, telemetryOn: true, now: Date() + 31 * 86_400), .sponsor,
        "comes back after 30 days")
    }
    try await withPromptPanel { panel, prompt, defaults in
      prompt.qualifyForSponsorPrompt()
      panel.show()
      try await panel.controller.supportPromptChoice(.dontAskAgain, for: .sponsor)
      XCTAssertNil(
        SupportPromptStore(defaults: defaults).pendingPrompt(
          welcomeSeen: true, telemetryOn: true, now: Date() + 90 * 86_400),
        "never returns after Don’t ask again")
      do {
        try await panel.controller.supportPromptChoice(.dontAskAgain, for: .star)
        XCTFail("Other prompts have no Don’t ask again choice")
      } catch is InvalidControlValue {}
    }
  }

  /// **Sponsor on Open Collective** in Settings › About opens the Collective and answers the
  /// sponsor prompt before it comes up; a link the Mac refuses to open answers nothing.
  func testSponsoringFromAboutAnswersTheSponsorPrompt() async throws {
    try pinPanelLanguageToEnglish()
    try await withPromptPanel { panel, prompt, _ in
      var allowsOpening = false
      var opened = [URL]()
      panel.controller.openSupportURL = { opened.append($0); return allowsOpening }
      do {
        try await panel.controller.sponsorOnOpenCollective()
        XCTFail("The link could not be opened")
      } catch let error as WallpaperActionError {
        XCTAssertEqual(error.localizedDescription, "The link could not be opened. Please try again.")
      }
      prompt.qualifyForSponsorPrompt()
      panel.show()
      XCTAssertEqual(panel.controller.pendingPrompt, .sponsor, "A failed link answered nothing")

      allowsOpening = true
      try await panel.controller.sponsorOnOpenCollective()
      XCTAssertEqual(
        opened.map(\.absoluteString), Array(repeating: "https://opencollective.com/mmfoundation", count: 2))
      XCTAssertNil(panel.controller.pendingPrompt, "Someone who already sponsored is not prompted")
    }
  }
}

extension SupportPromptStore {
  /// A downloaded wallpaper applied a day and an hour before `now`: the support offer is due on a
  /// window shown since then. The hour keeps a window shown a moment before the call from landing
  /// before the mark on a slow machine.
  func qualifyForSupportOffer(now: Date = Date()) {
    recordDownload(wallpaperID: "downloaded")
    recordSuccessfulActivation(wallpaperID: "downloaded", now: now - Self.supportDelay - 3_600)
  }

  /// Seven days of use over the last four weeks, with the star already chosen and the performance
  /// data question answered: the Discord invitation is due today.
  func qualifyForDiscordInvitation(now: Date = Date()) {
    recordTelemetryAsked()
    recordStarChosen()
    for daysAgo in [28, 24, 20, 16, 12, 8, 4] { recordPanelUse(now: now - Double(daysAgo) * 86_400) }
  }

  /// Ten days of use over the last 35 days, with the earlier prompts answered: the sponsor prompt
  /// is due today.
  func qualifyForSponsorPrompt(now: Date = Date()) {
    recordTelemetryAsked()
    recordStarChosen()
    recordDiscordChosen()
    for daysAgo in [35, 31, 28, 24, 21, 17, 14, 10, 7, 3] {
      recordPanelUse(now: now - Double(daysAgo) * 86_400)
    }
  }
}
