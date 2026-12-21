import Dflat
import Foundation
import LLM
import NNC
import SQLiteDflat

/// Keeps GLM 5.3's part of a project's context cache within 512K tokens, or 32 GiB on a Mac if
/// that is more.
///
/// A `ContextCacheEntry` records each slice, `<hash>/glm5_3`, with the slice it extends. Every
/// slice has the latent, indexer and pooled rows the slices after it need, and a checkpoint slice
/// also has the KDA states and drafter state a restore resumes from. After a save, the manager
/// evicts until the cache fits: a slice no other one extends goes whole, first if it has no
/// checkpoint and otherwise by its last save or restore, and a slice others extend loses only its
/// checkpoint, by the last restore from it.
struct GLM5_3ContextCacheEvictionManager: ContextCacheEvictionManager {
  /// The slices a save wrote or a restore read, in order. The last one has the checkpoint.
  struct Context {
    /// The slice the first one extends, or empty from the start.
    var parentKey = ""
    var keys = [String]()
  }

  let configuration: GLM5_3ModelConfiguration
  let checkpointStride: Int

  private let workspace: SQLiteWorkspace
  private let draft = GLM5_3DFlash2Configuration.glm5_3Flash

  init(storePath: String, configuration: GLM5_3ModelConfiguration, checkpointStride: Int) {
    self.configuration = configuration
    self.checkpointStride = checkpointStride
    workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
  }

  /// The latent, indexer and pooled rows of one slice.
  private var sliceBytes: Int {
    let stride = GLM5_3ContextCache.checkpointStorageStride
    let attentionLayers = (0..<configuration.layers).filter {
      !configuration.isLinearAttentionLayer($0)
    }
    return attentionLayers.count
      * (stride * (configuration.keyValueLowRank + 2 * configuration.indexerHeadDim)
        + stride / configuration.indexerPool * configuration.indexerHeadDim)
      * MemoryLayout<Float16>.size
  }

  /// A checkpoint with the drafter's state for a full block, which no checkpoint exceeds.
  private var checkpointBytes: Int {
    let linearLayers = (0..<configuration.layers).filter {
      configuration.isLinearAttentionLayer($0)
    }
    return linearLayers.count
      * ((configuration.linearConvKernel - 1) * configuration.linearConvDim
        * MemoryLayout<Float16>.size
        + configuration.linearHeads * configuration.linearHeadDim * configuration.linearHeadDim
        * MemoryLayout<Float>.size)
      + draft.layers * 2 * (draft.windowRows - 1) * draft.keyValueWidth
      * MemoryLayout<Float16>.size
      + draft.blockSize * draft.targetLayers.count * configuration.hiddenSize
      * MemoryLayout<BFloat16>.size
      + 2 * MemoryLayout<Int32>.size
  }

  /// A slice every `checkpointStorageStride` tokens and a checkpoint every `checkpointStride` up
  /// to 512K tokens. A Mac has the disk to keep more threads than that, so there the limit is at
  /// least 32 GiB. An iPad app on a Mac counts as a Mac.
  private var limit: Int {
    let length = 512 * 1_024
    let tokenLimit =
      length / GLM5_3ContextCache.checkpointStorageStride * sliceBytes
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
    // GLM 5.3's other slices, which eviction may take.
    var entries = [String: ContextCacheEntry]()
    for entry in workspace.fetch(for: ContextCacheEntry.self).where(
      ContextCacheEntry.key.notIn(context.keys))
    where entry.key.hasSuffix("/glm5_3") {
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
        for layer in 0..<configuration.layers {
          store.remove("\(key)/latent/\(layer)")
          store.remove("\(key)/indexer/\(layer)")
          store.remove("\(key)/pooled/\(layer)")
        }
      }
      for key in removedKeys.union(thinnedKeys) {
        store.remove("\(key)/snapshot")
        for layer in 0..<configuration.layers {
          store.remove("\(key)/conv/\(layer)")
          store.remove("\(key)/recurrent/\(layer)")
        }
        for layer in 0..<draft.layers {
          store.remove("\(key)/dflash2/keys/\(layer)")
          store.remove("\(key)/dflash2/values/\(layer)")
        }
        store.remove("\(key)/dflash2/targets")
        store.remove("\(key)/dflash2/history")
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
          // A slice from before entries were kept. Of its checkpoints, only the one resumed from
          // is counted.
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
