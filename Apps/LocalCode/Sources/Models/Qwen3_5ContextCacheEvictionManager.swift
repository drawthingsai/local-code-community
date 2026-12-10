import Dflat
import Diffusion
import Foundation
import LLM
import NNC
import SQLiteDflat

/// Keeps Qwen 3.5's part of a project's context cache to one full context, or to 32 GiB on a Mac
/// if that is more.
///
/// A `ContextCacheEntry` records each slice, `<hash>`, one checkpoint stride long, with the slice
/// it extends. Every slice has the attention and drafter KV the slices after it need, and a
/// checkpoint of the linear-attention states, rotary offset and drafter hidden state a restore
/// resumes from. After a save, the manager evicts until the cache fits: a slice no other one
/// extends goes whole, first if it has no checkpoint and otherwise by its last save or restore, and
/// a slice others extend loses only its checkpoint, by the last restore from it.
struct Qwen3_5ContextCacheEvictionManager: ContextCacheEvictionManager {
  /// The slices a save wrote or a restore read, in order. A save writes one.
  struct Context {
    /// The slice the first one extends, or empty from the start.
    var parentKey = ""
    var keys = [String]()
  }

  let configuration: Qwen3_5ModelConfiguration
  let checkpointStride: Int
  let isMTPEnabled: Bool

  private let workspace: SQLiteWorkspace

  init(
    storePath: String, configuration: Qwen3_5ModelConfiguration, checkpointStride: Int,
    isMTPEnabled: Bool
  ) {
    self.configuration = configuration
    self.checkpointStride = checkpointStride
    self.isMTPEnabled = isMTPEnabled
    workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
  }

  /// The attention KV of one slice, and the drafter's with MTP.
  private var sliceBytes: Int {
    let attentionLayers = (0..<configuration.layers).filter {
      !configuration.isLinearAttentionLayer($0)
    }
    return checkpointStride * 2 * configuration.keyValueHeads * configuration.attentionHeadDim
      * (attentionLayers.count * MemoryLayout<FloatType>.size
        + (isMTPEnabled ? MemoryLayout<BFloat16>.size : 0))
  }

  /// A checkpoint: the rotary offset, each linear-attention layer's states, and the drafter's last
  /// hidden state with MTP.
  private var checkpointBytes: Int {
    let linearLayers = (0..<configuration.layers).filter {
      configuration.isLinearAttentionLayer($0)
    }
    return MemoryLayout<Int32>.size
      + linearLayers.count
      * ((configuration.linearConvKernel - 1) * configuration.linearConvDim
        * MemoryLayout<FloatType>.size
        + configuration.linearNumValueHeads * configuration.linearValueHeadDim
        * configuration.linearKeyHeadDim * MemoryLayout<Float>.size)
      + (isMTPEnabled ? configuration.hiddenSize * MemoryLayout<BFloat16>.size : 0)
  }

  /// One full context: a slice and its checkpoint every `checkpointStride` tokens up to the
  /// generator's ceiling. A Mac has the disk to keep more threads than that, so there the limit is
  /// at least 32 GiB. An iPad app on a Mac counts as a Mac.
  private var limit: Int {
    let tokenLimit =
      Qwen3_5TextGenerator.maximumContextLength / checkpointStride * (sliceBytes + checkpointBytes)
    #if os(macOS)
      let isMac = true
    #else
      let isMac = ProcessInfo.processInfo.isMacCatalystApp
    #endif
    return isMac ? max(tokenLimit, 32 * 1_024 * 1_024 * 1_024) : tokenLimit
  }

  func save(store: DynamicGraph.Store, context: Context) {
    guard let lastKey = context.keys.last else { return }
    // Qwen 3.5's other slices, which eviction may take. Its keys are the bare hash.
    var entries = [String: ContextCacheEntry]()
    for entry in workspace.fetch(for: ContextCacheEntry.self).where(
      ContextCacheEntry.key.notIn(context.keys))
    where !entry.key.contains("/") {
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
          store.remove("\(key)/kv/\(layer)/k")
          store.remove("\(key)/kv/\(layer)/v")
        }
        store.remove("\(key)/draft/k")
        store.remove("\(key)/draft/v")
      }
      for key in removedKeys.union(thinnedKeys) {
        store.remove("\(key)/rope_delta")
        for layer in 0..<configuration.layers {
          store.remove("\(key)/linear/\(layer)/conv")
          store.remove("\(key)/linear/\(layer)/recurrent")
        }
        store.remove("\(key)/draft/last_hidden")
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
          // A slice from before entries were kept, which has its checkpoint like every other.
          transactionContext.try(
            submit: ContextCacheEntryChangeRequest.creationRequest(
              ContextCacheEntry(
                key: key, parentKey: parentKey, segmentBytes: Int64(sliceBytes),
                snapshotBytes: Int64(checkpointBytes), lastAccess: now,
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
