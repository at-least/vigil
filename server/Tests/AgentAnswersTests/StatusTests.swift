import AgentAnswers
import Domain
import Findings
import Testing

private let now = Timestamp(rawValue: 1_796_939_940_000_000)

private func side(_ sessions: Int, crashed: Int = 0, errors: Int = 0, failed: Double? = 0.01)
  -> ComparedDeploy.Side
{
  ComparedDeploy.Side(
    exposure: Exposure(units: .whole(sessions), crashed: .whole(crashed)),
    errors: WholeCount(problems: errors), failed: failed)
}

private func deploy(
  version: String = "2.0", _ verification: Verification = .watching(nextLookAt: now),
  moved: [MovedOperation] = [], areOperationsRead: Bool = true
) -> ComparedDeploy {
  ComparedDeploy(
    id: DeployID(rawValue: 2), version: version, build: "212", at: now, verification: verification,
    before: side(1_000, crashed: 5, errors: 10), after: side(400, crashed: 40, errors: 100),
    moved: moved, areOperationsRead: areOperationsRead)
}

private func service(
  _ name: String = "ios", newest: ComparedDeploy? = deploy(),
  open: [(rule: String, count: Int)] = []
) -> ServiceStatus {
  ServiceStatus(name: name, kind: .app, newest: newest, open: open)
}

private func text(_ lines: [StatusLine], _ projects: [ProjectStatus], of asked: String? = nil)
  -> String
{
  statusText(ServerStatus(lines: lines, projects: projects), of: asked)
}

/// A move of an operation: from 1 % of failures and 100 ms to 10 % and 900 ms.
private func moved(_ name: String) throws -> [MovedOperation] {
  func counts(_ failed: Int, _ milliseconds: Int64) -> OperationCounts {
    var durations = DurationHistogram()
    durations.add(Estimated(weight: 1_000), toBucket: durationBucket(of: milliseconds * 1_000))
    return OperationCounts(
      count: .whole(1_000), failed: Sampled(records: failed),
      problems: WholeCount(problems: failed), durations: durations)
  }
  let (before, after) = (counts(10, 100), counts(100, 900))
  return movedMost(
    [
      OperationWindow(
        name: name, before: before, after: after,
        origins: [
          OriginWindow(
            before: OriginRuns(count: before.count, failed: before.failed),
            after: OriginSeen(
              origin: ServiceID(rawValue: 1),
              runs: OriginRuns(count: after.count, failed: after.failed), leastRate: .whole))
        ])
    ], limit: 1)
}

@Test func theStatusSetsADeployBesideTheTimeBeforeIt() throws {
  let shop = ProjectStatus(
    slug: "shop",
    services: [
      service(
        newest: deploy(moved: try moved("checkout")),
        open: [(rule: "crashRate", count: 1), (rule: "newError", count: 2)]),
      service("web", newest: nil),
    ])
  #expect(
    text([.noDeploy(StatusPlace(project: "shop", service: "web"))], [shop]) == """
      status; a>b: b is the last of its newest deploy's window, 24 hours at most, and a as long just before the deploy, where the verdict is of the whole window; 40/10 is an estimate of 40 from 10 sampled
      standing: line project service names(untrusted) what
      noDeploy shop web - it sends, and nothing of it is verified, as no release is a deploy: an app's is one at 3 production installs, a server's at its first production record or settings call
      services: project service release(untrusted) deployed verdict sessions_or_roots/sampled crashed errors_per_session_or_root failed_or_over_budget open_findings verdict_why
      shop ios "2.0 (212)" 2026-12-10T21:59:00Z watching 1000/1000>400/400 0.5%>10% 1%>25% 1%>1% crashRate:1,newError:2 next look 2026-12-10T21:59:00Z
      shop web - - - - - - - - -
      moved_most: project service operation(untrusted) runs/sampled failed_or_over_budget p95
      shop ios "checkout" 1000/1000>1000/1000 1%>10% 99.5ms>994.6ms
      """)
}

