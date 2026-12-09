import Darwin
import Foundation
import Ripgrep

/// The files a round created or modified in the project folder: the most recently changed few,
/// most recent first, as paths relative to the folder, and how many there were in all.
struct ChangedFiles: Equatable {
  var paths = [String]()
  var count = 0
}

/// Finds the files a round created or modified in the project folder, whichever tool, shell
/// command or script wrote them.
///
/// It notes when the round started, and `finish()` scans the folder for the files whose status
/// changed since. Writing a file, renaming one into the folder or changing its permissions sets
/// that time to the current time, and no tool can set it back. A folder moved or renamed keeps its
/// files' times, but the time it was added to its parent is new, so its files are listed too. A
/// file created and removed within
/// the round, one written outside the folder (such as in `$TMPDIR`), and a removed file are not
/// listed. The scan leaves out what the folder's ignore files ignore, even outside a git
/// repository, and `.git` and `.localc`, but includes hidden files.
final class ChangedFilesScanner {
  /// A folder with more files than this lists none: its scan would hold up the end of the round.
  /// It is about twice the files a large app repository has.
  private static let maximumFileCount = 50_000
  /// The most files a round keeps. A reply shows them all when its list is open, and this many
  /// still fit in the chat of an iPhone Duo below three lines of the reply. Unfolded, its chat is
  /// 399 pt tall; the reply's last three lines, the row under them, the card's edges and All files
  /// take 141 pt, which leaves room for eight 32 pt rows.
  static let maximumChangedFileCount = 8

  private final class ScanContext {
    let rootPath: String
    let startTime: TimeInterval
    /// When each folder was added to its parent, if that was in the round, by its relative path.
    var folderAddedTimes = [String: TimeInterval]()
    var changedFiles = [(path: String, changeTime: TimeInterval)]()

    init(rootPath: String, startTime: TimeInterval) {
      self.rootPath = rootPath
      self.startTime = startTime
    }
  }

  private static let pathCallback:
    @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void = {
      context, path, pathLength in
      guard let context, let path else { return }
      let scanContext = Unmanaged<ScanContext>.fromOpaque(context).takeUnretainedValue()
      let relativePath = String(
        decoding: UnsafeBufferPointer(start: path, count: pathLength), as: UTF8.self)
      func seconds(_ time: timespec) -> TimeInterval {
        TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9
      }
      var status = stat()
      // A file removed since it was listed is left out.
      guard lstat(scanContext.rootPath + "/" + relativePath, &status) == 0 else { return }
      var changeTime = seconds(status.st_ctimespec)
      // A file in a folder added in the round arrived with the folder.
      var searchStart = relativePath.startIndex
      while let slash = relativePath[searchStart...].firstIndex(of: "/") {
        let folder = String(relativePath[..<slash])
        searchStart = relativePath.index(after: slash)
        let addedTime: TimeInterval
        if let cachedAddedTime = scanContext.folderAddedTimes[folder] {
          addedTime = cachedAddedTime
        } else {
          let folderPath = scanContext.rootPath + "/" + folder
          var folderStatus = stat()
          // Adding a folder to its parent changes its status too, which is cheaper to read.
          if lstat(folderPath, &folderStatus) == 0,
            seconds(folderStatus.st_ctimespec) >= scanContext.startTime,
            let addedDate = try? URL(fileURLWithPath: folderPath, isDirectory: true)
              .resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate
          {
            addedTime = addedDate.timeIntervalSince1970
          } else {
            addedTime = 0
          }
          scanContext.folderAddedTimes[folder] = addedTime
        }
        changeTime = max(changeTime, addedTime)
      }
      guard changeTime >= scanContext.startTime else { return }
      scanContext.changedFiles.append((relativePath, changeTime))
    }

  private let projectURL: URL
  private let startDate: Date
  /// What `finish()` found. Read it after `finish()` returns, on its queue or one it hands on to.
  private(set) var changedFiles = ChangedFiles()

  /// A round that goes on with an earlier one, such as a paused reply continued, passes when that
  /// one started.
  init(projectURL: URL, since startDate: Date = Date()) {
    self.projectURL = projectURL
    self.startDate = startDate
  }

  /// Scans the folder for the files created or modified since the round started, into
  /// `changedFiles`, at most `maximumChangedFileCount` of them, most recently changed first. A
  /// file's time is its last change, so one edited again late in the round stays in the list.
  /// The round's owner calls it before the round stops being active, so the reply that lists the
  /// files is saved before anything sees its thread idle. It blocks for the scan; call it off the
  /// main queue.
  func finish() {
    let didStartAccessing = projectURL.startAccessingSecurityScopedResource()
    defer {
      if didStartAccessing { projectURL.stopAccessingSecurityScopedResource() }
    }
    let scanContext = ScanContext(
      rootPath: projectURL.path, startTime: startDate.timeIntervalSince1970)
    var maxFilesReached = false
    let status = withExtendedLifetime(scanContext) {
      projectURL.path.withCString { root in
        local_code_ripgrep_list_files(
          root, Self.maximumFileCount, Unmanaged.passUnretained(scanContext).toOpaque(),
          Self.pathCallback, nil, &maxFilesReached)
      }
    }
    guard status == Int32(LOCAL_CODE_RIPGREP_STATUS_OK), !maxFilesReached else {
      changedFiles = ChangedFiles()
      return
    }
    // Files that arrived together, in a folder moved in, follow their paths.
    let paths = scanContext.changedFiles.sorted {
      $0.changeTime != $1.changeTime ? $0.changeTime > $1.changeTime : $0.path < $1.path
    }.map(\.path)
    changedFiles = ChangedFiles(
      paths: Array(paths.prefix(Self.maximumChangedFileCount)), count: paths.count)
  }
}
