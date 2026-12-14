import Dispatch
import NNC
import Tokenizer
import os.lock

public protocol TextGenerator {
  static var estimatedKVCacheSize: UInt64 { get }
  /// The most memory the weights hold once loaded, which bounds how many KV caches fit beside them.
  var residentWeightsSize: UInt64 { get }

  var safeTokenizer: TiktokenTokenizer { get }
  var filePath: String { get }
  /// Every file it opens, `filePath` first. A model folder change can move any of them.
  var filePaths: [String] { get }
  func unload()
}

extension TextGenerator {
  public var filePaths: [String] { [filePath] }
}

/// A memory warning waiting for the prefill or decode loop, which can only garbage-collect the
/// graph between its steps on the generation queue. Weights stay, as the loop needs them next.
enum GenerationMemoryWarning {
  private static var lock = os_unfair_lock()
  private static var isPending = false

  /// Called by the warning handler, on any thread.
  static func post() {
    os_unfair_lock_lock(&lock)
    isPending = true
    os_unfair_lock_unlock(&lock)
  }

  /// Whether a warning came since the last call, which then leaves none pending.
  static func take() -> Bool {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    let wasPending = isPending
    isPending = false
    return wasPending
  }
}

/// Pauses the prefill and decode loops while the app is in the background. iOS suspends the app
/// soon after its scene's didEnterBackground returns, and what it left on the GPU goes on alone.
/// A streaming layer's work there waits for experts that only the app can read, so the GPU
/// hangs. Until didEnterBackground returns the GPU stays available, so it returns once the loops
/// have nothing left there.
enum GenerationBackgroundPause {
  private static var lock = os_unfair_lock()
  private static var isInBackground = false
  private static var isTerminating = false
  /// Entered while the app is in the background.
  private static let background = DispatchGroup()
  /// Entered by each loop that may have work on the GPU.
  private static let running = DispatchGroup()

  /// Called on the main thread as the scene enters the background. Blocks until the loops pause,
  /// within a decode step or a prompt chunk.
  static func enterBackground() {
    // A Mac app keeps running, and keeps the GPU, in the background.
    #if !targetEnvironment(macCatalyst)
      os_unfair_lock_lock(&lock)
      let didEnter = !isInBackground && !isTerminating
      if didEnter {
        isInBackground = true
        background.enter()
      }
      os_unfair_lock_unlock(&lock)
      if didEnter { running.wait() }
    #endif
  }

  static func enterForeground() {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    guard isInBackground else { return }
    isInBackground = false
    background.leave()
  }

  /// Called on the main thread as the app terminates. A loop paused in the background would
  /// wait for a foreground that does not come, so it goes on, and no loop pauses after it.
  static func terminate() {
    os_unfair_lock_lock(&lock)
    isTerminating = true
    os_unfair_lock_unlock(&lock)
    enterForeground()
  }

  /// Starts a loop, in the foreground.
  static func begin() {
    while true {
      os_unfair_lock_lock(&lock)
      let isStarted = !isInBackground
      if isStarted { running.enter() }
      os_unfair_lock_unlock(&lock)
      if isStarted { return }
      background.wait()
    }
  }

  /// Between two steps of a loop: in the background, finishes what is on the GPU and waits for
  /// the foreground.
  static func pauseWhenBackground(graph: DynamicGraph) {
    os_unfair_lock_lock(&lock)
    let isPausing = isInBackground
    os_unfair_lock_unlock(&lock)
    guard isPausing else { return }
    end(graph: graph)
    begin()
  }

  static func end(graph: DynamicGraph) {
    graph.joined()
    running.leave()
  }
}
