import Dflat
import FlatBuffers

extension ContextCacheEntry {

  private static func _tr__f4(_ table: ByteBuffer) -> String? {
    let tr0 = zzz_DflatGen_ContextCacheEntry.getRootAsContextCacheEntry(bb: table)
    return tr0.key!
  }
  private static func _or__f4(_ or0: ContextCacheEntry) -> String? {
    return or0.key
  }
  public static let key: FieldExpr<String, ContextCacheEntry> = FieldExpr(
    name: "__pk0", primaryKey: true, hasIndex: false, tableReader: _tr__f4, objectReader: _or__f4)

  private static func _tr__f6(_ table: ByteBuffer) -> String? {
    let tr0 = zzz_DflatGen_ContextCacheEntry.getRootAsContextCacheEntry(bb: table)
    guard let s = tr0.parentKey else { return nil }
    return s
  }
  private static func _or__f6(_ or0: ContextCacheEntry) -> String? {
    guard let s = or0.parentKey else { return nil }
    return s
  }
  public static let parentKey: FieldExpr<String, ContextCacheEntry> = FieldExpr(
    name: "f6", primaryKey: false, hasIndex: false, tableReader: _tr__f6, objectReader: _or__f6)

  private static func _tr__f8(_ table: ByteBuffer) -> Int64? {
    let tr0 = zzz_DflatGen_ContextCacheEntry.getRootAsContextCacheEntry(bb: table)
    return tr0.segmentBytes
  }
  private static func _or__f8(_ or0: ContextCacheEntry) -> Int64? {
    return or0.segmentBytes
  }
  public static let segmentBytes: FieldExpr<Int64, ContextCacheEntry> = FieldExpr(
    name: "f8", primaryKey: false, hasIndex: false, tableReader: _tr__f8, objectReader: _or__f8)

  private static func _tr__f10(_ table: ByteBuffer) -> Int64? {
    let tr0 = zzz_DflatGen_ContextCacheEntry.getRootAsContextCacheEntry(bb: table)
    return tr0.snapshotBytes
  }
  private static func _or__f10(_ or0: ContextCacheEntry) -> Int64? {
    return or0.snapshotBytes
  }
  public static let snapshotBytes: FieldExpr<Int64, ContextCacheEntry> = FieldExpr(
    name: "f10", primaryKey: false, hasIndex: false, tableReader: _tr__f10, objectReader: _or__f10)

  private static func _tr__f12(_ table: ByteBuffer) -> Int64? {
    let tr0 = zzz_DflatGen_ContextCacheEntry.getRootAsContextCacheEntry(bb: table)
    return tr0.lastAccess
  }
  private static func _or__f12(_ or0: ContextCacheEntry) -> Int64? {
    return or0.lastAccess
  }
  public static let lastAccess: FieldExpr<Int64, ContextCacheEntry> = FieldExpr(
    name: "f12", primaryKey: false, hasIndex: false, tableReader: _tr__f12, objectReader: _or__f12)

  private static func _tr__f14(_ table: ByteBuffer) -> Int64? {
    let tr0 = zzz_DflatGen_ContextCacheEntry.getRootAsContextCacheEntry(bb: table)
    return tr0.lastRestore
  }
  private static func _or__f14(_ or0: ContextCacheEntry) -> Int64? {
    return or0.lastRestore
  }
  public static let lastRestore: FieldExpr<Int64, ContextCacheEntry> = FieldExpr(
    name: "f14", primaryKey: false, hasIndex: false, tableReader: _tr__f14, objectReader: _or__f14)
}
