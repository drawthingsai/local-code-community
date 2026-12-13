import Darwin
import Dispatch
import os.lock

// Signal handling belongs to the CLI process, outside the shared agent utilities.
final class AgentCLIInterrupt {
  private var lock = os_unfair_lock()
  private var receivedSignal: Int32?
  private var onInterrupt: () -> Void
  private var sources = [DispatchSourceSignal]()
  private var previousHandlers = [(Int32, sig_t?)]()

  init(onInterrupt: @escaping () -> Void = {}) {
    self.onInterrupt = onInterrupt
    let queue = DispatchQueue(label: "LocalCodeCLI.signals")
    for number in [SIGINT, SIGTERM] {
      previousHandlers.append((number, signal(number, SIG_IGN)))
      let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
      source.setEventHandler { [weak self] in
        guard let self else { return }
        os_unfair_lock_lock(&self.lock)
        self.receivedSignal = number
        let handler = self.onInterrupt
        os_unfair_lock_unlock(&self.lock)
        handler()
      }
      source.resume()
      sources.append(source)
    }
  }

  func setHandler(_ handler: @escaping () -> Void) {
    os_unfair_lock_lock(&lock)
    onInterrupt = handler
    os_unfair_lock_unlock(&lock)
  }

  var signalNumber: Int32? {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return receivedSignal
  }

  deinit {
    for source in sources { source.cancel() }
    for (number, handler) in previousHandlers { _ = signal(number, handler) }
  }
}
