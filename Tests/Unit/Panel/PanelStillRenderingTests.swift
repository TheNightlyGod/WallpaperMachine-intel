import XCTest

@testable import WallpaperMachine

/// Settings › Library & Steam's sharper previews row over a baker whose renderer never answers:
/// what the row says in each state, and that its switch and its button reach the baker.
@MainActor
final class PanelStillRenderingTests: PanelTestCase {
  typealias Status = WallpaperStillBaker.Status

  func testThePanelOfATestHasNoRow() throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    XCTAssertNil(panel.controller.stillRenderingRow, "nothing renders stills there, so nothing is offered")
  }

  func testTheStatusSaysHowFarItIsAndWhatItWaitsFor() throws {
    try pinPanelLanguageToEnglish()
    func summary(_ status: Status) -> String? { status.summary }
    XCTAssertNil(summary(Status(consent: nil, total: 9)), "nothing to say before the user allows it")
    XCTAssertNil(summary(Status(consent: .declined, total: 9)))
    XCTAssertEqual(summary(Status(consent: .allowed, total: 0)), "No wallpapers to render.")
    XCTAssertEqual(summary(Status(consent: .allowed, total: 9, done: 9)), "Rendering finished for all 9 wallpapers.",
                   "which does not say every one gave a picture")
    XCTAssertEqual(summary(Status(consent: .allowed, total: 9, done: 7, postponed: 2)),
                   "Rendering finished for now: 2 of 9 wallpapers wait for the next launch.")
    XCTAssertEqual(summary(Status(consent: .allowed, total: 9, done: 4, isRendering: true)),
                   "Rendering: 4 of 9 wallpapers done.")
    XCTAssertEqual(summary(Status(consent: .allowed, isPaused: true, hold: .battery, total: 9, done: 4)),
                   "Paused: 4 of 9 wallpapers done.", "the user's pause is named before what holds it")
    XCTAssertEqual(summary(Status(consent: .allowed, hold: .battery, total: 9, done: 4)),
                   "Waiting for mains power: 4 of 9 wallpapers done.")
    XCTAssertEqual(summary(Status(consent: .allowed, hold: .lowPowerMode, total: 9, done: 4)),
                   "Waiting for Low Power Mode to end: 4 of 9 wallpapers done.")
    XCTAssertEqual(summary(Status(consent: .allowed, hold: .heat, total: 9, done: 4)),
                   "Waiting for the Mac to cool down: 4 of 9 wallpapers done.")
    XCTAssertEqual(summary(Status(consent: .allowed, hold: .wallpapersPaused, total: 9, done: 4)),
                   "Waiting for wallpapers to play again: 4 of 9 wallpapers done.")
  }

  func testTheSwitchAllowsAndDeclinesAndTheButtonPausesAndResumes() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let stills = WallpaperStillStore(folder: { [root = panel.root] in root.appendingPathComponent("Stills") })
    let baker = WallpaperStillBaker(stills: stills, defaults: panel.defaults, center: NotificationCenter(), gap: .zero)
    baker.candidates = { ["a", "b"] }
    // Held, so nothing is ever drawn: the row is what is under test.
    baker.hold = { .battery }
    addTeardownBlock { @MainActor in baker.stop() }
    panel.stillRendering = baker
    let controller = panel.controller

    var row = try XCTUnwrap(controller.stillRenderingRow)
    XCTAssertFalse(row.isOn)
    XCTAssertNil(row.status)
    XCTAssertFalse(row.offersPause, "nothing to pause while it is off")

    try await controller.setStillRendering(true)
    row = try XCTUnwrap(controller.stillRenderingRow)
    XCTAssertTrue(row.isOn)
    XCTAssertEqual(baker.status.consent, .allowed)
    XCTAssertTrue(row.offersPause)
    XCTAssertFalse(row.isPaused)
    XCTAssertNotNil(row.status)

    try await controller.setStillRenderingPaused(true)
    XCTAssertTrue(try XCTUnwrap(controller.stillRenderingRow).isPaused)
    XCTAssertTrue(baker.status.isPaused)
    try await controller.setStillRenderingPaused(false)
    XCTAssertFalse(baker.status.isPaused)

    try await controller.setStillRendering(false)
    row = try XCTUnwrap(controller.stillRenderingRow)
    XCTAssertFalse(row.isOn)
    XCTAssertEqual(baker.status.consent, .declined)
    XCTAssertFalse(row.offersPause)
  }
}
