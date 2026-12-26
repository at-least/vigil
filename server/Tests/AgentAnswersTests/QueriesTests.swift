import Domain
import Testing

@testable import AgentAnswers

private let noon = Timestamp(rawValue: 1_797_940_800_000_000)
private func window(_ kind: ServiceKind = .app, keptFrom: Timestamp? = nil) -> ServiceWindow {
  ServiceWindow(
    project: "shop", service: kind == .app ? "ios" : "shop-api", kind: kind,
    window: Window(from: noon, to: noon.adding(3_600_000_000), keptFrom: keptFrom))
}
private let asked = "from=2026-12-22T12:00:00Z to=2026-12-22T13:00:00Z"

private func release(_ id: Int64, _ version: String? = nil) -> QueriedRelease {
  QueriedRelease(id: ReleaseID(rawValue: id), version: version ?? "\(id).0", build: "\(id)")
}

private func installs(_ count: Int, isAtLeast: Bool = false) -> GroupInstalls {
  GroupInstalls(installs: count, isAtLeast: isAtLeast)
}

private func group(
  _ id: Int64, title: String = "cart is gone", events: Int = 12, releases: [Int64] = [2]
) -> QueriedGroup {
  QueriedGroup(
    id: GroupID(rawValue: id), title: title, outcome: .crash, events: events,
    installs: installs(10, isAtLeast: true),
    byRelease: releases.map {
      QueriedGroup.Of(release: ReleaseID(rawValue: $0), events: 3, installs: installs(2))
    })
}

private func rows(_ answer: String) -> [String] {
  answer.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().map(String.init)
}

@Test func aServicesGroupsAreListedWithTheirNewestReleases() {
  let answer = GroupsAnswer(
    of: window(), releases: [release(5), release(4), release(3)],
    groups: [group(7, releases: [5, 4, 3, 2])], skipped: 0
  ).text
  #expect(
    answer == """
      groups project=shop service=ios \(asked); \
      --group <id> has one's reports, each read by vigil report, and its events by hour; 12+ is at least 12, where a count stopped at the most it holds
      releases: r release(untrusted)
      5 "5.0 (5)"
      4 "4.0 (4)"
      3 "3.0 (3)"
      groups: id outcome events installs events/installs@r title(untrusted)
      7 crash 12 10+ 3/2@5,3/2@4,3/2@3,older "cart is gone"
      """)
}

/// Counts by release past a field's bytes are cut between two of them, never inside a number.
@Test func aGroupsReleasesAreCutBetweenTwo() throws {
  let releases = (1...10).map { Int64(1_000_000_000_000 + $0) }
  var one = group(7, releases: releases)
  one.byRelease = one.byRelease.map { of in
    var of = of
    of.events = 1_234_567
    return of
  }
  let answer = GroupAnswer(
    of: window(), releases: [], group: one, reports: [], skipped: 0, isCut: false, hours: []
  ).text
  let line = try #require(rows(answer).first { $0.hasPrefix("7 crash ") })
  let counts = try #require(line.split(separator: " ").dropFirst(4).first).split(separator: ",")
  #expect(counts.dropLast().allSatisfy { $0.hasPrefix("1234567/2@1000000000") }, "\(line)")
  #expect(counts.last == "+\(10 - (counts.count - 1))_more", "\(line)")
}

/// The next page's call names the window as this one read it, not the server's day by then, and counts from the first
/// group this one left out, by its rows' limit or by its bytes'.
@Test func aPageOfGroupsNamesTheCallOfTheNext() {
  let of = window(.server)
  let answer = GroupsAnswer(
    of: of, releases: [], groups: Listed([group(7), group(8)], of: 60), skipped: 50
  ).text
  #expect(answer.contains(" skip=50; "), "\(answer)")
  #expect(answer.contains("; cut: 2 of 60 groups shown, those with most events first"))
  #expect(answer.contains("\ngroups: id outcome events processes events/processes@r title"))
  #expect(
    rows(answer).last
      == "next: vigil groups --project shop --service shop-api --from 2026-12-22T12:00:00Z "
      + "--to 2026-12-22T13:00:00Z --skip 52")
  // each of releases of its own, whose names fill the answer: only those of the groups shown are named
  let long = String(repeating: "a", count: maxFieldBytes)
  let cut = GroupsAnswer(
    of: of, releases: (1...50).map { release($0, long) },
    groups: Listed((1...50).map { group($0, title: long, releases: [$0]) }, of: 50), skipped: 0
  ).text
  #expect(cut.utf8.count <= maxAnswerBytes)
  let shown = rows(cut).count { $0.contains(" crash ") }
  #expect((10..<50).contains(shown))
  #expect(cut.contains("; cut: \(shown) of 50 groups shown"), "\(cut.prefix(600))")
  #expect(rows(cut)[shown + 1].hasPrefix("groups: "), "\(cut)")
}

