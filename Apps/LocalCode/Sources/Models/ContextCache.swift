import CryptoKit
import Foundation
import NNC
import ProjectHistoryManager

public protocol ContextCache {

}

struct ContextCachePrefixHasher {
  private let modelFileName: String?
  private var sha256 = SHA256()
  private(set) var hashedTokenCount = 0
  private var nextEmbeddingSpan = 0

  init(modelFilePath: String) {
    modelFileName = URL(fileURLWithPath: modelFilePath).lastPathComponent
  }

  static func hash(tokens: [Int32], embeddingSpans: [EmbedSpan] = []) -> Data {
    var hasher = ContextCachePrefixHasher(modelFileName: nil)
    return hasher.hash(tokens: tokens, to: tokens.count, embeddingSpans: embeddingSpans)
  }

  private init(modelFileName: String?) {
    self.modelFileName = modelFileName
  }

  mutating func hash(tokens: [Int32], to tokenCount: Int, embeddingSpans: [EmbedSpan] = [])
    -> Data
  {
    precondition(tokenCount >= hashedTokenCount && tokenCount <= tokens.count)
    if hashedTokenCount == 0, let modelFileName {
      sha256.update(data: Data(modelFileName.utf8))
    }
    var data = Data()
    data.reserveCapacity((tokenCount - hashedTokenCount) * MemoryLayout<Int32>.size)
    for position in hashedTokenCount..<tokenCount {
      if nextEmbeddingSpan < embeddingSpans.count,
        embeddingSpans[nextEmbeddingSpan].start == position
      {
        let span = embeddingSpans[nextEmbeddingSpan]
        data.append(span.kind.rawValue)
        data.append(contentsOf: span.digest)
        nextEmbeddingSpan += 1
      }
      var littleEndianToken = tokens[position].littleEndian
      withUnsafeBytes(of: &littleEndianToken) { bytes in
        data.append(contentsOf: bytes)
      }
    }
    sha256.update(data: data)
    hashedTokenCount = tokenCount
    let finalized = sha256
    return Data(finalized.finalize())
  }

  mutating func hash(tokens: [Int32], to tokenCount: Int, embeddingSpans: [EmbedSpan] = [])
    -> String
  {
    let data: Data = hash(tokens: tokens, to: tokenCount, embeddingSpans: embeddingSpans)
    return data.map { String(format: "%02x", $0) }.joined()
  }
}

private func contextCacheStoreURL(projectPath: String) -> URL {
  URL(fileURLWithPath: projectPath, isDirectory: true)
    .appendingPathComponent(".localc", isDirectory: true)
    .appendingPathComponent("context_cache.sqlite3")
}

func contextCacheStorePath(projectPath: String?) -> String? {
  guard let projectPath else { return nil }
  let storeURL = contextCacheStoreURL(projectPath: projectPath)
  guard
    (try? FileManager.default.createDirectory(
      at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil
  else {
    return nil
  }
  return storeURL.path
}

/// The store first, then what SQLite can leave beside it when the app exits mid-write.
private func contextCacheStoreFileURLs(projectPath: String) -> [URL] {
  let storePath = contextCacheStoreURL(projectPath: projectPath).path
  return ["", "-journal", "-wal", "-shm"].map { URL(fileURLWithPath: storePath + $0) }
}

/// The bytes the project's store takes, or 0 without one.
func contextCacheStoreSize(projectPath: String) -> Int {
  contextCacheStoreFileURLs(projectPath: projectPath).reduce(0) {
    $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
  }
}

/// Removes the project's store, the threads' suspended turns in it included. Call this on the queue
/// turns run on, so that none has the store open.
func removeContextCacheStore(projectPath: String) {
  for url in contextCacheStoreFileURLs(projectPath: projectPath) {
    try? FileManager.default.removeItem(at: url)
  }
}

/// Every model keeps a thread's suspended turn under the same key.
func removeContextCacheSuspension(storePath: String, threadId: Int64) {
  guard FileManager.default.fileExists(atPath: storePath) else { return }
  DynamicGraph().openStore(storePath, flags: []) { store in
    store.remove("suspension/\(threadId)/state")
  }
}
