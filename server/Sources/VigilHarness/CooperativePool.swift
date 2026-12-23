import Synchronization

/// On the cooperative pool, whose stack the server demangles on; a body that never returns keeps its thread until the
/// test process exits.
public func onCooperativePool<T: Sendable>(
  within limit: Duration, _ body: @escaping @Sendable () -> T
)
  async
  -> T?
{
  let answered = Mutex(false)
  return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
    let answer = { @Sendable (value: T?) in
      if answered.withLock({ first in
        defer { first = true }
        return !first
      }) {
        continuation.resume(returning: value)
      }
    }
    Task.detached { answer(body()) }
    Task.detached {
      try? await Task.sleep(for: limit)
      answer(nil)
    }
  }
}
