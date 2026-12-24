import Domain
import Testing

@testable import AgentAnswers

private let start = Timestamp(rawValue: 1_797_940_800_000_000)
private let app = QueriedInstance(
  service: "ios", version: "2.0", build: "212", instance: "i-1", host: nil, counts: true)
private let api = QueriedInstance(
  service: "shop-api", version: "c1", build: "", instance: "p-1", host: "web-1", counts: true)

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
    case .ring: "\(row.operation.spanID) in ring"
    case .operation(let number): "\(row.operation.spanID) in \(number)"
    }
  }
}

/// The day of the traces here, or so many before it, that did not store everything from nine o'clock on.
private func full(daysBefore: Int64 = 0) -> ProjectDay {
  let day = start.day - daysBefore
  return ProjectDay(
    day: day, rows: 0, bytes: 0,
    problemsAloneSince: Timestamp(rawValue: (day * 24 + 9) * 3_600_000_000), countsAloneSince: nil)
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
  #expect(shape([operation("a", in: "a")]) == ["a in ring"])
  #expect(
    shape([operation("a", in: "b"), operation("b", in: "a", at: 1)]) == ["a in ring", "b in 1"])
  // one that hangs off a ring by the earliest clock is in none: it names its parent as any other
  #expect(
    shape([
      operation("hung", in: "b", at: 0), operation("under", in: "hung", at: 1),
      operation("a", in: "b", at: 5), operation("b", in: "a", at: 9),
    ]) == ["a in ring", "b in 1", "hung in 2", "under in 3"])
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
          report: ReportID(rawValue: 9), from: api, at: start.adding(45_000),
          group: GroupID(rawValue: 3), title: "no stock")
      ], hasMore: false), fullDays: []
  ).text
  #expect(
    answer == """
      trace project=shop id=0a; at_ms counts from 2026-12-22T11:59:59.995Z, each row's by its own instance's clock; \
      vigil report --id <report> reads an error
      releases: r release(untrusted)
      1 "2.0 (212)"
      2 "c1"
      instances: i service r instance host(untrusted)
      1 ios 1 i-1 -
      2 shop-api 2 p-1 "web-1"
      operations: n parent at_ms took outcome i name(untrusted) reason(untrusted) attributes(untrusted)
      1 - 5 1.5ms ok 1 "checkout" - -
      2 1 45 1.5ms failed 2 "POST /orders" "http 500" -
      errors: report at_ms i group title(untrusted)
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
    trace: QueriedTrace(operations: operations, lines: lines, errors: [], hasMore: true),
    fullDays: []
  ).text
  #expect(answer.utf8.count <= maxAnswerBytes)
  #expect(
    answer.contains(
      "; the trace holds more rows than were read, those of each service that arrived first"))
  let cut = try #require(answer.firstMatch(of: /cut: ([0-9]+) of 402 operations shown/))
  // `logs` has the lines, and no call the operations: every one of those there is room for is shown
  #expect(Int(cut.1) == 50)
  // one not read may have failed
  #expect(!answer.contains("every other one ended ok"))
  #expect(answer.contains("\n402 1 900 1.5ms failed "), "the problem is the last of the tree")
  #expect(answer.contains(" of 401 lines shown, those of warn and above first"))
  #expect(answer.contains("\n901 error 2 - \"no stock\" -"), "\(answer.suffix(300))")
  #expect(!answer.contains("parent ?"))
}

/// The lines of warn and above that an answer leaves out are counted, as those are what a reader looks for.
@Test func aTraceSaysHowManyGraveLinesItLeftOut() {
  func cut(grave: Int) -> String {
    TraceAnswer(
      project: "shop", id: "0a",
      trace: QueriedTrace(
        operations: [operation("root")],
        lines: (0..<60).map { line("\($0)", at: Int64($0), $0 < grave ? .warn : .info) },
        errors: [], hasMore: false), fullDays: []
    ).text
  }
  #expect(
    cut(grave: 57).contains(
      "cut: 50 of 60 lines shown, those of warn and above first, 7 of them among those left out: vigil logs "
    ))
  #expect(
    cut(grave: 50).contains("cut: 50 of 60 lines shown, those of warn and above first: vigil logs ")
  )
}

/// The full days from the trace's first on are named, as a phone sends an operation days after it ran, and none before it.
@Test func aParentThatIsNotStoredMayHaveComeOnAFullDay() {
  func said(_ fullDays: [ProjectDay]) -> String {
    TraceAnswer(
      project: "shop", id: "0a",
      trace: QueriedTrace(
        operations: [operation("b", in: "a", at: 1)], lines: [], errors: [], hasMore: false),
      fullDays: fullDays
    ).text
  }
  let missing =
    "parent ? is an operation not stored: still to arrive, or outside the sample and no problem, or it came "
    + "with a problem past those that vigil keeps, which is counted and not stored"
  #expect(said([]).contains(missing + "\n"))
  #expect(said([full(daysBefore: 1)]).contains(missing + "\n"))
  let onItsDay =
    ", or it arrived when the project's day was full: from 2026-12-22T09:00:00Z until 24:00 UTC"
  #expect(said([full(), full(daysBefore: 1)]).contains(missing + onItsDay + "\n"))
  let later = said([-4, -3, -2, 0].map { full(daysBefore: $0) })
  #expect(
    later.contains(
      missing + onItsDay
        + ", from 2026-12-24T09:00:00Z until 24:00 UTC, from 2026-12-25T09:00:00Z until 24:00 UTC and on 1 "
        + "later day\n"), "\(later)")
}

@Test func aTraceWithNothingStoredSaysNoData() {
  let answer = TraceAnswer(
    project: "shop", id: "0a",
    trace: QueriedTrace(operations: [], lines: [], errors: [], hasMore: false),
    fullDays: [full(), full(daysBefore: 9)]
  ).text
  #expect(answer.hasPrefix("trace project=shop id=0a; no data: "), "\(answer)")
  #expect(
    answer.contains(
      "its problems alone are sent, or it came with a problem past those that vigil keeps, which is counted and not stored, "
        + "or it arrived when the project's day was full: from 2026-12-13T09:00:00Z until 24:00 UTC, from "
        + "2026-12-22T09:00:00Z until 24:00 UTC"),
    "\(answer)")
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
        }, lines: [], errors: [], hasMore: false), fullDays: []
    ).text
  }
  #expect(answer(problems: 3, textBytes: 1).contains(": every other one ended ok"))
  let long = answer(problems: 60, textBytes: maxFieldBytes)
  #expect(long.contains(" of 200 operations shown"))
  #expect(!long.contains("ended ok"), "\(long.prefix(600))")
  #expect(
    long.contains(
      "cut: 50 of 200 operations shown, the problems and what they ran in first, 50 of 60 problems among them"
    ),
    "\(long.prefix(600))")
}

/// What stands at the top as its parents name each other in a ring is no operation whose parent never arrived.
@Test func theTopOfARingIsNotSaidToMissItsParent() {
  func answer(_ operations: [TracedOperation]) -> String {
    TraceAnswer(
      project: "shop", id: "0a",
      trace: QueriedTrace(operations: operations, lines: [], errors: [], hasMore: false),
      fullDays: []
    ).text
  }
  let ring = answer([operation("a", in: "b"), operation("b", in: "a", at: 1)])
  #expect(ring.contains("\n1 ring 0 "), "\(ring)")
  #expect(ring.contains("; parent ring is "), "\(ring)")
  #expect(!ring.contains("not stored"), "\(ring)")
  let lost = answer([operation("a", in: "gone")])
  #expect(lost.contains("\n1 ? 0 "), "\(lost)")
  #expect(!lost.contains("parent ring"), "\(lost)")
}

/// The window of lines the head names holds the trace's rows, or, where two clocks are further apart than a window may be, is
/// not said to.
@Test func aTracesLinesAreSoughtWhereEachInstancesClockPutThem() {
  func answer(apart milliseconds: Int64) -> String {
    TraceAnswer(
      project: "shop", id: "0a",
      trace: QueriedTrace(
        operations: [operation("a")], lines: (0..<60).map { line("\($0)", at: milliseconds) },
        errors: [], hasMore: false), fullDays: []
    ).text
  }
  let near = answer(apart: 1_000)
  #expect(
    near.contains("--from 2026-12-22T12:00:00Z --to 2026-12-22T12:00:01Z has an instance's"),
    "\(near.prefix(600))")
  let far = answer(apart: 25 * 3_600_000)
  #expect(!far.contains("--from 2026"), "\(far.prefix(600))")
  #expect(far.contains("has an instance's, --from and --to taken from its own rows' at_ms"))
}

/// A debug launch's or process's rows are said to be, as nothing vigil judges by reads them.
@Test func anInstanceOutsideProductionIsMarked() {
  func answer(_ instance: QueriedInstance) -> String {
    TraceAnswer(
      project: "shop", id: "0a",
      trace: QueriedTrace(
        operations: [operation("a"), operation("b", from: instance)], lines: [], errors: [],
        hasMore: false), fullDays: []
    ).text
  }
  #expect(!answer(api).contains("production"))
  var debug = api
  debug.counts = false
  let marked = answer(debug)
  #expect(
    marked.contains("; production no: of its rows no count, finding or deploy reads anything"))
  #expect(
    marked.contains(
      "\ninstances: i service r instance host(untrusted) production\n1 ios 1 i-1 - yes\n2 shop-api 2 p-1 \"web-1\" no\n"
    ), "\(marked)")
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
          report: ReportID(rawValue: $0), from: app, at: start.adding(-$0), group: nil,
          title: quotes
        )
      }, hasMore: false), fullDays: []
  ).text
  #expect(answer.utf8.count <= maxAnswerBytes)
  #expect(answer.contains(" 9223372036854775.8ms failed "), "\(answer.prefix(900))")
  // the errors by their time, not as they arrived
  #expect(answer.contains("\nerrors: report at_ms i group title(untrusted)\n19 "))
}
