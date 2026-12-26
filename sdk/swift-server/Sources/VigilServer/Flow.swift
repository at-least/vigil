import VigilServerWire

/// A piece of a user's business, or a job, whose every run vigil counts by how it ended: declared once, as an enum with no
/// case, and run by `Vigil.flow`.
///
/// ```swift
/// enum LinkPhone: Flow {
///   static let name = "link_phone"
///   static let rule = FlowRule<Self>(faults: [.codeUsed])
///   enum Result: String, Word { case linked, mergeOffered = "merge_offered" }
///   enum Refusal: String, Word { case codeWrong = "code_wrong", codeUsed = "code_used", throttled }
///   enum Failure: String, Word { case database }
/// }
/// ```
public protocol Flow: Sendable {
  /// The kinds of a run that ended well. A flow whose `ok` has none leaves this out and ends by `.ok(value)`.
  associatedtype Result: Word = NoWord
  /// The rules that say no to who asked. A flow that never does leaves this out, and `.refused` then does not compile.
  associatedtype Refusal: Word = Never
  /// What the server, or a service it needs, could not do. An error with no word of its own needs none here.
  associatedtype Failure: Word = Never
  /// The kinds of the flow that are counted apart, as a way to sign in is: given at the call.
  associatedtype Part: Word = Never

  /// What the flow is counted under: a fixed word, the same as long as it is the same business.
  static var name: String { get }
  /// What of the flow's runs is a problem, and what an error thrown out of one means: `FlowRule<Self>()` where every default
  /// of it holds.
  static var rule: FlowRule<Self> { get }
}

/// What a server's code says of a flow of its own, each by a label of one call, so that a wrong label or type does not build:
/// as members of the flow that have defaults, Swift would take a misspelt one for another member and leave the default.
public struct FlowRule<F: Flow>: Sendable {
  let faults: [F.Refusal]
  let repeatedAfter: Int
  let longestSilence: Duration?
  let followedBy: [Followed<F>]
  let thrown: @Sendable (any Error) -> Thrown<F>?

  /// - Parameters:
  ///   - faults: The refusals that are a fault of the server's at their first time, as a code that was used before it was
  ///     sent. None unless given.
  ///   - repeatedAfter: How often one caller is refused with one word, in a few minutes, until that is a problem.
  ///   - longestSilence: How long the flow may go without an `ok` until that is a problem: nil, which is so unless given,
  ///     where silence is none.
  ///   - followedBy: The flows that an `ok` of this one is followed by, of the same subject. None unless given.
  ///   - thrown: The end that an error thrown out of a run stands for, as a refusal that a helper throws: nil, which is so of
  ///     each unless given, where it is a failure with no word, told by the error's type.
  public init(
    faults: [F.Refusal] = [], repeatedAfter: Int = 5, longestSilence: Duration? = nil,
    followedBy: [Followed<F>] = [],
    thrown: @escaping @Sendable (any Error) -> Thrown<F>? = { _ in nil }
  ) {
    self.faults = faults
    self.repeatedAfter = repeatedAfter
    self.longestSilence = longestSilence
    self.followedBy = followedBy
    self.thrown = thrown
  }
}

/// A word that vigil counts by, of an enum of the server's code: `enum Refusal: String, Word { case throttled }`. As it is a
/// case, and never a text made at run time, a flow has as many as its code writes.
public protocol Word: Sendable {
  var word: String { get }
}

extension Word where Self: RawRepresentable, RawValue == String {
  public var word: String { rawValue }
}

/// The words of an end that a flow never has.
extension Never: Word {
  public var word: String { switch self {} }
}

/// The word of an `ok` that has no kinds: nothing is sent for it.
public enum NoWord: Word {
  case none
  public var word: String { "" }
}

/// How a run of a flow ended, with what its caller gets back. `detail` is a short text of no enum (a country, another
/// service's code), which stands on the run alone and is counted by nothing; `subject` is what the run was about, as an
/// order's number, by which one flow is joined to another. Neither is a person's data.
public enum Ended<F: Flow, Value> {
  /// Who asked got what they asked for.
  case ok(F.Result, Value, detail: String? = nil, subject: String? = nil)
  /// A rule said no.
  case refused(F.Refusal, Value, detail: String? = nil, subject: String? = nil)
  /// The server, or a service it needs, could not.
  case failed(F.Failure, Value, detail: String? = nil, subject: String? = nil)
}

extension Ended: Sendable where Value: Sendable {}

extension Ended where F.Result == NoWord {
  public static func ok(_ value: Value, detail: String? = nil, subject: String? = nil) -> Self {
    .ok(.none, value, detail: detail, subject: subject)
  }
}

/// The end that a thrown error stands for, with a `detail` and a `subject` as `Ended` has them.
public enum Thrown<F: Flow>: Sendable {
  case refused(F.Refusal, detail: String? = nil, subject: String? = nil)
  case failed(F.Failure, detail: String? = nil, subject: String? = nil)
}

