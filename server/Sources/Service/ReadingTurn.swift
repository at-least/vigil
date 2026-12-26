import Budget
import Domain

/// Why an upload whose file is whole had no turn to be read.
public enum NoTurn: Error, Equatable, Sendable {
  /// Vigil was told to stop while it waited.
  case stopping
  /// Its turn did not come within `atMost`.
  case waited(atMost: Duration)
}

/// How long an upload waits at the most for its turn. A proxy in front of vigil commonly gives up on an answer after some 100 s, and
/// the release step then sees a failure that says nothing: so the wait and the reading after it end before that, of which the reading
/// takes some 20 s at the most, by the steps that a file at HTTP's `symbolFileLimitBytes` has. It is longer than the worker's reading
/// of one report, half a minute at the most by `maxSteps`, so one crafted report ends no upload.
public let longestWaitToBeRead: Duration = .seconds(60)

/// The one turn to read symbol files: the worker's, for the files of a report, and an upload's, for its ids. Each holds its files
/// whole in memory with what is made of them, `maxBytes` at the most, so one of them runs at a time. They have the turn in the order
/// they asked, and each asks again for its next, so a queue of reports lets an upload in after the reading under way, and a queue of
/// uploads a report. `Service` owns the one value.
actor ReadingTurn {
  private struct Waiter {
    var number: Int
    var turn: CheckedContinuation<Void, any Error>
  }

  private var isTaken = false
  private var isStopping = false
  private var asked = 0
  private var waiters: [Waiter] = []

  /// How many wait.
  var waiting: Int { waiters.count }

  /// Runs `read` once no other's runs, and gives back the memory of what it held before the next begins: it returns nothing of
  /// what it read but what was made of it to stay. A stop ends the wait, and so does the end of the caller's task, or `atMost`.
  nonisolated func taking<Answer>(
    waiting atMost: Duration?, _ read: () async throws -> Answer
  ) async throws -> Answer {
    try await take(waiting: atMost)
    let result: Result<Answer, any Error>
    do { result = .success(try await read()) } catch { result = .failure(error) }
    giveBackFreedMemory()
    await pass()
    return try result.get()
  }

  /// Ends every wait, and lets the reading under way end.
  func stop() {
    isStopping = true
    for waiter in waiters { waiter.turn.resume(throwing: NoTurn.stopping) }
    waiters = []
  }

  private func take(waiting atMost: Duration?) async throws {
    guard isTaken else {
      isTaken = true
      return
    }
    guard !isStopping else { throw NoTurn.stopping }
    let number = asked
    asked += 1
    // both ends come as a call to this actor, which has the waiter by then
    let limit = atMost.map { atMost in
      Task {
        try await Task.sleep(for: atMost)
        end(number, NoTurn.waited(atMost: atMost))
      }
    }
    defer { limit?.cancel() }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { turn in
        waiters.append(Waiter(number: number, turn: turn))
      }
    } onCancel: {
      Task { await end(number, CancellationError()) }
    }
  }

  private func end(_ number: Int, _ why: any Error) {
    // it may have its turn by now
    guard let place = waiters.firstIndex(where: { $0.number == number }) else { return }
    waiters.remove(at: place).turn.resume(throwing: why)
  }

  /// Gives the turn to who waits longest.
  private func pass() {
    guard !waiters.isEmpty else {
      isTaken = false
      return
    }
    waiters.removeFirst().turn.resume()
  }
}
