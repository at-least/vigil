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

/// One window per project and kind of key: the rate limit `serve` owns. Apart, so a flood sent with the app key any app
/// binary holds shuts out no server of the project.
actor IngestLimiter {
  struct Caller: Hashable {
    var project: ProjectID
    var kind: IngestKeyKind
  }

  enum Admission: Equatable {
    case admitted
    /// `isFirst` of the first call that this bound refused in its second, which the journal names.
    case refused(past: CallsBound, isFirst: Bool)
  }

  /// The calls of one caller in one second, with those stamped the second before that came after its first.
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

  /// The second that `forget` was last told of.
  private var forgotFor: Int64?

  /// Admits a call made in `second`, by its address's part first, so that one past it takes nothing of the project's. `address` is
  /// nil of a call that is counted by project alone.
  ///
  /// A call's second is read before its key is looked up, so at the turn of a second one of the second before may come after one of
  /// the next: it counts in the window that is there, as each change of the window's second would clear all counts. Any other
  /// second begins a window anew, an earlier one too, as after a clock that was set back.
  func admit(_ caller: Caller, from address: CallersAddress?, at second: Int64) -> Admission {
    let latest = windows[caller]?.calls.second ?? forgotFor
    let counted = latest == second + 1 ? second + 1 : second
    var window = windows[caller] ?? Window(second: counted)
    if window.calls.second != counted { window = Window(second: counted) }
    defer { windows[caller] = window }
    if let address, window.ofAddresses[address, default: 0] >= callsPerAddressPerSecond {
      if address == .notNamed {
        defer { window.hasRefusedOneNotNamed = true }
        return .refused(past: .notNamed, isFirst: !window.hasRefusedOneNotNamed)
      }
      defer { window.hasRefusedAnAddress = true }
      return .refused(past: .address, isFirst: !window.hasRefusedAnAddress)
    }
    switch window.calls.admit(at: counted, limit: callsPerProjectPerSecond) {
    case .admitted:
      if let address { window.ofAddresses[address, default: 0] += 1 }
      return .admitted
    case .refusedFirst: return .refused(past: .project, isFirst: true)
    case .refused: return .refused(past: .project, isFirst: false)
    }
  }

  /// Lets go of what each second held once it has passed, until its task is cancelled: with no call after it the last addresses
  /// would else stay.
  func keepForgetting(clock: @Sendable () -> Timestamp) async {
    while !Task.isCancelled {
      // a stop ends the wait, and then the loop
      try? await Task.sleep(for: .seconds(1))
      forget(allBut: clock().rawValue / 1_000_000)
    }
  }

  func forget(allBut second: Int64) {
    forgotFor = second
    windows = windows.filter { $0.value.calls.second == second }
  }

  /// How many addresses are held, of all callers.
  var addressesHeld: Int { windows.values.map(\.ofAddresses.count).reduce(0, +) }
}
