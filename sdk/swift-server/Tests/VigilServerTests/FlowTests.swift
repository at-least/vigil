import Foundation
import Logging
import Synchronization
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// A flow with a word for each end, and all that its rule can say.
private enum LinkPhone: Flow {
  static let name = "link_phone"
  static let rule = FlowRule<Self>(
    faults: [.codeUsed], repeatedAfter: 3, longestSilence: .milliseconds(1_500),
    followedBy: [
      Followed(by: Welcome.self, after: .linked, within: .seconds(600)),
      Followed(by: Sweep.self, within: .seconds(5)),
    ],
    thrown: { error in
      switch error {
      case let error as Throttled: .refused(.throttled, detail: "after \(error.tries)")
      case is NoDatabase: .failed(.database, subject: "row 9")
      default: nil
      }
    })
  enum Part: String, Word { case sms, call }
  enum Result: String, Word {
    case linked
    case mergeOffered = "merge_offered"
  }
  enum Refusal: String, Word {
    case codeWrong = "code_wrong"
    case codeUsed = "code_used"
    case throttled
  }
  enum Failure: String, Word { case database }
}

/// A flow whose `ok` has no kinds and that nothing refuses.
private enum Sweep: Flow {
  static let name = "sweep"
  static let rule = FlowRule<Self>()
}

private enum Welcome: Flow {
  static let name = "welcome"
  static let rule = FlowRule<Self>()
}

private struct Throttled: Error { var tries: Int }
private struct NoDatabase: Error {}
private struct Unforeseen: Error, CustomStringConvertible {
  var description: String { "of a person's own words" }
}

/// A line as `Lines` heard it: its level, its text and its metadata, sorted by key.
private struct Line: Equatable {
  var level: Logger.Level
  var said: String
}

/// What a logger was told.
private final class Lines: Sendable {
  private let heard = Mutex<[Line]>([])
  var all: [Line] { heard.withLock { $0 } }
  func hear(_ line: Line) { heard.withLock { $0.append(line) } }
}

private struct Listening: LogHandler {
  let lines: Lines
  var logLevel: Logger.Level = .trace
  var metadata: Logger.Metadata = [:]
  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    let pairs = (event.metadata ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    lines.hear(
      Line(
        level: event.level,
        said: ([event.message.description] + pairs).joined(separator: " ")))
  }
}

/// A server that runs flows, on a clock that the test alone moves, whose logger writes to the server's log and to vigil.
private struct Server {
  let clock = Clock()
  let lines = Lines()
  let said = Said()
  let recorder: Recorder
  let vigil: Vigil
  let logger: Logger

  init(queueLimit: Int = maxQueueBytes, sendsNothing: Bool = false) {
    let recorder = makeRecorder(clock: clock, queueLimit: queueLimit, said)
    let lines = lines
    self.recorder = recorder
    vigil = sendsNothing ? .sendingNothing : Vigil(recorder: recorder)
    logger = Logger(label: "shop") { _ in
      MultiplexLogHandler([Listening(lines: lines), VigilLogHandler(recorder: recorder)])
    }
  }

  func pass(_ milliseconds: Int64) { clock.advance(by: .milliseconds(milliseconds)) }

  /// A run that ends by `body`, as its row says it: nil where no row was written.
  func link(_ body: () async throws -> Ended<LinkPhone, Int>) async throws -> String? {
    _ = try? await vigil.flow(LinkPhone.self, by: nil, logger: logger, body)
    return recorder.sent().operations.first.map(end)
  }
}

/// How a run's row says that it ended.
private func end(_ row: API.ServerOperation) -> String {
  [row.outcome.rawValue, row.word, row.detail, row.subject].map { $0 ?? "-" }
    .joined(separator: " | ")
}

/// A row's metadata as the flow's log line has to say it.
private func line(of row: API.ServerOperation) -> Line {
  let pairs: [(String, String?)] = [
    ("caller", row.caller.map { "\($0.kind.rawValue):\($0.id)" }), ("detail", row.detail),
    ("flow", row.name), ("milliseconds", "\(row.durationMicroseconds / 1_000)"),
    ("outcome", row.outcome.rawValue), ("part", row.part), ("subject", row.subject),
    ("word", row.word),
  ]
  let said = pairs.compactMap { key, value in value.map { "\(key)=\($0)" } }
  return Line(
    level: row.outcome == .failed ? .error : .info,
    said: (["flow ended"] + said).joined(separator: " "))
}

