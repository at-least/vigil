/// What `body` answers on the cooperative pool, whose stack the server demangles on; nil where it has not returned within
/// `hangLimit`. A body that never returns keeps its thread until the test process exits.
public func onCooperativePool<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T? {
  let (answers, answer) = AsyncStream.makeStream(of: T.self)
  Task.detached {
    answer.yield(body())
    answer.finish()
  }
  let limit = Task.detached {
    try await Task.sleep(for: hangLimit)
    answer.finish()
  }
  defer { limit.cancel() }
  return await answers.first { _ in true }
}
