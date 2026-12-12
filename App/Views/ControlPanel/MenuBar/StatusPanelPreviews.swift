import Foundation
import Observation

/// One opening's visible previews. The artwork, switcher and history can show the same file:
/// they share its bytes until the last copy leaves, but draw their own size of frame.
@MainActor
@Observable
final class StatusPanelPreviews {
  struct Source: Hashable {
    let file: URL
    let stamp: UInt64
    fileprivate var key: String { "\(stamp)|\(file.path)" }
  }

  private let load: @MainActor (PanelImageSource) async throws -> Data
  private let animations = LibraryPreviewAnimations()
  private let rejected = NSCache<NSString, NSNumber>()
  private var target = LivePreviewTarget()
  @ObservationIgnored private var readers: [Source: Int] = [:]
  @ObservationIgnored private var tasks: [Source: Task<Void, Never>] = [:]
  @ObservationIgnored private var scheduler = LivePreviewScheduler()

  init(load: @escaping @MainActor (PanelImageSource) async throws -> Data) {
    self.load = load
    rejected.countLimit = 128
  }

  subscript(source: Source) -> Data? { animations[source.key] }

  func isTargeted(_ placement: UUID) -> Bool { target.id == placement.uuidString }

  func hoverChanged(_ placement: UUID, isHovering: Bool, isButtonDown: Bool = false) {
    if isHovering { target.pointerEntered(placement.uuidString, isButtonDown: isButtonDown) }
    else { target.pointerLeft(placement.uuidString) }
  }

  func focusChanged(_ placement: UUID, isFocused: Bool, byKeyboard: Bool) {
    target.focusChanged(placement.uuidString, isFocused: isFocused, byKeyboard: byKeyboard)
  }

  func attach(_ source: Source) {
    readers[source, default: 0] += 1
    if readers[source] == 1 { schedule() }
  }

  func detach(_ source: Source) {
    guard let count = readers[source] else { return }
    if count > 1 {
      readers[source] = count - 1
      return
    }
    readers[source] = nil
    tasks.removeValue(forKey: source)?.cancel()
    animations[source.key] = nil
    schedule()
  }

  func stop() {
    target.reset()
    for task in tasks.values { task.cancel() }
    tasks.removeAll()
    readers.removeAll()
    scheduler.releaseAll()
    animations.removeAll()
    rejected.removeAllObjects()
  }

  func settled() async {
    while let task = tasks.values.first { await task.value }
  }

  private func schedule() {
    let tiles = readers.keys.map { source in
      LivePreviewScheduler.Tile(
        id: source.key, isOnScreen: true, hasAnimation: rejected.object(forKey: source.key as NSString) == nil, hasStill: true)
    }
    scheduler.retire(keeping: Set(tiles.map(\.id)))
    scheduler.update(tiles: tiles, stillsSettled: true, isHidden: false)
    for source in readers.keys where scheduler.states[source.key] == .loading && tasks[source] == nil {
      start(source)
    }
  }

  private func start(_ source: Source) {
    tasks[source] = Task { [weak self, load] in
      guard !Task.isCancelled else { return }
      let data: Data?
      do {
        data = try await load(.libraryPreview(file: source.file))
      } catch {
        if !Task.isCancelled, error as? PanelImagePipeline.Failure == .notAnimated {
          self?.rejected.setObject(true, forKey: source.key as NSString)
        }
        data = nil
      }
      guard !Task.isCancelled, let self else { return }
      self.tasks[source] = nil
      self.animations[source.key] = data
      self.scheduler.finish(source.key, loaded: data != nil)
      self.schedule()
    }
  }
}
