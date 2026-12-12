import Foundation

/// User commands shared by the menu bar and Control Panel. A saved plan takes the same
/// activation slot as a wallpaper switch. Pause and Stop keep their own turn in the queue.
enum PlaylistPlaybackAction: Equatable, Sendable {
    case apply(plan: String)
    case pause, resume, stop

    @MainActor
    func perform(on display: String, bridge: BridgeStore, playlists: PlaylistStore,
                 collections: WallpaperCollectionStore, automations: WallpaperAutomationStore) async throws {
        switch self {
        case .apply(let id):
            try await queue(on: display, slot: BridgeStore.activationSlot(displayId: display),
                            bridge: bridge, automations: automations) {
                try WallpaperAutomationController.applyPlaylist(id, to: display, playlists: playlists, collections: collections)
            }
        case .pause:
            try await queue(on: display, bridge: bridge) {
                pauseIfActive(on: display, playlists: playlists)
            }
        case .resume:
            try validate(display: display, bridge: bridge)
            playlists.resumeHandler?(display)
        case .stop:
            try await queue(on: display, bridge: bridge, automations: automations) {
                playlists.update(display) { $0.mode = .off }
            }
        }
    }

    @MainActor
    private func validate(display: String, bridge: BridgeStore) throws {
        guard bridge.settingsSnapshot.displays.contains(where: { $0.displayId == display && $0.isIndependent }) else {
            throw InvalidControlValue()
        }
    }

    @MainActor
    private func queue(on display: String, slot: String? = nil, bridge: BridgeStore,
                       automations: WallpaperAutomationStore? = nil,
                       _ operation: () throws -> Void) async throws {
        try validate(display: display, bridge: bridge)
        try await bridge.commands.run(slot: slot) {
            try validate(display: display, bridge: bridge)
            try operation()
            automations?.manualChoice?(display)
        }
    }

    @MainActor
    private func pauseIfActive(on display: String, playlists: PlaylistStore) {
        if playlists.playlist(for: display).mode != .off {
            playlists.setHold(.userPaused, on: display)
        }
    }
}
