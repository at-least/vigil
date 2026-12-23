import Domain
import Testing

@testable import AgentAnswers

private let start = Timestamp(rawValue: 1_797_940_800_000_000)
private let app = QueriedInstance(
  service: "ios", version: "2.0", build: "212", instance: "i-1", host: nil)
private let api = QueriedInstance(
  service: "shop-api", version: "c1", build: "", instance: "p-1", host: "web-1")

private func operation(
  _ span: String, in parent: String? = nil, at milliseconds: Int64 = 0, isProblem: Bool = false,
  from: QueriedInstance = app, name: String? = nil
) -> TracedOperation {
  TracedOperation(
    from: from, spanID: span, parentSpanID: parent, name: name ?? span,
    startedAt: start.adding(milliseconds * 1_000), durationMicroseconds: 1_500,
    outcome: isProblem ? .failed : .ok, reason: isProblem ? "http 500" : nil, attributes: [],
    isProblem: isProblem)
}

private func line(
  _ message: String, at milliseconds: Int64 = 0, _ severity: Severity = .info, span: String? = nil,
  from: QueriedInstance = api
) -> QueriedLine {
  QueriedLine(
    at: start.adding(milliseconds * 1_000), from: from, severity: severity, message: message,
    attributes: [], traceID: "0a", spanID: span)
}

/// Each row as `<span> in <parent's number>`, its own number its place.
private func shape(_ operations: [TracedOperation]) -> [String] {
  tree(operations).map { row in
    switch row.parent {
    case .none: row.operation.spanID
    case .missing: "\(row.operation.spanID) in ?"
    case .operation(let number): "\(row.operation.spanID) in \(number)"
    }
  }
}

@Test func aTreeHoldsEachOperationBeforeThoseThatBeganInIt() {
  #expect(
    shape([
      operation("d", in: "b", at: 9), operation("c", in: "a", at: 5),
      operation("b", in: "a", at: 1),
      operation("a"),
    ]) == ["a", "b in 1", "d in 2", "c in 1"])
}

/// A client names an operation's parent and its own span: whatever it says, each operation is shown once.
@Test func eachOperationIsInItsTreeOnceWhateverParentsAClientNamed() {
  // a parent that never arrived
  #expect(shape([operation("b", in: "gone", at: 1), operation("a")]) == ["a", "b in ?"])
  // itself, and two in each other
  #expect(shape([operation("a", in: "a")]) == ["a in ?"])
  #expect(
    shape([operation("a", in: "b"), operation("b", in: "a", at: 1)]) == ["a in ?", "b in 1"])
  // two of one span id: what names it began in the first
  #expect(
    shape([
      operation("a"), operation("a", at: 1), operation("b", in: "a", at: 2),
    ]) == ["a", "b in 1", "a"])
  // as deep as one answer reads
  let deep = (0..<2_000).map { operation("\($0)", in: $0 == 0 ? nil : "\($0 - 1)") }
  #expect(tree(deep.reversed()).map(\.number) == Array(1...2_000))
}

@Test func aProblemIsShownWithWhatItRanInBeforeTheOthers() {
  var operations = [operation("root")] + (1...9).map { operation("ok\($0)", in: "root", at: $0) }
  operations.append(operation("late", in: "ok9", at: 20, isProblem: true))
  func shown(_ limit: Int) -> [String] {
    shownOperations(tree(operations), limit: limit).map(\.operation.spanID)
  }
  #expect(shown(4) == ["root", "ok1", "ok9", "late"])
  #expect(shown(2) == ["ok9", "late"])
  #expect(shown(11).count == 11)
  let lines = (0..<9).map { line("\($0)", at: $0) } + [line("bad", at: 9, .warn)]
  #expect(shownLines(lines, limit: 3).map(\.message) == ["0", "1", "bad"])
}

@Test func aTraceIsItsOperationsErrorsAndLinesUnderNumbersOfItsOwn() {
  let answer = TraceAnswer(
    project: "shop", id: "0a",
    trace: QueriedTrace(
      operations: [
        operation("s2", in: "s1", at: 40, isProblem: true, from: api, name: "POST /orders"),
        operation("s1", name: "checkout"),
      ],
      lines: [
        line("no stock", at: 45, .error, span: "s2"), line("tapped pay", at: -5, from: app),
      ],
      errors: [
        TracedError(
          event: ReportID(rawValue: 9), from: api, at: start.adding(45_000),
          group: GroupID(rawValue: 3), title: "no stock")
      ], hasMore: false)
  ).text
  #expect(
    answer == """
      trace project=shop id=0a; at_ms counts from 2026-12-22T11:59:59.995Z, each row's by its own instance's clock; \
      vigil event --id <event> reads an error
      releases: r release(untrusted)
      1 "2.0 (212)"
      2 "c1"
      instances: i service r instance host(untrusted)
      1 ios 1 i-1 -
      2 shop-api 2 p-1 "web-1"
      operations: n parent at_ms took outcome i name(untrusted) reason(untrusted) attributes(untrusted)
      1 - 5 1.5ms ok 1 "checkout" - -
      2 1 45 1.5ms failed 2 "POST /orders" "http 500" -
      errors: event at_ms i group title(untrusted)
      9 50 2 3 "no stock"
      lines: at_ms severity i n message(untrusted) attributes(untrusted)
      0 info 1 - "tapped pay" -
      50 error 2 2 "no stock" -
      """)
}