/// A server of many projects is read at each session's start: the projects with the most to say are one line each, which
/// names the call that reads one whole, and never left out unsaid.
@Test func theStatusFitsItsBound() throws {
  func project(_ index: Int, services: Int) -> ProjectStatus {
    ProjectStatus(
      slug: "project-\(index)",
      services: (0..<services).map {
        service("service-\($0)", open: [(rule: "newError", count: 1)])
      })
  }
  func standing(_ projects: [ProjectStatus]) -> [StatusLine] {
    [.reportsFailed(3)]
      + projects.map { .setupGap(StatusPlace(project: $0.slug, service: nil), gaps: 2) }
  }
  // one busy project: it alone is shortened
  let some = [project(1, services: 1), project(2, services: 40), project(3, services: 1)]
  let shortened = text(standing(some), some)
  #expect(shortened.utf8.count <= maxStatusBytes)
  #expect(shortened.contains("\nproject-1 service-0 "))
  #expect(shortened.contains("\nproject-3 service-0 "))
  #expect(!shortened.contains("\nproject-2 service-"))
  #expect(shortened.contains("\nproject-2 40 40 1"))
  #expect(shortened.contains("read whole by vigil status --project <project>"))
  #expect(shortened.contains("\nsetupGap project-1 "))
  #expect(!shortened.contains("\nsetupGap project-2 "))
  // that call reads it whole, of a bound of its own
  let whole = text(standing([some[1]]), [some[1]], of: "project-2")
  #expect(whole.hasPrefix("status project=project-2; "))
  #expect(whole.contains("\nproject-2 service-39 "))
  #expect(whole.utf8.count > maxStatusBytes)
  // more projects than lines fit: the head says how many are not there, and how to read one
  let many = (1...200).map { project($0, services: 2) }
  let cut = text(standing(many), many)
  #expect(cut.utf8.count <= maxStatusBytes)
  #expect(cut.contains("\nreportsFailed - - - "))
  let shown = cut.split(separator: "\n").count { $0.hasPrefix("project-") }
  #expect(shown > 10)
  #expect(
    cut.contains("cut: \(shown) of 200 such projects shown, by their slugs"))
}

/// A client's texts in the status: an operation's name and a version, each in its one field of its one line.
@Test(arguments: [
  "a\" 5 b\"", "a\nstanding: line\nreportsFailed", "a\u{2028}b", "a\u{202e}b", "a\"\u{301} b\\",
])
func aClientsTextInTheStatusEndsNoFieldAndBeginsNoLine(crafted: String) throws {
  let place = StatusPlace(project: "shop", service: "ios")
  func lines(_ text: String) throws -> [Substring] {
    let project = ProjectStatus(
      slug: "shop", services: [service(newest: deploy(version: text, moved: try moved(text)))])
    return AgentAnswersTests.text([.tooManyOperationNames(place, newest: [text, text])], [project])
      .split(separator: "\n", omittingEmptySubsequences: false)
  }
  let plain = try lines("plain")
  let found = try lines(crafted)
  #expect(found.count == plain.count)
  let quotedText = quoted(crafted, atMost: 200)
  let version = quoted("\(crafted) (212)", atMost: 200)
  for (line, plainLine) in zip(found, plain) {
    // but for the text itself and the characters an exit replaces, the line is the plain text's
    let expected = plainLine.replacing("\"plain (212)\"", with: version).replacing(
      "\"plain\"", with: quotedText)
    #expect(line == withoutActingCharacters(String(expected)))
  }
}

