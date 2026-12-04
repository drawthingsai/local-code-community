import Dflat
import FlatBuffers
import Foundation
import SQLite3
import SQLiteDflat

// MARK - SQLiteValue for Enumerations

// MARK - Serializer

extension ContextCacheEntry: FlatBuffersEncodable {
  public func to(flatBufferBuilder: inout FlatBufferBuilder) -> Offset {
    let __key = flatBufferBuilder.create(string: self.key)
    let __parentKey = self.parentKey.map { flatBufferBuilder.create(string: $0) } ?? Offset()
    let start = zzz_DflatGen_ContextCacheEntry.startContextCacheEntry(&flatBufferBuilder)
    zzz_DflatGen_ContextCacheEntry.add(key: __key, &flatBufferBuilder)
    zzz_DflatGen_ContextCacheEntry.add(parentKey: __parentKey, &flatBufferBuilder)
    zzz_DflatGen_ContextCacheEntry.add(segmentBytes: self.segmentBytes, &flatBufferBuilder)
    zzz_DflatGen_ContextCacheEntry.add(snapshotBytes: self.snapshotBytes, &flatBufferBuilder)
    zzz_DflatGen_ContextCacheEntry.add(lastAccess: self.lastAccess, &flatBufferBuilder)
    zzz_DflatGen_ContextCacheEntry.add(lastRestore: self.lastRestore, &flatBufferBuilder)
    return zzz_DflatGen_ContextCacheEntry.endContextCacheEntry(&flatBufferBuilder, start: start)
  }
}

extension Optional where Wrapped == ContextCacheEntry {
  func to(flatBufferBuilder: inout FlatBufferBuilder) -> Offset {
    self.map { $0.to(flatBufferBuilder: &flatBufferBuilder) } ?? Offset()
  }
}

extension ContextCacheEntry {
  public func toData() -> Data {
    var fbb = FlatBufferBuilder()
    let offset = to(flatBufferBuilder: &fbb)
    fbb.finish(offset: offset)
    return fbb.data
  }
}

// MARK - ChangeRequest

