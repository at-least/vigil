import Domain
import Ingest

/// The bound that a refused call was past: every call's of the project with its keys of one kind, one address's part of them, or
/// that same part of the callers together whose address the proxy did not name.
enum CallsBound {
  case project
  case address
  case notNamed

  var callsPerSecond: Int {
    switch self {
    case .project: callsPerProjectPerSecond
    case .address, .notNamed: callsPerAddressPerSecond
    }
  }

  var wordsToTheCaller: String {
    switch self {
    case .project: "past \(callsPerSecond) calls a second with this project's keys of this kind"
    case .address:
      "past \(callsPerSecond) calls a second from one address, its part of what this project's app keys may make"
    case .notNamed:
      "past \(callsPerSecond) calls a second from all callers together whose address the proxy in front of vigil did not name, who share "
        + "the part that one address has of what this project's app keys may make"
    }
  }

  var wordsInTheJournal: String {
    switch self {
    case .project: "past the requests a second; this second's further refusals are not logged"
    case .address:
      "past the part of the requests a second that one address has; the project's other callers are taken; this "
        + "second's further refusals of an address's calls are not logged"
    case .notNamed:
      "past the part of the requests a second that one address has, which all callers share whose address the proxy in front did not "
        + "name: the lines `ingest: caller's address not named` say what was wrong and the fix; this second's further refusals of "
        + "such calls are not logged"
    }
  }
}

/// The rate limit `serve` owns, which reads its clock itself as a call has its turn: a call may wait for its project's row while the
/// second in which it came passes, and counted in that second it would take the place of the calls of the one that runs.
/// `Routes` owns the one value.
actor IngestLimiter {
  private let clock: @Sendable () -> Timestamp
  private(set) var calls = CallsASecond()

  init(clock: @escaping @Sendable () -> Timestamp) {
    self.clock = clock
  }

  /// Admits a call that is made now, as `CallsASecond.admit` does.
  func admit(_ caller: CallsASecond.Caller, from address: CallersAddress?)
    -> CallsASecond.Admission
  {
    calls.admit(caller, from: address, at: second)
  }

  /// Lets go of what each second held once it has passed, until its task is cancelled: with no call after it the last addresses
  /// would else stay.
  func keepForgetting() async {
    while !Task.isCancelled {
      // a stop ends the wait, and then the loop
      try? await Task.sleep(for: .seconds(1))
      calls.forget(allBut: second)
    }
  }

  private var second: Int64 { clock().rawValue / 1_000_000 }
}

/// One window per project and kind of key, of the second that runs. Apart, so a flood sent with the app key any app
/// binary holds shuts out no server of the project.
struct CallsASecond {
  struct Caller: Hashable {
    var project: ProjectID
    var kind: IngestKeyKind
  }

  enum Admission: Equatable {
    case admitted
    /// `isFirst` of the first call that this bound refused in its second, which the journal names.
    case refused(past: CallsBound, isFirst: Bool)
  }

  /// The calls of one caller in one second.
  private struct Window {
    var calls: RateWindow
    /// The calls admitted from each address. Only an admitted call has its address held, so they are no more than
    /// `callsPerProjectPerSecond`.
    // lookup: an address's calls, found by the address
    var ofAddresses: [CallersAddress: Int] = [:]
    var hasRefusedAnAddress = false
    var hasRefusedOneNotNamed = false

    init(second: Int64) { calls = RateWindow(second: second) }
  }

  // lookup: a caller's window, found by its project and key's kind
  private var windows: [Caller: Window] = [:]

  /// Admits a call made in `second`, by its address's part first, so that one past it takes nothing of the project's. `address` is
  /// nil of a call that is counted by project alone.
  ///
  /// Any other second than the window's begins it anew, an earlier one too, as after a clock that was set back.
  mutating func admit(_ caller: Caller, from address: CallersAddress?, at second: Int64)
    -> Admission
  {
    var window = windows[caller] ?? Window(second: second)
    if window.calls.second != second { window = Window(second: second) }
    defer { windows[caller] = window }
    if let address, window.ofAddresses[address, default: 0] >= callsPerAddressPerSecond {
      if address == .notNamed {
        defer { window.hasRefusedOneNotNamed = true }
        return .refused(past: .notNamed, isFirst: !window.hasRefusedOneNotNamed)
      }
      defer { window.hasRefusedAnAddress = true }
      return .refused(past: .address, isFirst: !window.hasRefusedAnAddress)
    }
    switch window.calls.admit(at: second, limit: callsPerProjectPerSecond) {
    case .admitted:
      if let address { window.ofAddresses[address, default: 0] += 1 }
      return .admitted
    case .refusedFirst: return .refused(past: .project, isFirst: true)
    case .refused: return .refused(past: .project, isFirst: false)
    }
  }

  mutating func forget(allBut second: Int64) {
    windows = windows.filter { $0.value.calls.second == second }
  }

  /// How many addresses are held, of all callers.
  var addressesHeld: Int { windows.values.map(\.ofAddresses.count).reduce(0, +) }
}