@Test func eachStatusLineSaysWhatItMeansAndWhatMendsIt() throws {
  let place = StatusPlace(project: "shop", service: "api")
  let library = DebugID(kind: .elf, id: "c0ffee")
  let quarter = try #require(SamplingRate(rawValue: 0.25))
  func past(_ held: Double?) -> StatusLine {
    .rowsPastBudget(
      place,
      RowsPastBudget(
        day: now.day, rows: 1_800_000, origin: "ios", rate: quarter, otherRows: 1_100_000,
        rateToHold: held.flatMap(SamplingRate.init)))
  }
  let words: [(StatusLine, String)] = [
    (.noSignal(place), "noSignal shop api - no batch ever arrived"),
    (
      .staleSignal(place, lastAt: now),
      "staleSignal shop api - no batch since 2026-12-10T21:59:00Z"
    ),
    (
      .unsymbolicated(place, Unsymbolicated(errors: 2, missing: [library])),
      "lacking 1 symbol file: vigil brief --id setup-shop lists"
    ),
    (.tooManyOperationNames(place, newest: ["GET /a/1", "b"]), #"api "GET /a/1","b" past 200 "#),
    // rounded down, as the rows are to stay under
    (
      past(0.1299),
      "vigil-admin service set shop ios --rate 0.12 would have held them, where its rate now is 0.25"
    ),
    (past(0.001_99), "vigil-admin service set shop ios --rate 0.0019 would have held them"),
    (past(nil), "no rate holds them, as 1100000 are problems with their context,"),
    (
      .unsettledFix(
        StatusPlace(project: "shop", service: nil), finding: FindingID(rawValue: 4),
        commit: CommitSHA(rawValue: String(repeating: "c9", count: 20)), declaredAt: now, []),
      "unsettledFix shop - - finding 4, declared fixed by c9c9c9c9c9c9 at 2026-12-10T21:59:00Z: No deploy's"
    ),
  ]
  for (line, expected) in words {
    let answer = text([line], [])
    #expect(answer.contains(expected))
  }
}

/// Why a verdict is what it is, or when the deploy is looked at next, in the server's own words.
@Test func eachVerdictSaysWhyItIsWhatItIs() {
  func decided(
    _ verdict: Verdict, _ subjects: [FindingSubject] = [], sampled: Int = 60,
    unsymbolicated: Unsymbolicated = .none, pendingReports: Int = 0
  ) -> Verification {
    .decided(
      verdict: verdict,
      evidence: Evidence(
        service: .app, lookedAt: now, before: Exposure(units: .whole(500), crashed: .whole(0)),
        after: Exposure(units: .whole(sampled), crashed: .whole(0)),
        unitsToDecide: Sampled(records: 100),
        regressions: subjects.map {
          Regression(
            subject: $0, before: 0, after: 1, expected: 0, unsmoothed: 0, exposure: .whole(60),
            basis: .exposure)
        }, unsymbolicated: unsymbolicated, pendingReports: pendingReports))
  }
  func new(_ group: Int64) -> FindingSubject {
    .group(id: GroupID(rawValue: group), rule: .newError)
  }
  let lacked = Unsymbolicated(errors: 3, missing: [DebugID(kind: .elf, id: "c0ffee")])
  let why: [(Verification, String)] = [
    (.watching(nextLookAt: now), "watching", "next look 2026-12-10T21:59:00Z"),
    (
      .watching(nextLookAt: now, waitsFor: [FindingID(rawValue: 4), FindingID(rawValue: 7)]),
      "watching",
      "next look 2026-12-10T21:59:00Z, held back to judge the fixes of findings 4, 7"
    ),
    (decided(.pass), "pass", "-"),
    (
      decided(.regressed, [.crashRate(service: ServiceID(rawValue: 1)), new(1), new(2)]),
      "regressed", "found crashRate:1,newError:2"
    ),
    (
      decided(.inconclusive(reason: .baseline)), "inconclusive",
      "the service's first deploy, compared with nothing"
    ),
    (
      decided(.inconclusive(reason: .noData)), "inconclusive", "nothing sampled in its window"
    ),
    (
      decided(.inconclusive(reason: .deadline)), "inconclusive",
      "its window ended at 60 of the 100 sessions sampled it needs"
    ),
    (
      decided(.inconclusive(reason: .tooFewBefore)), "inconclusive",
      "too few before it to compare with"
    ),
    (
      decided(.inconclusive(reason: .unsymbolicated), unsymbolicated: lacked), "inconclusive",
      "3 errors in its window lacked a symbol file: vigil brief --id setup-shop"
    ),
    (
      decided(.pass, pendingReports: 1), "pass",
      "still unread at the verdict: 1 report of its window"
    ),
  ].map { ($0.0, "\($0.1) \($0.2)") }
  for (verification, expected) in why {
    let shop = ProjectStatus(
      slug: "shop", services: [service(newest: deploy(verification))])
    let row = text([], [shop]).split(separator: "\n").last ?? ""
    let (verdict, words) = (expected.prefix { $0 != " " }, expected.drop { $0 != " " }.dropFirst())
    #expect(row.contains("Z \(verdict) "), "\(row)")
    #expect(row.hasSuffix(" - \(words)"), "\(row)")
  }
}

/// A service whose operations were not read says so, where a dash alone would read as one that ran none.
@Test func operationsNotReadAreSaidToBe() {
  let projects = [
    ProjectStatus(slug: "shop", services: [service(newest: deploy(areOperationsRead: false))])
  ]
  let said = "too many operations to read at once: those of 1 service are not compared"
  #expect(
    text([], projects).contains("\(said), and vigil status --project <project> reads one project's")
  )
  #expect(text([], projects, of: "shop").contains(said))
}
