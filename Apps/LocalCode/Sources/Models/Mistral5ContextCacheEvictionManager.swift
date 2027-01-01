import Dflat
import Foundation
import LLM
import NNC
import SQLiteDflat

/// Keeps Mistral 5's attention slices and DeltaProduct checkpoints within the project budget.
///
/// Evicting a leaf drops both. A slice that another prefix extends can give up
/// its checkpoint but must keep its attention and indexer rows.
struct Mistral5ContextCacheEvictionManager: ContextCacheEvictionManager {
  /// The slices written or read in order, ending at the checkpoint.
  struct Context {
    /// The slice the first one extends, or empty from the start.
    var parentKey = ""
    var keys = [String]()
  }

  private let attentionLayerCount: Int
  private let recurrentLayerCount: Int
  private let sliceBytes: Int
  private let checkpointBytes: Int
  private let checkpointStride: Int
  private let namespace: String
  private let workspace: SQLiteWorkspace

  init(storePath: String, configuration: Mistral5ModelConfiguration, checkpointStride: Int) {
    attentionLayerCount = configuration.layerKinds.filter { $0 == .attention }.count
    recurrentLayerCount = configuration.layerKinds.filter { $0 == .deltaProduct }.count
    sliceBytes =
      attentionLayerCount * Mistral5ContextCache.checkpointStorageStride
      * configuration.attentionBytesPerToken
    let stateBytes =
      (configuration.linearConvKernel - 1) * configuration.linearConvDim
      * MemoryLayout<Float16>.size
      + configuration.linearHeads * configuration.linearValueHeadDim
      * (configuration.linearKeyHeadDim * MemoryLayout<Float16>.size + MemoryLayout<Float>.size)
    checkpointBytes = recurrentLayerCount * stateBytes + MemoryLayout<Int32>.size
    self.checkpointStride = checkpointStride
    namespace = configuration.contextCacheNamespace
    workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
  }

  /// Space for 512K tokens of slices and checkpoints, with a 32 GiB minimum on Mac.
  private var limit: Int {
    let length = 512 * 1_024
    let tokenLimit =
      length / Mistral5ContextCache.checkpointStorageStride * sliceBytes
      + length / checkpointStride * checkpointBytes
    #if os(macOS)
      let isMac = true
    #else
      let isMac = ProcessInfo.processInfo.isMacCatalystApp
    #endif
    return isMac ? max(tokenLimit, 32 * 1_024 * 1_024 * 1_024) : tokenLimit
  }

