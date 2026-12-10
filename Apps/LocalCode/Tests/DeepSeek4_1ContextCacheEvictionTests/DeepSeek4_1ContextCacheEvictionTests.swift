import Dflat
import Foundation
import LLM
import NNC
import SQLite3
import SQLiteDflat
import XCTest

final class DeepSeek4_1ContextCacheEvictionTests: XCTestCase {
  private typealias Context = DeepSeek4_1ContextCacheEvictionManager.Context

  /// Three source layers at ratio 2 and one at ratio 1, 512 compressed and 128 indexer Float16
  /// columns each, for 4,096 tokens.
  private static let sliceBytes = (3 * 2_048 + 4_096) * (512 + 128) * 2
  /// The raw lengths, every layer's and drafter stage's full raw window, and the drafter's target
  /// rows.
  private static let checkpointBytes = 40 * 4 + (40 + 3) * 128 * 512 * 2 + 128 * 3 * 5_120 * 4
  /// With one checkpoint a context, a full context is 256 slices and one checkpoint. The tests run
  /// on a Mac, where the limit is 32 GiB if that is more.
  private static let checkpointStride = 1 << 20
  private static let limit = max(256 * sliceBytes + checkpointBytes, 32 << 30)
  /// A third of the limit, which the seeded slices are sized in.
  private static let unit = limit / 3

