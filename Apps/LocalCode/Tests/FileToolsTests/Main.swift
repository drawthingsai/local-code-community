import BazelTestObservation
import Darwin

// Mirrors the main rules_swift generates for swift-testing, but terminates with _Exit.
@main
enum FileToolsTestMain {
  static func main() {
    do {
      try loadTestingLibraries()
    } catch {
      print("Could not load testing libraries: \(error)")
      fflush(nil)
      _Exit(1)
    }
    Task {
      let succeeded: Bool
      do {
        try await SwiftTestingRunner.run()
        try XUnitTestRecorder.shared.writeXML()
        succeeded = XUnitTestRecorder.shared.testCount > 0 && !XUnitTestRecorder.shared.hasFailure
      } catch {
        print("Could not run file tools tests: \(error)")
        succeeded = false
      }
      fflush(nil)
      // ios_system interposes exit() and _exit() to terminate a shell thread, which crashes on
      // this concurrency thread. _Exit terminates the test process with the actual test result.
      _Exit(succeeded ? 0 : 1)
    }
    _asyncMainDrainQueue()
  }
}