extension [API.ServerSent] {
  fileprivate var rules: [API.FlowRule] {
    compactMap { if case .flow(let rule) = $0 { rule } else { nil } }
  }
}

@Test func aFlowThatReturnsEndsByTheWordItReturned() async throws {
  let server = Server()
  #expect(try await server.link { .ok(.mergeOffered, 1) } == "ok | merge_offered | - | -")
  #expect(try await server.link { .refused(.codeWrong, 2) } == "refused | code_wrong | - | -")
  #expect(try await server.link { .failed(.database, 3) } == "failed | database | - | -")
}

@Test func whatAFlowReturnsGoesToItsCaller() async throws {
  let server = Server()
  let ends: [Ended<LinkPhone, Int>] = [
    .ok(.linked, 1), .refused(.codeWrong, 2), .failed(.database, 3),
  ]
  var answers: [Int] = []
  for ended in ends {
    answers.append(
      await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) { ended })
  }
  #expect(answers == [1, 2, 3])
}

@Test func aFlowThatThrowsEndsByTheErrorsWord() async throws {
  let server = Server()
  #expect(
    try await server.link { throw Throttled(tries: 4) } == "refused | throttled | after 4 | -")
  #expect(try await server.link { throw NoDatabase() } == "failed | database | - | row 9")
}

/// Its type alone is told: its words may be a person's.
@Test func anErrorWithNoWordIsAFailureToldByItsType() async throws {
  let server = Server()
  #expect(try await server.link { throw Unforeseen() } == "failed | unnamed | Unforeseen | -")
  #expect(!server.lines.all.contains { $0.said.contains("person") })
}

@Test func anErrorIsThrownOnAsItCame() async {
  let server = Server()
  let thrown = await #expect(throws: Throttled.self) {
    try await server.vigil.flow(Sweep.self, by: nil, logger: server.logger) {
      () async throws -> Ended<Sweep, Int> in throw Throttled(tries: 6)
    }
  }
  #expect(thrown?.tries == 6)
}

@Test func aCancelledTasksFlowEndsCancelled() async throws {
  let server = Server()
  let cancelled = Task {
    unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
    return try await server.link {
      try Task.checkCancellation()
      return .ok(.linked, 1)
    }
  }
  #expect(try await cancelled.value == "failed | cancelled | - | -")
  // a cancelled task's other error is what went wrong, and one that no cancellation caused is an error like any other
  let failed = Task {
    unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
    return try await server.link { throw Unforeseen() }
  }
  #expect(try await failed.value == "failed | unnamed | Unforeseen | -")
  let uncancelled = try await server.link { throw CancellationError() }
  #expect(uncancelled == "failed | unnamed | CancellationError | -")
}

@Test func aFlowWithNoWordsForItsOkWritesNone() async throws {
  let server = Server()
  let swept = await server.vigil.flow(Sweep.self, by: nil, logger: server.logger) { .ok(12) }
  #expect(swept == 12)
  let sent = server.recorder.sent()
  #expect(sent.operations.map(end) == ["ok | - | - | -"])
  #expect(
    server.lines.all == [
      Line(level: .info, said: "flow ended flow=sweep milliseconds=0 outcome=ok")
    ])
  #expect(
    sent.rules == [
      API.FlowRule(
        name: "sweep", faults: [], repeatedAfter: 5, longestSilenceSeconds: nil,
        followedBy: [])
    ])
}