@Test func aQueryWithNoRowSaysNoDataAndNotWhatItWouldHold() {
  let of = window(keptFrom: noon.adding(60_000_000))
  let partial = "; partial: nothing older than 2026-12-22T12:01:00Z is kept"
  // a line's time is its instance's clock's, so older ones may be there
  let byArrival =
    "; a line is kept 30 days from its arrival, so one at a time before 2026-12-22T12:01:00Z is here only where its "
    + "instance's clock was behind"
  func logs(_ fullDays: [ProjectDay]) -> String {
    LogsAnswer(
      of: of, severity: nil, instance: nil, attribute: nil, holds: nil, skipped: 0, limit: 50,
      lines: [], skippedAtItsFirst: 0, fullDays: fullDays
    ).text
  }
  let answers = [
    GroupsAnswer(of: of, releases: [], groups: [], skipped: 0).text,
    OperationsAnswer(of: of, releases: [], operations: [], skipped: 0).text,
    OperationAnswer(of: of, name: "pay", releases: [], byRelease: [], byHour: [], reasons: []).text,
    logs([]),
  ]
  for (answer, partial) in zip(answers, [partial, partial, partial, byArrival]) {
    #expect(answer.contains(partial + "; no data: "), "\(answer)")
    #expect(rows(answer) == [], "\(answer)")
  }
  #expect(
    answers[3].contains(
      "clock: none was sent, or it came with a problem past those that vigil keeps, which is counted and not stored"
    ),
    "\(answers[3])")
  let full = ProjectDay(
    day: noon.day, rows: 0, bytes: 0, problemsAloneSince: noon, countsAloneSince: nil)
  #expect(
    logs([full]).contains(
      "clock: none was sent, or it came with a problem past those that vigil keeps, which is counted and not stored, or it "
        + "arrived when the project's day was full: from 2026-12-22T12:00:00Z until 24:00 UTC"
    ))
  for past in [
    GroupsAnswer(of: of, releases: [], groups: [], skipped: 9).text,
    OperationsAnswer(of: of, releases: [], operations: [], skipped: 9).text,
  ] {
    #expect(past.contains("; no data past the "), "\(past)")
  }
}

@Test func aGroupIsItsNewestReportsAndItsHours() {
  func answer(reports: Int, isCut: Bool, skipped: Int, counted: Int = 12) -> String {
    GroupAnswer(
      of: window(), releases: [release(2)], group: group(7, events: counted),
      reports: (0..<reports).map {
        GroupReport(
          id: ReportID(rawValue: Int64(90 - $0)), receivedAt: noon.adding(120_000),
          at: $0 == 0 ? noon.adding(-6 * 86_400_000_000) : nil, release: ReleaseID(rawValue: 2),
          instance: "i-1", isBodyKept: $0 == 0,
          traceID: $0 == 0 ? "0a" : nil)
      }, skipped: skipped, isCut: isCut,
      hours: skipped > 0 ? [] : [GroupHour(hour: noon.hour, events: 12)]
    ).text
  }
  #expect(
    answer(reports: 2, isCut: false, skipped: 0) == """
      groups project=shop service=ios \(asked) group=7; \
      vigil report --id <report> reads one, its body where it is kept; 12+ is at least 12, where a count stopped at the most it holds
      releases: r release(untrusted)
      2 "2.0 (2)"
      group: id outcome events installs events/installs@r title(untrusted)
      7 crash 12 10+ 3/2@2 "cart is gone"
      reports: report happened arrived r body instance trace
      90 2026-12-16T12:00:00Z 2026-12-22T12:00:00.120Z 2 kept i-1 0a
      89 - 2026-12-22T12:00:00.120Z 2 none i-1 -
      hours: hour events
      2026-12-22T12:00:00Z 12
      """)
  let second = answer(reports: 1, isCut: true, skipped: 20)
  #expect(second.contains("; cut: the newest 1 reports shown past those skipped"), "\(second)")
  #expect(!second.contains("\ngroup: "), "\(second)")
  #expect(rows(second).last?.hasSuffix(" --group 7 --skip 21") == true, "\(second)")
  // a server's events past its cap are counted with no report
  #expect(
    answer(reports: 0, isCut: false, skipped: 0).contains(
      "; no report of its events in the window is stored: "))
  #expect(
    answer(reports: 0, isCut: false, skipped: 0, counted: 0).contains(
      "; no data: no event of the group "))
}

private func part(_ part: Int64, problems: Int = 1, isSampled: Bool = true) -> OperationPart {
  var durations = DurationHistogram()
  if isSampled {
    durations.add(Estimated(weight: 40), toBucket: 0)
  }
  // a quarter of an app's traces and all of a server's own: each origin's share weighs as its runs do
  return OperationPart(
    part: part,
    origins: isSampled
      ? [
        .init(
          count: Counted(sampled: Sampled(records: 10), estimated: Estimated(weight: 40)),
          failed: Sampled(records: 5), overBudget: .zero),
        .init(count: .whole(40), failed: .zero, overBudget: Sampled(records: 4)),
      ] : [], problems: WholeCount(problems: problems), durations: durations)
}

