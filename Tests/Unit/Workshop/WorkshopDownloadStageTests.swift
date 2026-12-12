import XCTest
@testable import WallpaperMachine

/// The prerequisite a download request waits for: every combination of what is known of the
/// request and of what the store answers, and which answers the decision asked for, in order.
final class WorkshopDownloadStageTests: XCTestCase {
    /// What is true of the request, and what the store answers when it is asked.
    private struct State: OptionSet, Hashable {
        let rawValue: Int
        static let signedInWithQR = State(rawValue: 1)
        static let refused = State(rawValue: 2)
        static let hasAccount = State(rawValue: 4)
        static let includesResources = State(rawValue: 8)
        /// SteamCMD is missing or its setup is busy.
        static let needsSetup = State(rawValue: 16)
        /// The request needs the shared assets.
        static let needsResources = State(rawValue: 32)
    }

    private typealias Row = (state: State, stage: WorkshopDownloadStage, asks: [State])

    private static let rows: [Row] = [
        // Without a QR sign-in SteamCMD comes first: while it is missing or busy, nothing else is
        // looked at.
        ([.needsSetup], .setup, [.needsSetup]),
        ([.needsSetup, .needsResources], .setup, [.needsSetup]),
        ([.needsSetup, .includesResources], .setup, [.needsSetup]),
        ([.needsSetup, .includesResources, .needsResources], .setup, [.needsSetup]),
        ([.needsSetup, .hasAccount], .setup, [.needsSetup]),
        ([.needsSetup, .hasAccount, .needsResources], .setup, [.needsSetup]),
        ([.needsSetup, .hasAccount, .includesResources], .setup, [.needsSetup]),
        ([.needsSetup, .hasAccount, .includesResources, .needsResources], .setup, [.needsSetup]),
        ([.needsSetup, .refused], .setup, [.needsSetup]),
        ([.needsSetup, .refused, .needsResources], .setup, [.needsSetup]),
        ([.needsSetup, .refused, .includesResources], .setup, [.needsSetup]),
        ([.needsSetup, .refused, .includesResources, .needsResources], .setup, [.needsSetup]),
        ([.needsSetup, .refused, .hasAccount], .setup, [.needsSetup]),
        ([.needsSetup, .refused, .hasAccount, .needsResources], .setup, [.needsSetup]),
        ([.needsSetup, .refused, .hasAccount, .includesResources], .setup, [.needsSetup]),
        ([.needsSetup, .refused, .hasAccount, .includesResources, .needsResources], .setup, [.needsSetup]),
        // Once SteamCMD is set up, a refused request or one without an account waits at the
        // account stage; the shared assets are asked about only without consent.
        ([], .account, [.needsSetup]),
        ([.needsResources], .account, [.needsSetup]),
        ([.includesResources], .account, [.needsSetup]),
        ([.includesResources, .needsResources], .account, [.needsSetup]),
        ([.hasAccount], .ready, [.needsSetup, .needsResources]),
        ([.hasAccount, .needsResources], .resources, [.needsSetup, .needsResources]),
        ([.hasAccount, .includesResources], .ready, [.needsSetup]),
        ([.hasAccount, .includesResources, .needsResources], .ready, [.needsSetup]),
        ([.refused], .account, [.needsSetup]),
        ([.refused, .needsResources], .account, [.needsSetup]),
        ([.refused, .includesResources], .account, [.needsSetup]),
        ([.refused, .includesResources, .needsResources], .account, [.needsSetup]),
        ([.refused, .hasAccount], .account, [.needsSetup]),
        ([.refused, .hasAccount, .needsResources], .account, [.needsSetup]),
        ([.refused, .hasAccount, .includesResources], .account, [.needsSetup]),
        ([.refused, .hasAccount, .includesResources, .needsResources], .account, [.needsSetup]),
        // With a QR sign-in neither SteamCMD nor the account name is looked at, and a refused
        // request still waits at the account stage.
        ([.signedInWithQR], .ready, [.needsResources]),
        ([.signedInWithQR, .needsResources], .resources, [.needsResources]),
        ([.signedInWithQR, .includesResources], .ready, []),
        ([.signedInWithQR, .includesResources, .needsResources], .ready, []),
        ([.signedInWithQR, .hasAccount], .ready, [.needsResources]),
        ([.signedInWithQR, .hasAccount, .needsResources], .resources, [.needsResources]),
        ([.signedInWithQR, .hasAccount, .includesResources], .ready, []),
        ([.signedInWithQR, .hasAccount, .includesResources, .needsResources], .ready, []),
        ([.signedInWithQR, .refused], .account, []),
        ([.signedInWithQR, .refused, .needsResources], .account, []),
        ([.signedInWithQR, .refused, .includesResources], .account, []),
        ([.signedInWithQR, .refused, .includesResources, .needsResources], .account, []),
        ([.signedInWithQR, .refused, .hasAccount], .account, []),
        ([.signedInWithQR, .refused, .hasAccount, .needsResources], .account, []),
        ([.signedInWithQR, .refused, .hasAccount, .includesResources], .account, []),
        ([.signedInWithQR, .refused, .hasAccount, .includesResources, .needsResources], .account, []),
        ([.signedInWithQR, .needsSetup], .ready, [.needsResources]),
        ([.signedInWithQR, .needsSetup, .needsResources], .resources, [.needsResources]),
        ([.signedInWithQR, .needsSetup, .includesResources], .ready, []),
        ([.signedInWithQR, .needsSetup, .includesResources, .needsResources], .ready, []),
        ([.signedInWithQR, .needsSetup, .hasAccount], .ready, [.needsResources]),
        ([.signedInWithQR, .needsSetup, .hasAccount, .needsResources], .resources, [.needsResources]),
        ([.signedInWithQR, .needsSetup, .hasAccount, .includesResources], .ready, []),
        ([.signedInWithQR, .needsSetup, .hasAccount, .includesResources, .needsResources], .ready, []),
        ([.signedInWithQR, .needsSetup, .refused], .account, []),
        ([.signedInWithQR, .needsSetup, .refused, .needsResources], .account, []),
        ([.signedInWithQR, .needsSetup, .refused, .includesResources], .account, []),
        ([.signedInWithQR, .needsSetup, .refused, .includesResources, .needsResources], .account, []),
        ([.signedInWithQR, .needsSetup, .refused, .hasAccount], .account, []),
        ([.signedInWithQR, .needsSetup, .refused, .hasAccount, .needsResources], .account, []),
        ([.signedInWithQR, .needsSetup, .refused, .hasAccount, .includesResources], .account, []),
        ([.signedInWithQR, .needsSetup, .refused, .hasAccount, .includesResources, .needsResources], .account, []),
    ]

