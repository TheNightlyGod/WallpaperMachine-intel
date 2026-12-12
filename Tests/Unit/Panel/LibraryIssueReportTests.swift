import XCTest

@testable import WallpaperMachine

/// Wallpaper Engine's own options in a wallpaper's problem report.
final class LibraryIssueReportTests: XCTestCase {
  /// The rows of a wallpaper whose Workshop preset turns the colour options on with saturation 12,
  /// hue shift 0 and an image filter, as its defaults.
  private func presetRows(staged: Set<BridgeEngineOptionId> = []) -> [BridgeEngineOptionRow] {
    let preset: [BridgeEngineOptionId: BridgePropertyValue] = [
      .colorEnabled: .bool(value: true), .saturation: .number(value: 12), .hueShift: .number(value: 0),
      .imageFilter: .string(value: "lutx32_amber"),
    ]
    var rows = BridgeSnapshotFixtures.engineOptions(values: preset, staged: staged).rows
    for index in rows.indices where preset[rows[index].id] != nil {
      rows[index].defaultValue = rows[index].value
      rows[index].modified = false
    }
    return rows
  }

  /// `rows` with the colour switch off, which disables the colour sliders.
  private func colorsOff(_ rows: [BridgeEngineOptionRow]) -> [BridgeEngineOptionRow] {
    let sliders: Set<BridgeEngineOptionId> = [.brightness, .contrast, .saturation, .hueShift]
    return rows.map { row in
      var row = row
      if row.id == .colorEnabled { row.value = .bool(value: false) }
      if sliders.contains(row.id) { row.enabled = false }
      return row
    }
  }

  /// A Workshop preset's colours are the wallpaper's defaults, so they are what the report must
  /// carry even though nothing was changed.
  func testAPresetsOptionsAreListedAtTheirDefaultsAndAnEditIsMarkedUntilApplied() throws {
    var rows = presetRows(staged: [.contrast])
    let contrast = try XCTUnwrap(rows.firstIndex { $0.id == .contrast })
    rows[contrast].value = .number(value: 65)

    XCTAssertEqual(
      LibraryIssueReport.engineOptionLines(rows),
      [
        "- `wec_e`: true (default: true)", "- `wec_con`: 65 (default: 50) (not applied)",
        "- `wec_sa`: 12 (default: 12)", "- `wec_hue`: 0 (default: 0)",
        "- `wcc_v`: lutx32_amber (default: lutx32_amber)",
      ], "brightness, filter strength, flip and rate change nothing and are left out")
    XCTAssertEqual(LibraryIssueReport.engineOptionLines(BridgeSnapshotFixtures.engineOptions().rows), [])
  }

  /// Sliders their switch disables act on nothing, except while turning the switch off still
  /// waits for Apply changes: the wallpaper on screen keeps using them until then.
  func testOptionsTheirSwitchDisablesAreLeftOutOnceTheSwitchIsApplied() {
    XCTAssertEqual(
      LibraryIssueReport.engineOptionLines(colorsOff(presetRows())),
      ["- `wec_e`: false (default: true)", "- `wcc_v`: lutx32_amber (default: lutx32_amber)"])
    XCTAssertEqual(
      LibraryIssueReport.engineOptionLines(colorsOff(presetRows(staged: [.colorEnabled]))),
      [
        "- `wec_e`: false (default: true) (not applied)", "- `wec_sa`: 12 (default: 12)",
        "- `wec_hue`: 0 (default: 0)", "- `wcc_v`: lutx32_amber (default: lutx32_amber)",
      ])
  }

  func testTheReportCarriesTheOptionsUnderTheirOwnHeading() throws {
    let entry = BridgeWallpaperEntry(
      id: "rain", title: "Rain", kind: .projectScene, supported: true, active: false, selected: false, previewPath: nil)
    let row = LibraryRow.make(entry, isActive: true, covers: [:], metrics: nil, update: nil, energy: nil)
    let url = LibraryIssueReport.url(for: row, engineOptions: colorsOff(presetRows()), version: "1.0")
    let items = try XCTUnwrap(URLComponents(url: XCTUnwrap(url), resolvingAgainstBaseURL: false)?.queryItems)
    let details = try XCTUnwrap(items.first { $0.name == "app-details" }?.value)
    XCTAssertTrue(details.contains("**Wallpaper Engine options:**\n- `wec_e`: false (default: true)"), details)
  }
}