@Test func anOperationsSharesWeighEachOriginsRuns() {
  let answer = OperationsAnswer(
    of: window(.server), releases: [release(2)],
    operations: [
      QueriedOperation(name: "GET /orders", parts: [part(2)]),
      // only problems from outside the sample
      QueriedOperation(name: "pay", parts: [part(2, problems: 3, isSampled: false)]),
    ], skipped: 0
  ).text
  #expect(answer.contains("; 12+ is at least 12, where a count stopped at the most it holds; "))
  let lines = rows(answer)
  #expect(
    lines[2] == "operations: r runs/sampled failed over_budget p50 p95 problems name(untrusted)")
  #expect(lines[3].hasPrefix("2 80/50 25% 5% "), "\(answer)")
  #expect(lines[3].hasSuffix("ms 1 \"GET /orders\""), "\(answer)")
  #expect(lines[4] == "2 0 - - - - 3 \"pay\"")
}

/// A page is of whole operations: the next begins with the one whose releases this one left some of.
@Test func aPageOfOperationsEndsAtAWholeOne() throws {
  let name = String(repeating: "a", count: maxFieldBytes)
  let releases: [Int64] = [5, 4, 3, 2]
  let answer = OperationsAnswer(
    of: window(), releases: releases.prefix(3).map { release($0) },
    operations: Listed(
      (0..<30).map {
        QueriedOperation(name: "\($0) \(name)", parts: releases.map { part($0) })
      }, of: 80), skipped: 30
  ).text
  #expect(answer.utf8.count <= maxAnswerBytes)
  #expect(answer.contains("; of an operation its newest 3 releases, and --name has more"))
  let shown = rows(answer).count { $0.hasSuffix("_bytes") }
  let whole = shown / 3
  #expect((1..<30).contains(whole))
  #expect(
    answer.contains("; cut: \(whole) of 80 operations shown, those with most problems first"),
    "\(answer.prefix(700))")
  #expect(rows(answer).last?.hasSuffix(" --skip \(30 + whole)") == true)
  // every one shown, and more follow
  let few = OperationsAnswer(
    of: window(), releases: [],
    operations: Listed([QueriedOperation(name: "pay", parts: [part(2)])], of: 2),
    skipped: 0
  ).text
  #expect(rows(few).last?.hasSuffix(" --skip 1") == true, "\(few)")
}

@Test func anOperationSaysWhyItFailedAndTheTraceToRead() {
  let trace = String(repeating: "0a", count: 16)
  func answerOf(releases: Int, hours: Int, reasons: Int) -> String {
    OperationAnswer(
      of: window(), name: "pay", releases: [release(2)],
      byRelease: (0..<releases).map { part(Int64(100 - $0)) },
      byHour: (0..<hours).map { part(noon.hour - Int64($0)) },
      reasons: (0..<reasons).map {
        ProblemReason(
          outcome: $0 == 0 ? .failed : .ok, reason: $0 == 0 ? "http 500" : nil, kept: 9,
          newestTraceID: trace)
      }
    ).text
  }
  let answer = answerOf(releases: 1, hours: 1, reasons: 2)
  #expect(
    answer.hasPrefix("operations project=shop service=ios \(asked) name(untrusted)=\"pay\"; "))
  #expect(
    answer.contains("; vigil trace --project shop --id <newest_trace> reads the newest of a reason")
  )
  #expect(answer.contains("; 12+ is at least 12, where a count stopped at the most it holds"))
  #expect(
    answer.contains(
      """

      problems: kept outcome newest_trace reason(untrusted)
      9 failed \(trace) "http 500"
      9 over_budget \(trace) -
      by_hour: hour runs/sampled
      """), "\(answer)")
  #expect(!answer.contains("cut: "))
  let cut = answerOf(releases: 11, hours: 169, reasons: 11)
  for words in [
    "cut: the newest 10 releases shown", "cut: the 10 most frequent reasons shown",
    "cut: the newest 168 hours with runs shown",
  ] {
    #expect(cut.contains(words), "\(words): \(cut.prefix(900))")
  }
}

/// A rate is over the few sampled of a service whose problems all come, so it may be any size, and an estimate is a sum of
/// weights: neither ends the process that answers.
@Test func aRateAndAnEstimatePastEveryIntAreAnswered() async {
  #expect(percent(920_001_000_000_000) == "92000100000000000%")
  #expect(percent(0.1234) == "12%")
  await #expect(processExitsWith: .success) {
    #expect(percent(1e18).hasSuffix("%"))
    #expect(percent(.infinity).hasSuffix("%"))
    let count = Counted(sampled: Sampled(records: 1), estimated: Estimated(weight: 1e19))
    #expect(shown(count) == "\(Int.max)/1")
  }
}
