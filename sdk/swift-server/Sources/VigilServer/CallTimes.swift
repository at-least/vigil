import Synchronization
import Tracing
import VigilServerWire

/// The calls that ran in one operation: the time in which any of a database ran, that in which one to another service ran and
/// none of a database, and what those of each name took. Calls side by side are no longer than the longest of them, so the
/// two times and the rest make the operation's own.
///
/// The clock is read under the lock alone, as `Recorder.with` reads it, so a time is at or after the one that came before it
/// here: read before the lock, the later of two threads' times may be the first to come, and the time between them is then
/// taken from one part and given to another. The operation begins and ends by the same readings, so its two parts are never
/// more than the whole.
final class CallTimes: Sendable {
  /// What an operation took, by its end, and what its calls took of that.
  struct Split: Equatable, Sendable {
    var whole: Duration = .zero
    var database: Duration = .zero
    var outside: Duration = .zero
    /// The `maxCallsNamed` names that took most, longest first.
    var calls: [API.CallsMade] = []
    var namesLeftOut = 0
  }

  private struct Subject: Hashable {
    var to: API.CallTarget
    var name: String
  }

  private struct Taken {
    var count = 0
    var time: Duration = .zero
  }

  private struct Running {
    var to: API.CallTarget
    var began: ContinuousClock.Instant
    var name: @Sendable () -> String
  }

  private struct State {
    var split = Split()
    /// Until when `split` has the time of the calls that run.
    var counted: ContinuousClock.Instant
    // lookup: by the call's own number
    var running: [Int: Running] = [:]
    var databaseCalls = 0
    var nextCall = 0
    // lookup: each name is found by itself, and sorted once the operation ends
    var taken: [Subject: Taken] = [:]
    var hasEnded = false

    /// Adds the time since the last change to what ran in it.
    mutating func count(until now: ContinuousClock.Instant) {
      let time = now - counted
      counted = now
      split.whole += time
      if databaseCalls > 0 {
        split.database += time
      } else if !running.isEmpty {
        split.outside += time
      }
    }

    mutating func add(_ call: Running, named name: String, until now: ContinuousClock.Instant) {
      var subject = Subject(to: call.to, name: name)
      // a name with an id in it would else hold as many as an operation makes calls
      if taken[subject] == nil, taken.count >= maxCallNamesPerOperation {
        subject.name = otherCalls
      }
      taken[subject, default: Taken()].count += 1
      taken[subject, default: Taken()].time += now - call.began
    }
  }

  private let state: Mutex<State>
  private let now: @Sendable () -> ContinuousClock.Instant

  /// An operation begins.
  init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
    self.now = now
    state = Mutex(State(counted: now()))
  }

  var hasEnded: Bool { state.withLock { $0.hasEnded } }

  /// A call began, whose `name` is asked for at the operation's end where it still runs then: its number, nil where the
  /// operation has ended.
  func begin(_ to: API.CallTarget, name: @escaping @Sendable () -> String) -> Int? {
    state.withLock { state in
      if state.hasEnded { return nil }
      let now = now()
      state.count(until: now)
      let number = state.nextCall
      state.nextCall += 1
      state.running[number] = Running(to: to, began: now, name: name)
      if to == .database { state.databaseCalls += 1 }
      return number
    }
  }

  func end(_ number: Int, named name: String) {
    // let go of outside the lock: its `name` may hold the last of what it asks
    let ended: Running? = state.withLock { state in
      guard let call = state.running[number] else { return nil }
      let now = now()
      state.count(until: now)
      state.running[number] = nil
      if call.to == .database { state.databaseCalls -= 1 }
      state.add(call, named: name, until: now)
      return call
    }
    withExtendedLifetime(ended) {}
  }

  /// The operation ended: what still runs counts up to here, and nothing that comes later.
  func close() -> Split {
    let left: [Running] = state.withLock { state in
      if state.hasEnded { return [] }
      state.count(until: now())
      state.hasEnded = true
      defer { state.running = [:] }
      return state.running.sorted { $0.key < $1.key }.map(\.value)
    }
    // outside the lock: a name is a span's to say, which has a lock of its own
    let names = left.map { $0.name() }
    return state.withLock { state in
      for (call, name) in zip(left, names) {
        // nothing counts past the end
        state.add(call, named: name, until: state.counted)
      }
      var split = state.split
      let sorted = state.taken.sorted {
        ($1.value.time, $0.key.to.rawValue, $0.key.name) < (
          $0.value.time, $1.key.to.rawValue, $1.key.name
        )
      }
      split.calls = sorted.prefix(maxCallsNamed).map { subject, taken in
        API.CallsMade(
          to: subject.to, name: subject.name, count: taken.count,
          microseconds: max(0, taken.time.wholeMicroseconds))
      }
      split.namesLeftOut = sorted.count - split.calls.count
      return split
    }
  }
}

/// A call to a database or to another service while it runs, in each operation that it is part of: the one it is made in,
/// and those around that one.
///
/// Each operation reads the clock by itself, as one reading for all would be older than what another call has told some of
/// them meanwhile. The call begins in the outermost first and ends in it last, so an operation has no more of it than the one
/// around it.
final class RunningCall: Sendable {
  /// The outermost first.
  private let operations: [(times: CallTimes, number: Int)]

  /// `name` is asked for where an operation ends before the call does.
  init(
    _ to: API.CallTarget, in place: LocalSpan?, name: @escaping @Sendable () -> String
  ) {
    operations = (place?.times ?? []).compactMap { times in
      times.begin(to, name: name).map { (times, $0) }
    }
  }

  func end(named name: String) {
    for (times, number) in operations.reversed() {
      times.end(number, named: name)
    }
  }
}

/// The name that a call is counted under: the other service's host, else the span's own name, masked. A name with a `/` or a `?` in
/// it may be the URL that was asked, with a password, a query or an id in its path, and is not sent.
func callName(_ name: String, _ attributes: SpanAttributes) -> String {
  func text(_ key: String) -> String? {
    guard case .string(let value) = attributes.get(key), !value.isEmpty else { return nil }
    return value
  }
  if let host = text("server.address") ?? text("net.peer.name") {
    return cutBytes(host, to: maxNameBytes)
  }
  let mayBeAURL = name.utf8.contains { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "?") }
  if name.isEmpty || mayBeAURL { return unnamedWord }
  return cutBytes(masked(name, first: maxNameBytes).text, to: maxNameBytes)
}

extension Vigil {
  /// Runs `body`, which sends a statement to the server's database and reads its answer, and counts its time under `name`
  /// in the request, the flow or the work that it is of: vigil then tells the time in the database from the rest, and the
  /// names that took most. It makes no row of its own. A server has one place that sends its statements, and calls this there alone.
  ///
  /// `name` says which statement it is (`orders.byAccount`) and never holds a value of one, as each name is counted apart.
  public func database<Value>(
    _ name: String, isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> Value
  ) async rethrows -> Value {
    let name = name.isEmpty ? unnamedWord : cutBytes(name, to: maxNameBytes)
    let call = RunningCall(.database, in: ServiceContext.current?.localSpan) { name }
    defer { call.end(named: name) }
    return try await body()
  }
}