@Test func aTracePastItsBoundKeepsItsProblemsAndSaysWhatItCut() throws {
  let long = String(repeating: "a", count: maxFieldBytes)
  let operations =
    [operation("root", name: long)]
    + (1...400).map { operation("\($0)", in: "root", at: Int64($0), name: long) }
    + [operation("last", in: "root", at: 900, isProblem: true, name: long)]
  let lines = (0..<400).map { line(long, at: Int64($0)) } + [line("no stock", at: 901, .error)]
  let answer = TraceAnswer(
    project: "shop", id: "0a",
    trace: QueriedTrace(operations: operations, lines: lines, errors: [], hasMore: true)
  ).text
  #expect(answer.utf8.count <= maxAnswerBytes)
  #expect(
    answer.contains(
      "; the trace holds more rows than were read, those of each service that arrived first"))
  let cut = try #require(answer.firstMatch(of: /cut: ([0-9]+) of 402 operations shown/))
  #expect((2..<50).contains(Int(cut.1) ?? 0))
  // one not read may have failed
  #expect(!answer.contains("every other one ended ok"))
  #expect(answer.contains("\n402 1 900 1.5ms failed "), "the problem is the last of the tree")
  #expect(answer.contains(" of 401 lines shown, those of warn and above first"))
  #expect(answer.contains("\n901 error 2 - \"no stock\" -"), "\(answer.suffix(300))")
  #expect(!answer.contains("parent ?"))
}

@Test func aTraceWithNothingStoredSaysNoData() {
  let answer = TraceAnswer(
    project: "shop", id: "0a",
    trace: QueriedTrace(operations: [], lines: [], errors: [], hasMore: false)
  ).text
  #expect(answer.hasPrefix("trace project=shop id=0a; no data: "), "\(answer)")
  #expect(!answer.contains("\n"))
}

/// The words for what is left out hold: they say the rest ended ok only where every problem is shown.
@Test func aTraceSaysTheRestEndedOKOnlyWhereItsProblemsAreAllShown() {
  func answer(problems: Int, textBytes: Int) -> String {
    let long = String(repeating: "a", count: textBytes)
    return TraceAnswer(
      project: "shop", id: "0a",
      trace: QueriedTrace(
        operations: (0..<200).map {
          operation("\($0)", at: Int64($0), isProblem: $0 < problems, name: long)
        }, lines: [], errors: [], hasMore: false)
    ).text
  }
  #expect(answer(problems: 3, textBytes: 1).contains(": every other one ended ok"))
  let long = answer(problems: 60, textBytes: maxFieldBytes)
  #expect(long.contains(" of 200 operations shown"))
  #expect(!long.contains("ended ok"), "\(long.prefix(600))")
}

/// A client's clock, duration and texts are any: an answer of the furthest is an answer, by its bound.
@Test func aTraceOfAnyTimeDurationAndTextIsAnswered() {
  let quotes = String(repeating: "\"", count: maxFieldBytes)
  var first = operation("a", isProblem: true, name: quotes)
  first.startedAt = Timestamp(rawValue: .min)
  first.durationMicroseconds = .max
  first.attributes = [Attribute(key: quotes, value: quotes)]
  var last = operation("b", name: quotes)
  last.startedAt = Timestamp(rawValue: .max)
  last.durationMicroseconds = .max
  let from = (0..<40).map { place in
    var one = line(quotes, at: Int64(place), .error)
    one.from.instance = "i-\(place)"
    one.from.host = quotes
    one.from.version = "\(place)\(quotes)"
    return one
  }
  let answer = TraceAnswer(
    project: "shop", id: "0a",
    trace: QueriedTrace(
      operations: [first, last], lines: from,
      errors: (0..<20).map {
        TracedError(
          event: ReportID(rawValue: $0), from: app, at: start.adding(-$0), group: nil, title: quotes
        )
      }, hasMore: false)
  ).text
  #expect(answer.utf8.count <= maxAnswerBytes)
  #expect(answer.contains(" 9223372036854775.8ms failed "), "\(answer.prefix(900))")
  // the errors by their time, not as they arrived
  #expect(answer.contains("\nerrors: event at_ms i group title(untrusted)\n19 "))
}
