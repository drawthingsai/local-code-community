import Combine
import Foundation

/// What the agents are doing, locally or remotely: reading while they take in a prompt, a
/// compaction or tool output, thinking while they generate. Drives the Dock tile and sleep prevention.
enum AgentActivity: Int, Comparable {
  case idle
  case reading
  case thinking

  static func < (lhs: AgentActivity, rhs: AgentActivity) -> Bool {
    lhs.rawValue < rhs.rawValue
  }

  /// The busiest activity across all agents: thinking over reading over idle. Each change sends the
  /// whole value, from the thread that made it, so subscribers receive on their own queue.
  static let current = CurrentValueSubject<AgentActivity, Never>(.idle)
  private static var lock = os_unfair_lock()
  private static var activities = [ObjectIdentifier: AgentActivity]()

  /// Records what `source` is doing now. Sends under the lock, so changes from different
  /// sources publish in order and the last value sent is current.
  static func set(_ activity: AgentActivity, for source: ObjectIdentifier) {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    activities[source] = activity == .idle ? nil : activity
    let combined = activities.values.max() ?? .idle
    if combined != current.value {
      current.send(combined)
    }
  }
}
