import Foundation

/// Blocking work on a thread of its own, never on the shared concurrency
/// pool: the owner's halt and session-expiry tasks run there, and a guest
/// that stalls a blocking call must not be able to hold its threads.
enum OffPool {
  static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
      Thread.detachNewThread { continuation.resume(returning: work()) }
    }
  }
}
