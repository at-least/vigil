import Foundation
import Synchronization
import Testing

@testable import VigilHarness

/// Every thread of the tasks' pool is held here until what runs on threads of its own has come to its end, by more tasks than
/// there are processors, and each of its steps waits for a thread: one of the pool's never comes. In a process of its own, as
/// another test may hold a thread of this one's pool until a task that waits for one has run.
@Test func whatRunsOnThreadsOfItsOwnWaitsForNoneOfTheTasksPool() async {
  await #expect(processExitsWith: .success) {
    let blocking = Atomic(0)
    let isDone = Atomic(false)
    let threads = ProcessInfo.processInfo.activeProcessorCount
    let waited = try await withThrowingTaskGroup(of: Bool.self) { group in
      for _ in 0..<2 * threads {
        group.addTask {
          blocking.add(1, ordering: .relaxed)
          let deadline = ContinuousClock.now + hangLimit
          while !isDone.load(ordering: .relaxed), ContinuousClock.now < deadline { usleep(5_000) }
          return isDone.load(ordering: .relaxed)
        }
      }
      return try await onThreadsOfItsOwn {
        while blocking.load(ordering: .relaxed) < threads { try await pause(for: pollEvery) }
        for _ in 0..<3 { try await pause(for: pollEvery) }
        isDone.store(true, ordering: .relaxed)
        return try await group.reduce(into: []) { $0.append($1) }
      }
    }
    #expect(!waited.contains(false), "its steps came only once the tasks gave their threads up")
  }
}
