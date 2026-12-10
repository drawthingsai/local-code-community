import Dflat
import Foundation
import LLM
import NNC
import SQLiteDflat

/// Keeps Inkling 2 Mini's part of a project's context cache within its token budget, or 32 GiB
/// on a Mac if that is more.
///
/// A `ContextCacheEntry` records each slice, `<hash>/inkling2_mini`, with the slice it extends.
/// Every slice has the full-attention keys and values the slices after it need, and a checkpoint
/// slice also has the sliding windows and convolution rows a restore resumes from. After a save,
/// the manager evicts until the cache fits: a slice no other one extends goes whole, first if it
/// has no checkpoint and otherwise by its last save or restore, and a slice others extend loses
/// only its checkpoint, by the last restore from it.
struct Inkling2MiniContextCacheEvictionManager: ContextCacheEvictionManager {
  /// The slices a save wrote or a restore read, in order. The last one has the checkpoint.
  struct Context {
    /// The slice the first one extends, or empty from the start.
    var parentKey = ""
    var keys = [String]()
  }

  let configuration: Inkling2MiniConfiguration
  let checkpointStride: Int

  private let workspace: SQLiteWorkspace

  init(storePath: String, configuration: Inkling2MiniConfiguration, checkpointStride: Int) {
    self.configuration = configuration
    self.checkpointStride = checkpointStride
    workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
  }

  /// The full-attention keys and values of one slice.
  private var sliceBytes: Int {
    let fullApplications = (0..<configuration.layerApplications).filter {
      configuration.isFullAttention(application: $0)
    }
    return fullApplications.count * 2 * Inkling2MiniContextCache.checkpointStorageStride
      * configuration.keyValueDim * MemoryLayout<Float16>.size
  }

  /// A checkpoint: each sliding-window application's window, and every application's convolution
  /// rows.
  private var checkpointBytes: Int {
    let slidingApplications = (0..<configuration.layerApplications).filter {
      !configuration.isFullAttention(application: $0)
    }
    return slidingApplications.count * 2 * (configuration.slidingWindow - 1)
      * configuration.keyValueDim * MemoryLayout<Float16>.size
      + configuration.layerApplications * (configuration.convolutionKernel - 1)
      * (2 * configuration.keyValueDim * MemoryLayout<Float16>.size
        + 2 * configuration.hiddenSize * MemoryLayout<Float>.size)
      + MemoryLayout<Int32>.size
  }

  /// A slice every `checkpointStorageStride` tokens and a checkpoint every `checkpointStride` up
  /// to the generator's ceiling, at least 128K tokens. A Mac has the disk to keep more threads
  /// than that, so there the limit is at least 32 GiB. An iPad app on a Mac counts as a Mac.
  private var limit: Int {
    let length = max(128 * 1_024, Inkling2MiniTextGenerator.maximumContextLength)
    let tokenLimit =
      length / Inkling2MiniContextCache.checkpointStorageStride * sliceBytes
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
    // Inkling 2 Mini's other slices, which eviction may take.
    var entries = [String: ContextCacheEntry]()
    for entry in workspace.fetch(for: ContextCacheEntry.self).where(
      ContextCacheEntry.key.notIn(context.keys))
    where entry.key.hasSuffix("/inkling2_mini") {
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
        for application in 0..<configuration.layerApplications {
          store.remove("\(key)/keys/\(application)")
          store.remove("\(key)/values/\(application)")
        }
      }
      for key in removedKeys.union(thinnedKeys) {
        store.remove("\(key)/snapshot")
        for application in 0..<configuration.layerApplications {
          store.remove("\(key)/window/keys/\(application)")
          store.remove("\(key)/window/values/\(application)")
          for index in 0..<4 {
            store.remove("\(key)/convolution/\(application)/\(index)")
          }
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
