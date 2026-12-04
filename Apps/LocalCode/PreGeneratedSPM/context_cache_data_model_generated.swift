import Dflat
import FlatBuffers
import Foundation
import SQLite3
import SQLiteDflat

public final class ContextCacheEntry: Dflat.Atom, SQLiteDflat.SQLiteAtom, FlatBuffersDecodable,
  Equatable
{
  public static func == (lhs: ContextCacheEntry, rhs: ContextCacheEntry) -> Bool {
    guard lhs.key == rhs.key else { return false }
    guard lhs.parentKey == rhs.parentKey else { return false }
    guard lhs.segmentBytes == rhs.segmentBytes else { return false }
    guard lhs.snapshotBytes == rhs.snapshotBytes else { return false }
    guard lhs.lastAccess == rhs.lastAccess else { return false }
    guard lhs.lastRestore == rhs.lastRestore else { return false }
    return true
  }
  public var _rowid: Int64 = -1
  public var _changesTimestamp: Int64 = -1
  public let key: String
  public let parentKey: String?
  public let segmentBytes: Int64
  public let snapshotBytes: Int64
  public let lastAccess: Int64
  public let lastRestore: Int64
  public init(
    key: String, parentKey: String? = nil, segmentBytes: Int64? = 0, snapshotBytes: Int64? = 0,
    lastAccess: Int64? = 0, lastRestore: Int64? = 0
  ) {
    self.key = key
    self.parentKey = parentKey ?? nil
    self.segmentBytes = segmentBytes ?? 0
    self.snapshotBytes = snapshotBytes ?? 0
    self.lastAccess = lastAccess ?? 0
    self.lastRestore = lastRestore ?? 0
  }
  public init(_ obj: zzz_DflatGen_ContextCacheEntry) {
    self.key = obj.key!
    self.parentKey = obj.parentKey
    self.segmentBytes = obj.segmentBytes
    self.snapshotBytes = obj.snapshotBytes
    self.lastAccess = obj.lastAccess
    self.lastRestore = obj.lastRestore
  }
  public static func from(data: Data) -> Self {
    return data.withUnsafeBytes { buffer in
      let bb = ByteBuffer(
        assumingMemoryBound: UnsafeMutableRawPointer(mutating: buffer.baseAddress!),
        capacity: buffer.count)
      return Self(zzz_DflatGen_ContextCacheEntry.getRootAsContextCacheEntry(bb: bb))
    }
  }
  public static func from(byteBuffer bb: ByteBuffer) -> Self {
    Self(zzz_DflatGen_ContextCacheEntry.getRootAsContextCacheEntry(bb: bb))
  }
  public static func verify(byteBuffer bb: ByteBuffer) -> Bool {
    do {
      var bb = bb
      var verifier = try Verifier(buffer: &bb)
      try ForwardOffset<zzz_DflatGen_ContextCacheEntry>.verify(
        &verifier, at: 0, of: zzz_DflatGen_ContextCacheEntry.self)
      return true
    } catch {
      return false
    }
  }
  public static var flatBuffersSchemaVersion: String? {
    return nil
  }
  public static var table: String { "contextcacheentry" }
  public static var indexFields: [String] { [] }
  public static func setUpSchema(_ toolbox: PersistenceToolbox) {
    guard let sqlite = ((toolbox as? SQLitePersistenceToolbox).map { $0.connection }) else {
      return
    }
    sqlite3_exec(
      sqlite.sqlite,
      "CREATE TABLE IF NOT EXISTS contextcacheentry (rowid INTEGER PRIMARY KEY AUTOINCREMENT, __pk0 TEXT, p BLOB, UNIQUE(__pk0))",
      nil, nil, nil)
  }
  public static func insertIndex(
    _ toolbox: PersistenceToolbox, field: String, rowid: Int64, table: ByteBuffer
  ) -> Bool {
    return true
  }
}

public struct ContextCacheEntryBuilder {
  public var key: String
  public var parentKey: String?
  public var segmentBytes: Int64
  public var snapshotBytes: Int64
  public var lastAccess: Int64
  public var lastRestore: Int64
  public init(from object: ContextCacheEntry) {
    key = object.key
    parentKey = object.parentKey
    segmentBytes = object.segmentBytes
    snapshotBytes = object.snapshotBytes
    lastAccess = object.lastAccess
    lastRestore = object.lastRestore
  }
  public func build() -> ContextCacheEntry {
    ContextCacheEntry(
      key: key, parentKey: parentKey, segmentBytes: segmentBytes, snapshotBytes: snapshotBytes,
      lastAccess: lastAccess, lastRestore: lastRestore)
  }
}

#if compiler(>=5.5) && canImport(_Concurrency)
  extension ContextCacheEntry: @unchecked Sendable {}
#endif