/// A flow that follows an `ok` of `F`: its own `ok` of the same subject, within a time.
public struct Followed<F: Flow>: Sendable {
  let flow: String
  let word: String?
  let time: Duration

  /// After an `ok` with the word `after`, or after each where that is left out, `next` ends `ok` within `within`.
  public init<Next: Flow>(by next: Next.Type, after word: F.Result? = nil, within time: Duration) {
    flow = flowName(next)
    self.word = word.flatMap(sentWord)
    self.time = time
  }
}

/// Who asked: a person refused again and again is found by it, and how many people a fault touched is counted by it. Never
/// a phone number, a mail address or a name, and no hash of one that whoever holds the hash can guess it from: an id that the
/// server or the app made up, or a keyed hash of what is neither.
///
/// An id of "" is nobody's, as of a header that a stranger left empty, or all of them would be one person. Nor is one longer than
/// any real one: it is not cut, as two ids with one beginning would be one person's too, and the first such is said on standard error.
public enum Caller: Sendable {
  /// The id that an app keeps for its install.
  case device(String)
  /// The mark that a site keeps in a browser.
  case browser(String)
  /// A keyed hash, of an account's number say.
  case hash(String)

  /// As it is sent: nil where its id names nobody, which `recorder` says of the first that is too long.
  func sent(by recorder: Recorder) -> API.Caller? {
    let (kind, id): (API.CallerKind, String) =
      switch self {
      case .device(let id): (.device, id)
      case .browser(let id): (.browser, id)
      case .hash(let id): (.hash, id)
      }
    if id.isEmpty { return nil }
    let bytes = id.utf8.count
    guard bytes <= maxNameBytes else {
      if recorder.with({ recording, _ in recording.meetLongCaller() }) {
        recorder.say(
          "a caller's id has \(bytes) bytes, of \(maxNameBytes) at most, so its run or its request is sent with no caller: give "
            + "Caller.\(kind.rawValue) the id alone, as it was made. This is said of the first such id alone"
        )
      }
      return nil
    }
    return API.Caller(kind: kind, id: id)
  }
}

// MARK: - As they are sent

/// A word as it is sent, nil of one that is "".
func sentWord(_ word: some Word) -> String? {
  let text = word.word
  return text.isEmpty ? nil : cutBytes(text, to: maxNameBytes)
}

func flowName<F: Flow>(_ flow: F.Type) -> String {
  F.name.isEmpty ? unnamedWord : cutBytes(F.name, to: maxNameBytes)
}

/// What the code says of a flow, by which vigil tells what of it is a problem.
func sentRule<F: Flow>(of flow: F.Type) -> API.FlowRule {
  let rule = F.rule
  return API.FlowRule(
    name: flowName(flow), faults: rule.faults.compactMap(sentWord),
    repeatedAfter: max(1, rule.repeatedAfter),
    longestSilenceSeconds: rule.longestSilence.map(wholeSeconds),
    followedBy: rule.followedBy.map {
      API.FollowRule(word: $0.word, flow: $0.flow, withinSeconds: wholeSeconds($0.time))
    })
}

/// Whole ones, one at the least: a part of one counts as one, as a rule's time is the longest that is no problem.
private func wholeSeconds(_ time: Duration) -> Int64 {
  max(1, time.components.seconds + (time.components.attoseconds > 0 ? 1 : 0))
}

/// How a run ended, as its row and its log line both have it.
struct FlowEnd: Equatable, Sendable {
  var outcome: API.Outcome
  var word: String?
  var detail: String?
  var subject: String?

  init<F: Flow, Value>(_ ended: Ended<F, Value>) {
    switch ended {
    case .ok(let word, _, let detail, let subject):
      self.init(.ok, sentWord(word), detail, subject)
    case .refused(let word, _, let detail, let subject):
      self.init(.refused, sentWord(word) ?? unnamedWord, detail, subject)
    case .failed(let word, _, let detail, let subject):
      self.init(.failed, sentWord(word) ?? unnamedWord, detail, subject)
    }
  }

  /// `isCancelled` says whether the run's task was: a server's stop, or a caller who left.
  init<F: Flow>(of error: any Error, in flow: F.Type, isCancelled: Bool) {
    switch F.rule.thrown(error) {
    case .refused(let word, let detail, let subject):
      self.init(.refused, sentWord(word) ?? unnamedWord, detail, subject)
    case .failed(let word, let detail, let subject):
      self.init(.failed, sentWord(word) ?? unnamedWord, detail, subject)
    case nil where isCancelled && error is CancellationError:
      self.init(.failed, cancelledWord, nil, nil)
    case nil:
      self.init(.failed, unnamedWord, typeName(of: error), nil)
    }
  }

  private init(_ outcome: API.Outcome, _ word: String?, _ detail: String?, _ subject: String?) {
    self.outcome = outcome
    self.word = word
    self.detail = detail
    self.subject = subject
  }
}

/// The word of a run whose task was cancelled and which threw for that.
let cancelledWord = "cancelled"