/// A word of a flow's own type may be any text: it is cut to the bound that ingest keeps, and one of no text has the name of none.
@Test func whatAFlowIsCalledIsSentWithinItsBounds() async throws {
  struct Given: Word { var word: String }
  enum Loose: Flow {
    static let name = String(repeating: "n", count: maxNameBytes * 2)
    static let rule = FlowRule<Self>(repeatedAfter: 0, longestSilence: .zero)
    typealias Refusal = Given
    typealias Part = Given
  }
  let server = Server()
  let long = Given(word: String(repeating: "w", count: maxNameBytes * 2))
  await server.vigil.flow(Loose.self, part: long, by: nil, logger: server.logger) {
    .refused(long, ())
  }
  await server.vigil.flow(Loose.self, by: nil, logger: server.logger) {
    .refused(Given(word: ""), ())
  }
  let sent = server.recorder.sent()
  let (first, last) = try (#require(sent.operations.first), #require(sent.operations.last))
  let sizes = [first.name, first.part, first.word].map { $0?.utf8.count }
  #expect(sizes == [maxNameBytes, maxNameBytes, maxNameBytes])
  #expect(last.word == "unnamed")
  let rule = try #require(sent.rules.first)
  #expect(rule.name == first.name)
  #expect(rule.repeatedAfter == 1)
  #expect(rule.longestSilenceSeconds == 1)
}

/// As a database's transaction calls what it is given: the flow's end is the transaction's value.
private func transaction<Value: Sendable>(
  _ body: @Sendable () async throws -> Value
) async throws -> Value {
  try await body()
}

@Test func aFlowEndsThroughAnInnerClosure() async throws {
  let server = Server()
  let refused = try await server.link {
    try await transaction { .refused(.codeUsed, 1, subject: "order 7") }
  }
  #expect(refused == "refused | code_used | - | order 7")
  let thrown = try await server.link { try await transaction { throw Throttled(tries: 1) } }
  #expect(thrown == "refused | throttled | after 1 | -")
}

/// An actor's own state, of no Sendable type, is the body's to change and to answer with.
private actor Desk {
  final class Drawer { var linked = 0 }
  private let drawer = Drawer()

  func link(on server: Server) async throws -> Int {
    let drawer = try await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) {
      drawer.linked += 1
      if drawer.linked > 1 { throw Throttled(tries: drawer.linked) }
      return .ok(.linked, drawer)
    }
    return drawer.linked
  }
}

@Test func aFlowRunsInTheActorThatCallsIt() async throws {
  let server = Server()
  let desk = Desk()
  #expect(try await desk.link(on: server) == 1)
  await #expect(throws: Throttled.self) { try await desk.link(on: server) }
  #expect(
    server.recorder.sent().operations.map(end)
      == ["ok | linked | - | -", "refused | throttled | after 2 | -"])
}

@Test func aFlowsRowAndItsLogLineSayTheSame() async throws {
  let server = Server()
  let long = String(repeating: "x", count: maxNameBytes * 2)
  func run(_ body: () async throws -> Ended<LinkPhone, Int>) async {
    _ = try? await server.vigil.flow(
      LinkPhone.self, part: .sms, by: .device("d-1"), detail: "TW", subject: "order 7",
      logger: server.logger
    ) {
      server.pass(12)
      return try await body()
    }
  }
  await run { .ok(.linked, 1) }
  await run { .refused(.codeWrong, 1, detail: "third try", subject: "order 8") }
  await run { throw Throttled(tries: 9) }
  await run { throw NoDatabase() }
  await run { throw Unforeseen() }
  // what is cut or masked of one is so of the other
  await run { .failed(.database, 1, detail: "asked by ann@shop.example", subject: long) }
  let rows = server.recorder.sent().operations
  #expect(server.lines.all == rows.map(line))
  #expect(
    rows.prefix(5).map(end) == [
      "ok | linked | TW | order 7", "refused | code_wrong | third try | order 8",
      "refused | throttled | after 9 | order 7", "failed | database | TW | row 9",
      "failed | unnamed | Unforeseen | order 7",
    ])
  #expect(
    server.lines.all.first
      == Line(
        level: .info,
        said: "flow ended caller=device:d-1 detail=TW flow=link_phone milliseconds=12 outcome=ok "
          + "part=sms subject=order 7 word=linked"))
  #expect(rows.last?.detail == "asked by [mail]")
  #expect(rows.last?.subject?.utf8.count == maxNameBytes)
}

/// Its row is all that vigil counts it by. As a line before an error it is sent all the same.
@Test func aFailedFlowsLogLineIsNoErrorOfItsOwn() async throws {
  let server = Server()
  try await withRequest(on: server) {
    _ = await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) {
      .failed(.database, 1)
    }
    #expect(server.recorder.sent().errors.isEmpty)
    server.logger.error("no answer to give")
  }
  let error = try #require(server.recorder.sent().errors.first)
  #expect(error.before.map(\.message) == ["flow ended"])
}

/// A request that `body` runs in.
private func withRequest(on server: Server, _ body: () async throws -> Void) async throws {
  try await VigilTracer(recorder: server.recorder).withSpan("POST /phone", ofKind: .server) { _ in
    try await body()
  }
}

