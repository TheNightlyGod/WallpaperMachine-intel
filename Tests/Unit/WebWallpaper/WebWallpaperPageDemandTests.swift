import XCTest
@testable import WallpaperMachine

/// What a web page asks its host for: every combination of the six facts the demand is read from.
final class WebWallpaperPageDemandTests: XCTestCase {
  /// What is true of the page.
  private struct Facts: OptionSet, Hashable {
    let rawValue: Int
    static let live = Facts(rawValue: 1)
    static let userPaused = Facts(rawValue: 2)
    static let audioListener = Facts(rawValue: 4)
    static let mediaListener = Facts(rawValue: 8)
    static let audioResponse = Facts(rawValue: 16)
    static let mediaIntegration = Facts(rawValue: 32)
  }

  /// What the page asks for: captured audio, media state (`listening` and `consuming`) and silence.
  private struct Asks: OptionSet {
    let rawValue: Int
    static let audio = Asks(rawValue: 1)
    static let listening = Asks(rawValue: 2)
    static let consuming = Asks(rawValue: 4)
    static let silence = Asks(rawValue: 8)
  }

  private static let rows: [(facts: Facts, asks: Asks)] = [
    // A page that has not loaded, or that the host suspended, asks for nothing.
    ([], []),
    ([.mediaIntegration], []),
    ([.audioResponse], []),
    ([.audioResponse, .mediaIntegration], []),
    ([.mediaListener], []),
    ([.mediaListener, .mediaIntegration], []),
    ([.mediaListener, .audioResponse], []),
    ([.mediaListener, .audioResponse, .mediaIntegration], []),
    ([.audioListener], []),
    ([.audioListener, .mediaIntegration], []),
    ([.audioListener, .audioResponse], []),
    ([.audioListener, .audioResponse, .mediaIntegration], []),
    ([.audioListener, .mediaListener], []),
    ([.audioListener, .mediaListener, .mediaIntegration], []),
    ([.audioListener, .mediaListener, .audioResponse], []),
    ([.audioListener, .mediaListener, .audioResponse, .mediaIntegration], []),
    ([.userPaused], []),
    ([.userPaused, .mediaIntegration], []),
    ([.userPaused, .audioResponse], []),
    ([.userPaused, .audioResponse, .mediaIntegration], []),
    ([.userPaused, .mediaListener], []),
    ([.userPaused, .mediaListener, .mediaIntegration], []),
    ([.userPaused, .mediaListener, .audioResponse], []),
    ([.userPaused, .mediaListener, .audioResponse, .mediaIntegration], []),
    ([.userPaused, .audioListener], []),
    ([.userPaused, .audioListener, .mediaIntegration], []),
    ([.userPaused, .audioListener, .audioResponse], []),
    ([.userPaused, .audioListener, .audioResponse, .mediaIntegration], []),
    ([.userPaused, .audioListener, .mediaListener], []),
    ([.userPaused, .audioListener, .mediaListener, .mediaIntegration], []),
    ([.userPaused, .audioListener, .mediaListener, .audioResponse], []),
    ([.userPaused, .audioListener, .mediaListener, .audioResponse, .mediaIntegration], []),
    // A live page asks for captured audio only with Audio response on, and is fed silence instead
    // with it off, neither while the user paused it; its media listener is answered whatever the
    // user's pause, and consumes media state only with media integration on.
    ([.live], []),
    ([.live, .mediaIntegration], []),
    ([.live, .audioResponse], []),
    ([.live, .audioResponse, .mediaIntegration], []),
    ([.live, .mediaListener], [.listening]),
    ([.live, .mediaListener, .mediaIntegration], [.listening, .consuming]),
    ([.live, .mediaListener, .audioResponse], [.listening]),
    ([.live, .mediaListener, .audioResponse, .mediaIntegration], [.listening, .consuming]),
    ([.live, .audioListener], [.silence]),
    ([.live, .audioListener, .mediaIntegration], [.silence]),
    ([.live, .audioListener, .audioResponse], [.audio]),
    ([.live, .audioListener, .audioResponse, .mediaIntegration], [.audio]),
    ([.live, .audioListener, .mediaListener], [.listening, .silence]),
    ([.live, .audioListener, .mediaListener, .mediaIntegration], [.listening, .consuming, .silence]),
    ([.live, .audioListener, .mediaListener, .audioResponse], [.audio, .listening]),
    ([.live, .audioListener, .mediaListener, .audioResponse, .mediaIntegration], [.audio, .listening, .consuming]),
    ([.live, .userPaused], []),
    ([.live, .userPaused, .mediaIntegration], []),
    ([.live, .userPaused, .audioResponse], []),
    ([.live, .userPaused, .audioResponse, .mediaIntegration], []),
    ([.live, .userPaused, .mediaListener], [.listening]),
    ([.live, .userPaused, .mediaListener, .mediaIntegration], [.listening, .consuming]),
    ([.live, .userPaused, .mediaListener, .audioResponse], [.listening]),
    ([.live, .userPaused, .mediaListener, .audioResponse, .mediaIntegration], [.listening, .consuming]),
    ([.live, .userPaused, .audioListener], []),
    ([.live, .userPaused, .audioListener, .mediaIntegration], []),
    ([.live, .userPaused, .audioListener, .audioResponse], []),
    ([.live, .userPaused, .audioListener, .audioResponse, .mediaIntegration], []),
    ([.live, .userPaused, .audioListener, .mediaListener], [.listening]),
    ([.live, .userPaused, .audioListener, .mediaListener, .mediaIntegration], [.listening, .consuming]),
    ([.live, .userPaused, .audioListener, .mediaListener, .audioResponse], [.listening]),
    ([.live, .userPaused, .audioListener, .mediaListener, .audioResponse, .mediaIntegration], [.listening, .consuming]),
  ]

  private static func demand(_ facts: Facts) -> WebWallpaperPageDemand {
    .classify(
      WebWallpaperPageDemand.Facts(
        live: facts.contains(.live), userPaused: facts.contains(.userPaused),
        audioListener: facts.contains(.audioListener), mediaListener: facts.contains(.mediaListener),
        audioResponse: facts.contains(.audioResponse), mediaIntegration: facts.contains(.mediaIntegration)))
  }

  private static func name(_ facts: Facts) -> String {
    [
      facts.contains(.live) ? "live" : "not live",
      facts.contains(.userPaused) ? "paused by the user" : "not paused by the user",
      facts.contains(.audioListener) ? "an audio listener" : "no audio listener",
      facts.contains(.mediaListener) ? "a media listener" : "no media listener",
      facts.contains(.audioResponse) ? "Audio response on" : "Audio response off",
      facts.contains(.mediaIntegration) ? "media integration on" : "media integration off",
    ].joined(separator: ", ")
  }

  func testEveryCombinationOfFactsAsksForItsAudioMediaAndSilence() {
    XCTAssertEqual(Set(Self.rows.map { $0.facts }).count, 64, "every combination, once")
    for row in Self.rows {
      let demand = Self.demand(row.facts)
      var asks: Asks = []
      if demand.audio { asks.insert(.audio) }
      if demand.media.listening { asks.insert(.listening) }
      if demand.media.consuming { asks.insert(.consuming) }
      if demand.feedsSilence { asks.insert(.silence) }
      XCTAssertEqual(asks, row.asks, Self.name(row.facts))
    }
  }
}
