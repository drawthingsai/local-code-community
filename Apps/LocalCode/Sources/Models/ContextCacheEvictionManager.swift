import NNC

/// Keeps one model's part of a project's context cache within its budget. The model's cache calls
/// `save` or `restore` inside its own `openStore`, after its writes or reads, with what it wrote or
/// read, then `joined` once the store is closed.
protocol ContextCacheEvictionManager<Context> {
  /// What a save wrote or a restore read.
  associatedtype Context
  /// Records what a save wrote to `store`, then evicts what no longer fits.
  func save(store: DynamicGraph.Store, context: Context)
  /// Records what a restore read from `store`.
  func restore(store: DynamicGraph.Store, context: Context)
  /// Waits for the records to be written, and leaves the file on its rollback journal. A store still
  /// open on a file left in WAL would keep it there, so this comes after the store is closed.
  func joined()
}