@Test func aFlowIsPartOfTheRequestItRunsIn() async throws {
  let server = Server()
  try await withRequest(on: server) {
    _ = await server.vigil.flow(LinkPhone.self, by: .hash("h"), logger: server.logger) {
      await server.vigil.database("codes.take") { server.pass(4) }
      _ = await server.vigil.flow(Sweep.self, by: nil, logger: server.logger) { .ok(1) }
      return .ok(.linked, 1)
    }
  }
  let rows = server.recorder.sent().operations
  #expect(rows.map(\.name) == ["sweep", "link_phone", "POST /phone"])
  let (sweep, link, request) = try (
    #require(rows.first), #require(rows.dropFirst().first), #require(rows.last)
  )
  #expect(sweep.parentSpanID == link.spanID)
  #expect(link.parentSpanID == request.spanID)
  #expect(Set(rows.map(\.traceID)).count == 1)
  #expect(link.databaseMicroseconds == 4_000)
  #expect(request.caller == nil, "a flow's caller is not the request's")
}

@Test func aFlowsRuleGoesBeforeItsFirstRun() async throws {
  let server = Server()
  try await withRequest(on: server) {
    _ = await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) {
      // a batch that leaves while the run is under way has the rule already
      let rules = server.recorder.sent().rules
      #expect(
        rules == [
          API.FlowRule(
            name: "link_phone", faults: ["code_used"], repeatedAfter: 3, longestSilenceSeconds: 2,
            followedBy: [
              API.FollowRule(word: "linked", flow: "welcome", withinSeconds: 600),
              API.FollowRule(word: nil, flow: "sweep", withinSeconds: 5),
            ])
        ])
      return .ok(.linked, 1)
    }
  }
  _ = await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) { .ok(.linked, 1) }
  #expect(server.recorder.sent().rules.isEmpty, "it was stored")
}

@Test func aFlowsRuleGoesAgainUntilABatchThatHoldsItIsStored() async throws {
  let server = Server()
  func rulesAfterARun() async -> [String] {
    _ = await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) { .ok(.linked, 1) }
    return server.recorder.with { recording, _ in
      recording.takeBatch(.round(signOfLifeIsDue: false), at: server.clock.date)?.records.rules
        .map(\.name) ?? []
    }
  }
  #expect(await rulesAfterARun() == ["link_phone"])
  // vigil refused it
  server.recorder.with { recording, _ in
    recording.throwAwayBatch([.flow(sentRule(of: LinkPhone.self))])
  }
  #expect(await rulesAfterARun() == ["link_phone"])
  // vigil stored it
  server.recorder.with { recording, _ in recording.finishBatch() }
  #expect(await rulesAfterARun().isEmpty)
}

@Test func aRuleDroppedFromAFullQueueIsSaidAgain() async throws {
  let server = Server(queueLimit: 4_000)
  func run() async {
    _ = await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) { .ok(.linked, 1) }
  }
  await run()
  // the rule is the oldest, so the first that goes
  for _ in 0..<100 { server.recorder.request() }
  await run()
  let sent = server.recorder.sent()
  #expect(!sent.dropped.isEmpty)
  #expect(sent.rules.map(\.name) == ["link_phone"])
}

@Test func aRequestsIDIsOnAllOfItWhatBeganBeforeTheIDWasKnownToo() async throws {
  let server = Server()
  let tracer = VigilTracer(recorder: server.recorder)
  try await withRequest(on: server) {
    server.logger.error("before the id")
    tracer.withSpan("ended before", ofKind: .consumer) { _ in }
    await tracer.withSpan("begun before", ofKind: .consumer) { _ in
      _ = await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) {
        server.vigil.request(id: "req-7")
        return .ok(.linked, 1)
      }
    }
    server.logger.error("after the id")
  }
  try await withRequest(on: server) { server.logger.error("of another request") }
  let sent = server.recorder.sent()
  #expect(
    sent.operations.map { "\($0.name) \($0.requestID ?? "-")" } == [
      "ended before req-7", "link_phone req-7", "begun before req-7", "POST /phone req-7",
      "POST /phone -",
    ])
  #expect(
    sent.errors.map { "\($0.message) \($0.requestID ?? "-")" }
      == ["before the id req-7", "after the id req-7", "of another request -"])
}

/// Work inside it is no second time that its caller asked, nor is a flow whose own caller nobody gave.
@Test func aRequestsCallerIsOnItsOwnRow() async throws {
  let server = Server()
  let tracer = VigilTracer(recorder: server.recorder)
  try await withRequest(on: server) {
    server.vigil.request(by: .browser("b-1"))
    _ = await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) { .ok(.linked, 1) }
    tracer.withSpan("mail.send", ofKind: .internal) { _ in }
  }
  #expect(
    server.recorder.sent().operations.map { "\($0.name) \($0.caller?.id ?? "-")" }
      == ["link_phone -", "mail.send -", "POST /phone b-1"])
}