    private static func facts(_ state: State) -> WorkshopDownloadStage.Facts {
        WorkshopDownloadStage.Facts(
            signedInWithQR: state.contains(.signedInWithQR), refused: state.contains(.refused),
            hasAccount: state.contains(.hasAccount), includesResources: state.contains(.includesResources))
    }

    private static func name(_ state: State) -> String {
        [
            state.contains(.signedInWithQR) ? "a QR sign-in" : "no QR sign-in",
            state.contains(.needsSetup) ? "SteamCMD missing or busy" : "SteamCMD set up",
            state.contains(.refused) ? "refused" : "not refused",
            state.contains(.hasAccount) ? "an account" : "no account",
            state.contains(.includesResources) ? "consent" : "no consent",
            state.contains(.needsResources) ? "needs the shared assets" : "does not need them",
        ].joined(separator: ", ")
    }

    func testEveryCombinationGivesItsStageAndAsksOnlyWhatDecidesIt() {
        XCTAssertEqual(Set(Self.rows.map { $0.state }).count, 64, "every combination, once")
        for row in Self.rows {
            var asked: [State] = []
            let stage = WorkshopDownloadStage.classify(
                Self.facts(row.state),
                needsSetup: {
                    asked.append(.needsSetup)
                    return row.state.contains(.needsSetup)
                },
                needsResources: {
                    asked.append(.needsResources)
                    return row.state.contains(.needsResources)
                })
            XCTAssertEqual(stage, row.stage, Self.name(row.state))
            XCTAssertEqual(asked, row.asks, "\(Self.name(row.state)): asked")
        }
    }
}
