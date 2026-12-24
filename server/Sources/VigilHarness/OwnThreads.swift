import Foundation

/// Runs `body`, and what it awaits, on threads of its own: each step has a new one. Other tests may block every thread of
/// the tasks' pool for half a minute, for which a step that waits for one comes late: here is what has to come while a time
/// of the server's runs, as that of a body that is not whole or of a write that waits for the writer. A wait in `body` is
/// `pause`, or what is made of it, as `becomesTrue`: `Task.sleep` waits for a thread of the pool.
public func onThreadsOfItsOwn<T>(_ body: () async throws -> T) async throws -> T {
  try await withTaskExecutorPreference(OwnThreads.shared) { try await body() }
}

private final class OwnThreads: TaskExecutor {
  /// The only one, as a task keeps no executor alive: what resumes a step may still be handing it over once `body` has
  /// returned, and one made for each call was gone by then.
  static let shared = OwnThreads()

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    Thread.detachNewThread { unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) }
  }
}
