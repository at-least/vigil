import Dispatch

/// How long the harness waits for what must come: a program's end, serve's listening, an answer, a line of the journal. It is
/// there to end what hangs, which never ends, so far past what any honest run takes that no machine's speed meets it: the
/// whole step that runs the server's tests takes some 200 s on GitHub's Linux machine of 4 processors, and a call there has
/// waited for 34 s for a thread of the tasks' pool.
public let hangLimit: Duration = .seconds(600)

/// How often a test asks again for what a running server has yet to do.
public let pollEvery: Duration = .milliseconds(50)
/// How many times it asks before it takes what it waits for as never coming.
public let pollsBeforeGivingUp = Int(hangLimit / pollEvery)
/// How long those take, for a refusal to say.
public let waitedBeforeGivingUp = pollEvery * pollsBeforeGivingUp

/// Waits until `condition` answers true, asking `polls` times `pollEvery` apart, and answers whether it did: the caller
/// says what it waited for. Fewer `polls` are for what may well never come, and no test's result hangs on them.
public func becomesTrue(
  within polls: Int = pollsBeforeGivingUp, _ condition: () async throws -> Bool
) async throws -> Bool {
  for _ in 0..<polls {
    if try await condition() { return true }
    try await pause(for: pollEvery)
  }
  return false
}

/// Waits for `time`, as `Task.sleep` does, but for no thread of the tasks' pool: the end of that one's wait is a job of the pool,
/// behind all that others have waiting there. A task that was cancelled is told so once the time is over.
public func pause(for time: Duration) async throws {
  await withCheckedContinuation { ended in
    ends.asyncAfter(deadline: .now() + .nanoseconds(Int(time / .nanoseconds(1)))) { ended.resume() }
  }
  try Task.checkCancellation()
}

/// Has a thread of its own whenever it has work, as each serial queue does.
private let ends = DispatchQueue(label: "vigil.harness.pause")
