import Foundation

/// What an update publishes for: the inputs it resolved, the content revision it read and the
/// modes it was asked for. A retry of a transient failure belongs to the target that failed, so a
/// change of any of the four supersedes it.
struct LockScreenPublishTarget: Equatable {
  var inputs: [LockScreenPublishInput]
  var contentRevision: UInt64
  var lockScreenRequested: Bool
  var screenSaverRequested: Bool
}
