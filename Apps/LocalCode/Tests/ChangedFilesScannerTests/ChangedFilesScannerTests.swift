import Foundation
import XCTest

final class ChangedFilesScannerTests: XCTestCase {
  private var folderURL: URL!
  private var outsideURL: URL!

  override func setUpWithError() throws {
    let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ChangedFilesScannerTests-\(UUID().uuidString)", isDirectory: true)
    folderURL = rootURL.appendingPathComponent("project", isDirectory: true)
    outsideURL = rootURL.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: folderURL.deletingLastPathComponent())
  }

  private func write(_ text: String, to path: String, atomically: Bool = false) throws {
    let url = folderURL.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: atomically, encoding: .utf8)
  }

  /// A file's times and the clock can fall in the same microsecond; this puts the files written
  /// before a round clearly before it.
  private func waitForClock() {
    Thread.sleep(forTimeInterval: 0.01)
  }

  func testListsChangedFilesMostRecentFirst() throws {
    try write("kept", to: "kept.txt")
    try write("edited", to: "edited.js")
    try write("replaced", to: "replaced.js")
    try write("removed", to: "removed.txt")
    try write("kept", to: "src/kept.js")
    let movedFolderURL = outsideURL.appendingPathComponent("moved-folder", isDirectory: true)
    try FileManager.default.createDirectory(at: movedFolderURL, withIntermediateDirectories: true)
    try "report".write(
      to: movedFolderURL.appendingPathComponent("report.pdf"), atomically: false, encoding: .utf8)
    waitForClock()
    let scanner = ChangedFilesScanner(projectURL: folderURL)
    try write("edited again", to: "edited.js")
    try write("hidden", to: "hidden/.env")
    // A folder moved in keeps its files' times.
    try FileManager.default.moveItem(
      at: movedFolderURL, to: folderURL.appendingPathComponent("moved-folder"))
    // A file moved in keeps its old modification date.
    let movedURL = outsideURL.appendingPathComponent("moved.txt")
    try "moved".write(to: movedURL, atomically: false, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: movedURL.path)
    try FileManager.default.moveItem(
      at: movedURL, to: folderURL.appendingPathComponent("moved.txt"))
    try write("replaced again", to: "replaced.js", atomically: true)
    try FileManager.default.removeItem(at: folderURL.appendingPathComponent("removed.txt"))
    try write("scratch", to: "scratch.txt")
    try FileManager.default.removeItem(at: folderURL.appendingPathComponent("scratch.txt"))
    try "outside".write(
      to: outsideURL.appendingPathComponent("outside.txt"), atomically: false, encoding: .utf8)
    // A file added to a folder leaves the folder's other files out.
    try write("new", to: "src/new.js")

    scanner.finish()
    XCTAssertEqual(
      scanner.changedFiles,
      ChangedFiles(
        paths: [
          "src/new.js", "replaced.js", "moved.txt", "moved-folder/report.pdf", "hidden/.env",
          "edited.js",
        ], count: 6))
  }

  func testLeavesOutIgnoredAndMetadataFiles() throws {
    try write("dist/\n", to: ".gitignore")
    waitForClock()
    let scanner = ChangedFilesScanner(projectURL: folderURL)
    try write("bundle", to: "dist/bundle.js")
    try write("ref", to: ".git/HEAD")
    try write("cache", to: ".localc/metadata")
    try write("page", to: "index.html")

    scanner.finish()
    XCTAssertEqual(scanner.changedFiles, ChangedFiles(paths: ["index.html"], count: 1))
  }

  func testListsFilesChangedSinceAnEarlierStart() throws {
    let startDate = Date()
    try write("before", to: "before.txt")
    waitForClock()
    let scanner = ChangedFilesScanner(projectURL: folderURL, since: startDate)
    try write("after", to: "after.txt")

    scanner.finish()
    XCTAssertEqual(
      scanner.changedFiles, ChangedFiles(paths: ["after.txt", "before.txt"], count: 2))
  }

  func testKeepsTheMostRecentlyChangedFiles() throws {
    let scanner = ChangedFilesScanner(projectURL: folderURL)
    let fileCount = ChangedFilesScanner.maximumChangedFileCount + 3
    for index in 0..<fileCount {
      try write("file", to: "file\(index).txt")
      waitForClock()
    }
    // A file edited again at the end of the round is kept, ahead of the others.
    try write("file again", to: "file0.txt")

    scanner.finish()
    XCTAssertEqual(
      scanner.changedFiles,
      ChangedFiles(
        paths: ["file0.txt"]
          + (fileCount - ChangedFilesScanner.maximumChangedFileCount + 1..<fileCount).reversed()
          .map { "file\($0).txt" }, count: fileCount))
  }
}