  private var directory: URL!
  private var storePath: String!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    storePath = directory.appendingPathComponent("context_cache.sqlite3").path
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: directory)
  }

  private func key(_ index: Int) -> String {
    String(format: "%064x/deepseek4_1/full", index)
  }

  private var manager: DeepSeek4_1ContextCacheEvictionManager {
    DeepSeek4_1ContextCacheEvictionManager(
      storePath: storePath, configuration: .deepSeekV4_1Flash,
      checkpointStride: Self.checkpointStride)
  }

  private func write(_ tensorKeys: [String], to store: DynamicGraph.Store) {
    for tensorKey in tensorKeys {
      store.write(tensorKey, tensor: Tensor<Float>([1, 2], .CPU, .C(2)))
    }
  }

  /// Writes `tensorKeys`, then saves `context`, as the cache does.
  private func save(_ context: Context, writing tensorKeys: [String] = []) {
    let manager = manager
    _ = DynamicGraph().openStore(storePath, flags: []) { store in
      write(tensorKeys, to: store)
      manager.save(store: store, context: context)
    }
    manager.joined()
  }

  private func restore(_ context: Context) {
    let manager = manager
    _ = DynamicGraph().openStore(storePath, flags: .readOnly) { store in
      manager.restore(store: store, context: context)
    }
    manager.joined()
  }

  private func seed(_ entries: [ContextCacheEntry], tensorKeys: [String]) {
    _ = DynamicGraph().openStore(storePath, flags: []) { store in
      write(tensorKeys, to: store)
    }
    let workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
    workspace.performChanges([ContextCacheEntry.self]) { transactionContext in
      for entry in entries {
        transactionContext.try(submit: ContextCacheEntryChangeRequest.upsertRequest(entry))
      }
    }
    workspace.shutdown(flags: .truncate, completion: nil)
  }

  private func entry(
    _ key: String, parent: String = "", segment: Int, checkpoint: Int = 0, access: Int64 = 0,
    restore: Int64 = 0
  ) -> ContextCacheEntry {
    ContextCacheEntry(
      key: key, parentKey: parent, segmentBytes: Int64(segment), snapshotBytes: Int64(checkpoint),
      lastAccess: access, lastRestore: restore)
  }

  private func entries() -> [String: ContextCacheEntry] {
    let workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
    defer { workspace.shutdown(flags: [], completion: nil) }
    return Dictionary(
      workspace.fetch(for: ContextCacheEntry.self).all().map { ($0.key, $0) },
      uniquingKeysWith: { $1 })
  }

  private func tensorKeys() -> Set<String> {
    let result = DynamicGraph().openStore(storePath, flags: .readOnly) { Set($0.keys) }
    guard case .success(let keys) = result else { return [] }
    return keys
  }

  /// Opened to write, because reading a file in WAL creates its shared-memory file.
  private func journalMode() -> String? {
    var sqlite: OpaquePointer? = nil
    defer { sqlite3_close(sqlite) }
    guard sqlite3_open_v2(storePath, &sqlite, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
      return nil
    }
    var statement: OpaquePointer? = nil
    defer { sqlite3_finalize(statement) }
    sqlite3_prepare_v2(sqlite, "PRAGMA journal_mode", -1, &statement, nil)
    guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0)
    else { return nil }
    return String(cString: text)
  }

  func testSaveRecordsTheSlicesAndTouchesTheChainItExtends() {
    let (k1, k2, k3) = (key(1), key(2), key(3))
    save(Context(keys: [k1, k2]), writing: ["\(k1)/compressed/2/kv", "\(k2)/raw_lengths"])
    var entries = entries()
    XCTAssertEqual(entries[k1]?.parentKey ?? "", "")
    XCTAssertEqual(entries[k1]?.segmentBytes, Int64(Self.sliceBytes))
    XCTAssertEqual(entries[k1]?.snapshotBytes, 0)
    XCTAssertEqual(entries[k2]?.parentKey, k1)
    XCTAssertEqual(entries[k2]?.snapshotBytes, Int64(Self.checkpointBytes))
    // Dflat wrote after the tensors, and the store is back on its rollback journal.
    XCTAssertEqual(journalMode(), "delete")
    XCTAssertFalse(FileManager.default.fileExists(atPath: storePath + "-wal"))
    XCTAssertEqual(tensorKeys(), ["\(k1)/compressed/2/kv", "\(k2)/raw_lengths"])

    let saved = entries[k1]!.lastAccess
    save(Context(parentKey: k2, keys: [k3]))
    entries = self.entries()
    XCTAssertEqual(entries[k3]?.parentKey, k2)
    XCTAssertGreaterThan(entries[k1]!.lastAccess, saved)
    XCTAssertEqual(entries[k1]?.lastAccess, entries[k3]?.lastAccess)
    XCTAssertEqual(entries[k2]?.snapshotBytes, Int64(Self.checkpointBytes))
  }

  func testSaveTurnsAStoreLeftInWALBackToTheRollbackJournal() {
    let k1 = key(1)
    seed([], tensorKeys: ["\(key(9))/compressed/2/kv"])
    // As when the app is killed between Dflat's commit and its truncate. NNC keeps a file's mode.
    var sqlite: OpaquePointer? = nil
    sqlite3_open_v2(storePath, &sqlite, SQLITE_OPEN_READWRITE, nil)
    sqlite3_exec(sqlite, "PRAGMA journal_mode=WAL", nil, nil, nil)
    sqlite3_close(sqlite)
    XCTAssertEqual(journalMode(), "wal")
    save(Context(keys: [k1]), writing: ["\(k1)/compressed/2/kv"])
    XCTAssertEqual(journalMode(), "delete")
    XCTAssertFalse(FileManager.default.fileExists(atPath: storePath + "-wal"))
    XCTAssertEqual(Set(entries().keys), [k1])
  }

  func testEvictionRemovesADeadLeafBeforeThinningTheOldestUnrestoredCheckpoint() {
    let (p, q, r, s, n) = (key(1), key(2), key(3), key(4), key(5))
    seed(
      [
        entry(p, segment: Self.unit / 4, checkpoint: Self.unit, access: 100),
        entry(q, parent: p, segment: Self.unit / 4, checkpoint: Self.unit, access: 100),
        entry(r, parent: p, segment: Self.unit / 4, access: 200),
        entry(s, segment: Self.unit / 4, checkpoint: Self.unit / 2, access: 300),
      ],
      tensorKeys: [p, q, s].flatMap { ["\($0)/compressed/2/kv", "\($0)/raw_lengths"] } + [
        "\(r)/compressed/2/kv"
      ])
    XCTAssertGreaterThan(7 * Self.unit / 2, Self.limit)
    save(Context(parentKey: s, keys: [n]))
    let entries = entries()
    // r has no checkpoint and nothing extends it, so it goes first even though p is older. That is
    // not enough, and p is the inner slice nothing restored from, so it loses its checkpoint and
    // keeps its KV.
    XCTAssertEqual(Set(entries.keys), [p, q, s, n])
    XCTAssertEqual(entries[p]?.snapshotBytes, 0)
    XCTAssertEqual(entries[q]?.snapshotBytes, Int64(Self.unit))
    XCTAssertEqual(entries[s]?.snapshotBytes, Int64(Self.unit / 2))
    XCTAssertEqual(entries[s]?.lastAccess, entries[n]?.lastAccess)
    XCTAssertEqual(
      tensorKeys(),
      [
        "\(p)/compressed/2/kv", "\(q)/compressed/2/kv", "\(q)/raw_lengths",
        "\(s)/compressed/2/kv", "\(s)/raw_lengths",
      ])
  }

  func testEvictionRemovesALeafWithoutCheckpointThenItsParent() {
    let (c1, c2, d, n) = (key(1), key(2), key(3), key(4))
    let otherModel = String(format: "%064x/deepseek4", 1)
    seed(
      [
        entry(c1, segment: 5 * Self.unit / 2, access: 100),
        entry(c2, parent: c1, segment: Self.unit, access: 100),
        entry(d, segment: Self.unit / 2, checkpoint: Self.unit / 4, access: 50),
        entry(otherModel, segment: 8 * Self.unit),
      ],
      tensorKeys: [c1, c2, d, otherModel].map { "\($0)/compressed/2/kv" } + ["suspension/1/state"])
    save(Context(keys: [n]))
    XCTAssertEqual(Set(entries().keys), [d, n, otherModel])
    // Other models' tensors and suspended turns stay.
    XCTAssertEqual(
      tensorKeys(), ["\(d)/compressed/2/kv", "\(otherModel)/compressed/2/kv", "suspension/1/state"])
  }

  func testRestoreRecordsThePathAndAdoptsSlicesWithoutEntries() {
    let (k1, k2, k3) = (key(1), key(2), key(3))
    seed([entry(k1, segment: Self.sliceBytes, access: 100)], tensorKeys: ["\(k1)/compressed/2/kv"])
    restore(Context(keys: [k1, k2, k3]))
    let entries = entries()
    XCTAssertEqual(entries[k2]?.parentKey, k1)
    XCTAssertEqual(entries[k2]?.snapshotBytes, 0)
    XCTAssertEqual(entries[k2]?.lastRestore, 0)
    XCTAssertEqual(entries[k3]?.parentKey, k2)
    XCTAssertEqual(entries[k3]?.snapshotBytes, Int64(Self.checkpointBytes))
    XCTAssertGreaterThan(entries[k3]!.lastRestore, 100)
    XCTAssertEqual(entries[k1]?.lastAccess, entries[k3]?.lastRestore)
    // Dflat recorded after NNC closed the store, and left no WAL behind.
    XCTAssertEqual(journalMode(), "delete")
    XCTAssertFalse(FileManager.default.fileExists(atPath: storePath + "-wal"))
  }
}
