import Domain
import Ingest
import Journal
import Tools

/// The most lines a second of one kind (`CallersKind`) that the calls with a key or a token which vigil knows have written: an
/// app's key is in every copy of the app, so whoever has one makes as many calls as `callsPerProjectPerSecond` lets through. At
/// this bound, all day, a kind writes 432,000 lines: 170 MB of `ingest: stored`, whose line is some 400 bytes, where a line for
/// each of those calls would be 7 GB, and 1.8 GB of a line as long as `longLineBytes` (Journal), which none of them is known to
/// be. A small project has fewer calls of a kind in a second, so each has a line of its own.
let linesOfAKindPerSecond = 5

/// A line that a call from outside has written. Past the lines a second of its kind the calls are counted, and one line stands
/// for several.
protocol CallersLine: JournalEvent, Sendable {
  /// Has this line stand for the calls of `earlier` too, one of its kind that was not written: it counts their calls and adds
  /// up what both count, and else keeps its own words, the newest's.
  mutating func takeIn(_ earlier: Self)
}

/// How many calls two lines stand for together: one that does not say how many stands for one.
func together(_ some: Int?, _ others: Int?) -> Int { (some ?? 1) + (others ?? 1) }

/// The lines of one type that share a bound. No text that a caller chooses is in one, so whoever likes makes no kind more:
/// vigil's own routes, its projects and its tokens bound how many there are.
enum CallersKind: Hashable {
  // of callers that may be anybody, or that did not send a body whole

  /// A batch sent to `oldFormatPath`.
  case oldFormat
  case body(BodyNotRead.Message)
  case gaveWay(BodyShare)
  case noRoom(BodyShare)
  /// `path` is one of vigil's own, nil of what is none of them, and `project` the one the caller's key is of, never one
  /// that the request names. None hides the refusal of another route, nor a 403 that names another project. A 401 names
  /// nobody, so on one route a stranger's may stand for a release step's or another app's.
  case strangersRefusal(Refused.Message, status: Int, path: String?, project: String?)
  /// Each way in which the proxy did not name a call's address.
  case addressNotNamed(CallersAddressNotNamed.Fault)

  // of callers whose key or token vigil knows

  /// What was stored or answered for a project that there is.
  case ofProject(String)
  /// `path` and `project` are as a stranger's.
  case refusal(Refused.Message, status: Int, path: String?, project: String?, token: String?)
  /// `isOfACount` where the call was answered, and its count alone was not written.
  case failure(path: String?, project: String?, token: String?, isOfACount: Bool)
  case tool(ToolName, outcome: String, token: String)

  var linesPerSecond: Int {
    switch self {
    case .oldFormat, .body, .gaveWay, .noRoom, .strangersRefusal, .addressNotNamed: 1
    case .ofProject, .refusal, .failure, .tool: linesOfAKindPerSecond
    }
  }
}

/// The one way by which a call from outside has a line written: so many a second of a kind, as journald drops every line of the
/// unit, the server's own verdicts among them, past its rate, and deletes the oldest lines of every program for the newest. A
/// line of the server's own goes by `journal(_:)` and is never held back here. `Routes` owns the one value.
actor CallersLines {
  private struct Key: Hashable {
    var type: ObjectIdentifier
    var kind: CallersKind
  }

  private let clock: @Sendable () -> Timestamp
  // lookup: a kind's lines of the current second, found by the kind
  private var windows: [Key: RateWindow] = [:]
  /// What waits to be said, one line for all the calls of a kind, in the order in which the kinds began to wait.
  private var waiting: [(key: Key, line: any CallersLine)] = []

  init(clock: @escaping @Sendable () -> Timestamp) {
    self.clock = clock
  }

  /// Writes `line`, which then stands for the calls of its kind that wait too, or has it wait with them.
  func say<Line: CallersLine>(_ line: Line, of kind: CallersKind) {
    let key = Key(type: ObjectIdentifier(Line.self), kind: kind)
    let place = waiting.firstIndex { $0.key == key }
    var line = line
    if let place {
      guard let earlier = waiting[place].line as? Line else {
        fatalError("a line that waits as a \(Line.self) is of another type")
      }
      line.takeIn(earlier)
    }
    if admits(key, at: second) {
      if let place { waiting.remove(at: place) }
      journal(line)
    } else if let place {
      waiting[place].line = line
    } else {
      waiting.append((key, line))
    }
  }

  /// Says what waits once its second has passed, until its task is cancelled.
  func keepSaying() async {
    while !Task.isCancelled {
      // a stop ends the wait, and then the loop: `sayAll` says the rest
      try? await Task.sleep(for: .seconds(1))
      let now = second
      let due = waiting.filter { windows[$0.key]?.second != now }
      waiting.removeAll { windows[$0.key]?.second != now }
      for (key, line) in due {
        // it is one of the lines of the second in which it is written
        _ = admits(key, at: now)
        journal(line)
      }
    }
  }

  /// Says all that waits, as the server stops.
  func sayAll() {
    for (_, line) in waiting { journal(line) }
    waiting = []
  }

  private var second: Int64 { clock().rawValue / 1_000_000 }

  private func admits(_ key: Key, at second: Int64) -> Bool {
    var window = windows[key] ?? RateWindow(second: second)
    defer { windows[key] = window }
    return window.admit(at: second, limit: key.kind.linesPerSecond) == .admitted
  }
}