  func save(store: DynamicGraph.Store, context: Context) {
    guard let lastKey = context.keys.last else { return }
    var entries = [String: ContextCacheEntry]()
    for entry in workspace.fetch(for: ContextCacheEntry.self).where(
      ContextCacheEntry.key.notIn(context.keys))
    where entry.key.hasSuffix("/\(namespace)") {
      entries[entry.key] = entry
    }
    var bytes = context.keys.count * sliceBytes + checkpointBytes
    var children = [context.parentKey: 1]
    for entry in entries.values {
      children[entry.parentKey ?? "", default: 0] += 1
      bytes += Int(entry.segmentBytes + entry.snapshotBytes)
    }
    var removedKeys = Set<String>()
    var thinnedKeys = Set<String>()
    while bytes > limit {
      let candidates = entries.values.compactMap {
        entry -> (rank: (Int, Int64, Int64, String), entry: ContextCacheEntry)? in
        guard !removedKeys.contains(entry.key) else { return nil }
        let hasCheckpoint = entry.snapshotBytes > 0 && !thinnedKeys.contains(entry.key)
        if children[entry.key, default: 0] > 0 {
          return hasCheckpoint ? ((1, entry.lastRestore, entry.lastAccess, entry.key), entry) : nil
        }
        // Nothing needs a slice no other one extends and no restore can resume from.
        return ((hasCheckpoint ? 1 : 0, entry.lastAccess, entry.lastAccess, entry.key), entry)
      }
      guard let entry = candidates.min(by: { $0.rank < $1.rank })?.entry else { break }
      if children[entry.key, default: 0] > 0 {
        thinnedKeys.insert(entry.key)
        bytes -= Int(entry.snapshotBytes)
      } else {
        removedKeys.insert(entry.key)
        children[entry.parentKey ?? "", default: 0] -= 1
        bytes -=
          Int(entry.segmentBytes) + (thinnedKeys.contains(entry.key) ? 0 : Int(entry.snapshotBytes))
      }
    }
    store.withTransaction {
      for key in removedKeys {
        // Each attention layer stores a combined KV tensor and a separate indexer tensor.
        for i in 0..<(2 * attentionLayerCount) {
          store.remove("\(key)/attention/\(i)")
        }
      }
      for key in removedKeys.union(thinnedKeys) {
        store.remove("\(key)/snapshot")
        for i in 0..<recurrentLayerCount {
          store.remove("\(key)/conv/\(i)")
          store.remove("\(key)/recurrent/\(i)")
          store.remove("\(key)/recurrent_scale/\(i)")
        }
      }
    }

    // The slices this save extends, which a restore of it reads.
    var pathKeys = Set<String>()
    var key = context.parentKey
    while let entry = entries[key], pathKeys.insert(key).inserted {
      key = entry.parentKey ?? ""
    }
    workspace.performChanges([ContextCacheEntry.self]) { transactionContext in
      // Past the newest use in the store, so recency keeps its order if the clock goes back.
      let latest =
        workspace.fetch(for: ContextCacheEntry.self).all(
          limit: .limit(1), orderBy: [ContextCacheEntry.lastAccess.descending]
        ).first?.lastAccess ?? 0
      let now = max(Int64(Date().timeIntervalSince1970 * 1_000), latest + 1)
      for key in removedKeys {
        guard let entry = entries[key],
          let request = ContextCacheEntryChangeRequest.deletionRequest(entry)
        else {
          continue
        }
        transactionContext.try(submit: request)
      }
      for key in pathKeys.union(thinnedKeys).subtracting(removedKeys) {
        guard let entry = entries[key],
          let request = ContextCacheEntryChangeRequest.changeRequest(entry)
        else {
          continue
        }
        if pathKeys.contains(key) {
          request.lastAccess = now
        }
        if thinnedKeys.contains(key) {
          request.snapshotBytes = 0
        }
        transactionContext.try(submit: request)
      }
      let updated = Dictionary(
        workspace.fetch(for: ContextCacheEntry.self).where(ContextCacheEntry.key.in(context.keys))
          .map { ($0.key, $0) }, uniquingKeysWith: { $1 })
      var parentKey = context.parentKey
      for key in context.keys {
        if let entry = updated[key],
          let request = ContextCacheEntryChangeRequest.changeRequest(entry)
        {
          // A slice written again keeps the checkpoint it has, unless this save wrote one there.
          request.lastAccess = now
          if key == lastKey {
            request.snapshotBytes = Int64(checkpointBytes)
          }
          transactionContext.try(submit: request)
        } else {
          transactionContext.try(
            submit: ContextCacheEntryChangeRequest.creationRequest(
              ContextCacheEntry(
                key: key, parentKey: parentKey, segmentBytes: Int64(sliceBytes),
                snapshotBytes: key == lastKey ? Int64(checkpointBytes) : 0, lastAccess: now,
                lastRestore: 0)))
        }
        parentKey = key
      }
    }
  }

  func restore(store: DynamicGraph.Store, context: Context) {
    guard let resumedKey = context.keys.last else { return }
    workspace.performChanges([ContextCacheEntry.self]) { transactionContext in
      // Past the newest use in the store, so recency keeps its order if the clock goes back.
      let latest =
        workspace.fetch(for: ContextCacheEntry.self).all(
          limit: .limit(1), orderBy: [ContextCacheEntry.lastAccess.descending]
        ).first?.lastAccess ?? 0
      let now = max(Int64(Date().timeIntervalSince1970 * 1_000), latest + 1)
      let entries = Dictionary(
        workspace.fetch(for: ContextCacheEntry.self).where(ContextCacheEntry.key.in(context.keys))
          .map { ($0.key, $0) }, uniquingKeysWith: { $1 })
      var parentKey = context.parentKey
      for key in context.keys {
        if let entry = entries[key],
          let request = ContextCacheEntryChangeRequest.changeRequest(entry)
        {
          request.lastAccess = now
          if key == resumedKey {
            request.snapshotBytes = Int64(checkpointBytes)
            request.lastRestore = now
          }
          transactionContext.try(submit: request)
        } else {
          // The previous save may have stopped between the tensor and eviction record commits.
          transactionContext.try(
            submit: ContextCacheEntryChangeRequest.creationRequest(
              ContextCacheEntry(
                key: key, parentKey: parentKey, segmentBytes: Int64(sliceBytes),
                snapshotBytes: key == resumedKey ? Int64(checkpointBytes) : 0, lastAccess: now,
                lastRestore: key == resumedKey ? now : 0)))
        }
        parentKey = key
      }
    }
  }

  func joined() {
    // Dflat's writer turned on WAL, which this turns off again.
    workspace.shutdown(flags: .truncate, completion: nil)
  }
}
