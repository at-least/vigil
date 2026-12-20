/// How often a test asks again for what a running server has yet to do.
let pollEvery: Duration = .milliseconds(50)
/// How many times it asks before it takes what it waits for as never coming.
public let pollsBeforeGivingUp = 400
/// How long those take, for a refusal to say.
public let waitedBeforeGivingUp = pollEvery * pollsBeforeGivingUp

/// Waits until `condition` answers true, asking `polls` times `pollEvery` apart, and answers whether it did: the caller
/// says what it waited for.
public func becomesTrue(
  within polls: Int = pollsBeforeGivingUp, _ condition: () async throws -> Bool
) async throws -> Bool {
  for _ in 0..<polls {
    if try await condition() { return true }
    try await Task.sleep(for: pollEvery)
  }
  return false
}