/// Everybody whose header came empty would else be one person, who is refused again and again.
@Test(arguments: [Caller.device, Caller.browser, Caller.hash] as [@Sendable (String) -> Caller])
func anEmptyIDIsNoCaller(_ kind: @Sendable (String) -> Caller) async throws {
  let server = Server()
  try await withRequest(on: server) {
    server.vigil.request(by: kind(""))
    _ = await server.vigil.flow(LinkPhone.self, by: kind(""), logger: server.logger) {
      .refused(.codeWrong, 1)
    }
  }
  #expect(server.recorder.sent().operations.map(\.caller) == [nil, nil])
  #expect(!server.lines.all.contains { $0.said.contains("caller") })
  #expect(server.said.all.isEmpty)
}

/// Cut, two ids with one beginning would be one person's.
@Test func anIDThatIsTooLongIsNoCallerAndIsSaidOnce() async throws {
  let server = Server()
  let most = String(repeating: "i", count: maxNameBytes)
  func run(_ id: String) async throws {
    try await withRequest(on: server) {
      server.vigil.request(by: .browser(id))
      _ = await server.vigil.flow(LinkPhone.self, by: .device(id), logger: server.logger) {
        .refused(.codeWrong, 1)
      }
    }
  }
  try await run(most)
  #expect(server.recorder.sent().operations.map { $0.caller?.id } == [most, most])
  #expect(server.said.all.isEmpty)
  for end in ["1", "2"] {
    try await run(most + end)
  }
  #expect(server.recorder.sent().operations.map(\.caller) == [nil, nil, nil, nil])
  #expect(
    server.said.all == [
      "a caller's id has 129 bytes, of 128 at most, so its run or its request is sent with no caller: give Caller.browser "
        + "the id alone, as it was made. This is said of the first such id alone"
    ])
}

private enum SweepOfOrders: Flow {
  static let name = Sweep.name
  static let rule = FlowRule<Self>(repeatedAfter: 9)
}

/// Their runs are counted as one flow's, by the rule of the first: whoever reads the server's standard error has it once.
@Test func twoFlowsOfOneNameAreSaidOnce() async throws {
  let server = Server()
  func rules() async -> [Int] {
    for _ in 0..<2 {
      await server.vigil.flow(Sweep.self, by: nil, logger: server.logger) { .ok(()) }
      await server.vigil.flow(SweepOfOrders.self, by: nil, logger: server.logger) { .ok(()) }
    }
    await server.vigil.flow(Welcome.self, by: nil, logger: server.logger) { .ok(()) }
    return server.recorder.sent().rules.filter { $0.name == "sweep" }.map(\.repeatedAfter)
  }
  #expect(await rules() == [5])
  #expect(
    server.said.all == [
      "two flows have the name \"sweep\", VigilServerTests.Sweep and VigilServerTests.SweepOfOrders, so vigil counts their "
        + "runs as one flow's, by the rule of VigilServerTests.Sweep, which ran first: give one of them a name of its own"
    ])
  // the first's rule again where it was thrown away, and never the second's
  server.recorder.with { recording, _ in
    recording.throwAwayBatch([.flow(sentRule(of: Sweep.self))])
  }
  await server.vigil.flow(SweepOfOrders.self, by: nil, logger: server.logger) { .ok(()) }
  #expect(server.recorder.sent().rules.isEmpty)
  #expect(await rules() == [5])
  #expect(server.said.all.count == 1)
}

/// Where no request runs, there is nothing to put them on.
@Test func outsideARequestItsIDAndCallerAreNobodys() async throws {
  let server = Server()
  _ = await server.vigil.flow(LinkPhone.self, by: nil, logger: server.logger) {
    server.vigil.request(id: "req-7")
    server.vigil.request(by: .browser("b-1"))
    return .ok(.linked, 1)
  }
  let row = try #require(server.recorder.sent().operations.first)
  #expect(row.requestID == nil)
  #expect(row.caller == nil)
}

@Test func aServerWithNoVigilRunsItsFlowsAndWritesTheirLines() async throws {
  let server = Server(sendsNothing: true)
  let linked = await server.vigil.flow(
    LinkPhone.self, by: .device("d-1"), logger: server.logger
  ) { .refused(.codeWrong, 5) }
  #expect(linked == 5)
  #expect(
    server.lines.all.map(\.said).map { $0.replacing(/milliseconds=\d+/, with: "milliseconds=…") }
      == [
        "flow ended caller=device:d-1 flow=link_phone milliseconds=… outcome=refused word=code_wrong"
      ])
  #expect(Vigil.sendingNothing.recorder.sent().isEmpty)
}