public final class ContextCacheEntryChangeRequest: Dflat.ChangeRequest {
  private var _o: ContextCacheEntry?
  public typealias Element = ContextCacheEntry
  public var _type: ChangeRequestType
  public var _rowid: Int64
  public var key: String
  public var parentKey: String?
  public var segmentBytes: Int64
  public var snapshotBytes: Int64
  public var lastAccess: Int64
  public var lastRestore: Int64
  private init(type _type: ChangeRequestType) {
    _o = nil
    self._type = _type
    _rowid = -1
    key = ""
    parentKey = nil
    segmentBytes = 0
    snapshotBytes = 0
    lastAccess = 0
    lastRestore = 0
  }
  private init(type _type: ChangeRequestType, _ _o: ContextCacheEntry) {
    self._o = _o
    self._type = _type
    _rowid = _o._rowid
    key = _o.key
    parentKey = _o.parentKey
    segmentBytes = _o.segmentBytes
    snapshotBytes = _o.snapshotBytes
    lastAccess = _o.lastAccess
    lastRestore = _o.lastRestore
  }
  public static func changeRequest(_ o: ContextCacheEntry) -> ContextCacheEntryChangeRequest? {
    let transactionContext = SQLiteTransactionContext.current!
    let key: SQLiteObjectKey = o._rowid >= 0 ? .rowid(o._rowid) : .primaryKey([o.key])
    let u = transactionContext.objectRepository.object(
      transactionContext.connection, ofType: ContextCacheEntry.self, for: key)
    return u.map { ContextCacheEntryChangeRequest(type: .update, $0) }
  }
  public static func upsertRequest(_ o: ContextCacheEntry) -> ContextCacheEntryChangeRequest {
    let transactionContext = SQLiteTransactionContext.current!
    let key: SQLiteObjectKey = o._rowid >= 0 ? .rowid(o._rowid) : .primaryKey([o.key])
    guard
      let u = transactionContext.objectRepository.object(
        transactionContext.connection, ofType: ContextCacheEntry.self, for: key)
    else {
      return Self.creationRequest(o)
    }
    let changeRequest = ContextCacheEntryChangeRequest(type: .update, o)
    changeRequest._o = u
    changeRequest._rowid = u._rowid
    return changeRequest
  }
  public static func creationRequest(_ o: ContextCacheEntry) -> ContextCacheEntryChangeRequest {
    let creationRequest = ContextCacheEntryChangeRequest(type: .creation, o)
    creationRequest._rowid = -1
    return creationRequest
  }
  public static func creationRequest() -> ContextCacheEntryChangeRequest {
    return ContextCacheEntryChangeRequest(type: .creation)
  }
  public static func deletionRequest(_ o: ContextCacheEntry) -> ContextCacheEntryChangeRequest? {
    let transactionContext = SQLiteTransactionContext.current!
    let key: SQLiteObjectKey = o._rowid >= 0 ? .rowid(o._rowid) : .primaryKey([o.key])
    let u = transactionContext.objectRepository.object(
      transactionContext.connection, ofType: ContextCacheEntry.self, for: key)
    return u.map { ContextCacheEntryChangeRequest(type: .deletion, $0) }
  }
  var _atom: ContextCacheEntry {
    let atom = ContextCacheEntry(
      key: key, parentKey: parentKey, segmentBytes: segmentBytes, snapshotBytes: snapshotBytes,
      lastAccess: lastAccess, lastRestore: lastRestore)
    atom._rowid = _rowid
    return atom
  }
  public func commit(_ toolbox: PersistenceToolbox) -> UpdatedObject? {
    guard let toolbox = toolbox as? SQLitePersistenceToolbox else { return nil }
    switch _type {
    case .creation:
      guard
        let insert = toolbox.connection.prepareStaticStatement(
          "INSERT INTO contextcacheentry (__pk0, p) VALUES (?1, ?2)")
      else { return nil }
      key.bindSQLite(insert, parameterId: 1)
      let atom = self._atom
      toolbox.flatBufferBuilder.clear()
      let offset = atom.to(flatBufferBuilder: &toolbox.flatBufferBuilder)
      toolbox.flatBufferBuilder.finish(offset: offset)
      let byteBuffer = toolbox.flatBufferBuilder.buffer
      let memory = byteBuffer.memory.advanced(by: byteBuffer.reader)
      let SQLITE_STATIC = unsafeBitCast(
        OpaquePointer(bitPattern: 0), to: sqlite3_destructor_type.self)
      sqlite3_bind_blob(insert, 2, memory, Int32(byteBuffer.size), SQLITE_STATIC)
      guard SQLITE_DONE == sqlite3_step(insert) else { return nil }
      _rowid = sqlite3_last_insert_rowid(toolbox.connection.sqlite)
      _type = .none
      atom._rowid = _rowid
      return .inserted(atom)
    case .update:
      guard let o = _o else { return nil }
      let atom = self._atom
      guard atom != o else {
        _type = .none
        return .identity(atom)
      }
      guard
        let update = toolbox.connection.prepareStaticStatement(
          "REPLACE INTO contextcacheentry (__pk0, p, rowid) VALUES (?1, ?2, ?3)")
      else { return nil }
      key.bindSQLite(update, parameterId: 1)
      toolbox.flatBufferBuilder.clear()
      let offset = atom.to(flatBufferBuilder: &toolbox.flatBufferBuilder)
      toolbox.flatBufferBuilder.finish(offset: offset)
      let byteBuffer = toolbox.flatBufferBuilder.buffer
      let memory = byteBuffer.memory.advanced(by: byteBuffer.reader)
      let SQLITE_STATIC = unsafeBitCast(
        OpaquePointer(bitPattern: 0), to: sqlite3_destructor_type.self)
      sqlite3_bind_blob(update, 2, memory, Int32(byteBuffer.size), SQLITE_STATIC)
      _rowid.bindSQLite(update, parameterId: 3)
      guard SQLITE_DONE == sqlite3_step(update) else { return nil }
      _type = .none
      return .updated(atom)
    case .deletion:
      guard
        let deletion = toolbox.connection.prepareStaticStatement(
          "DELETE FROM contextcacheentry WHERE rowid=?1")
      else { return nil }
      _rowid.bindSQLite(deletion, parameterId: 1)
      guard SQLITE_DONE == sqlite3_step(deletion) else { return nil }
      _type = .none
      return .deleted(_rowid)
    case .none:
      preconditionFailure()
    }
  }
}
