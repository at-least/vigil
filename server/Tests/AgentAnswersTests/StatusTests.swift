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

/// So many hours after the deploys here.
private func hour(_ hours: Int64) -> Timestamp { now.adding(hours * 3_600_000_000) }

private func deploy(
  version: String = "2.0", _ verification: Verification = .made(firstLookAt: hour(1)),
  kind: ServiceKind = .app, previousWithin: Timestamp? = nil,
  before: ComparedDeploy.Side = side(1_000, crashed: 5, errors: 10),
  after: ComparedDeploy.Side = side(400, crashed: 40, errors: 100),
  moved: [MovedOperation] = [], areOperationsRead: Bool = true, keptFrom: Timestamp = hour(-48)
) -> ComparedDeploy {
  ComparedDeploy(
    id: DeployID(rawValue: 2), version: version, build: "212",
    watched: WatchedDeploy(at: now, kind: kind, isBaseline: false, replacedAt: nil),
    previousWithin: previousWithin, verification: verification, keptFrom: keptFrom,
    comparison: .init(
      before: before, after: after, moved: moved, areOperationsRead: areOperationsRead))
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
  statusText(ServerStatus(lines: lines, projects: projects, releasesUnread: 0), of: asked)
}

/// A move of an operation: from 1 % of failures and 100 ms, or from no run, to 10 % and 900 ms.
private func moved(_ name: String, isNew: Bool = false) throws -> [MovedOperation] {
  func counts(_ failed: Int, _ milliseconds: Int64) -> OperationCounts {
    var durations = DurationHistogram()
    durations.add(Estimated(weight: 1_000), toBucket: durationBucket(of: milliseconds * 1_000))
    return OperationCounts(
      count: .whole(1_000), failed: Sampled(records: failed),
      problems: WholeCount(problems: failed), durations: durations)
  }
  let (before, after) = (isNew ? .none : counts(10, 100), counts(100, 900))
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
        open: [(rule: "newError", count: 2), (rule: "crashRate", count: 1)]),
      service("web", newest: nil),
    ])
  #expect(
    text([.noDeploy(StatusPlace(project: "shop", service: "web"))], [shop]) == """
      status; a>b: b is the last of its newest deploy's window, 24 hours at most, and a as long just before the deploy, where the verdict is of the whole window; 40/10 is an estimate of 40 from 10 sampled; 12+ is at least 12, where a count stopped at the most it holds
      standing: line project service names(untrusted) what
      noDeploy shop web - it sends, and nothing of it is verified, as no release is a deploy: an app's is one once its release step registered it and 3 production installs ran it, a server's at its first production record or settings call
      services: project service release(untrusted) deployed verdict sessions_or_roots/sampled crashed errors_per_session_or_root failed_or_over_budget open_findings verdict_why
      shop ios "2.0 (212)" 2026-12-10T21:59:00Z watching 1000/1000>400/400 0.5%>10% 1%>25% 1%>1% crashRate:1,newError:2 no look yet; next look 2026-12-10T22:59:00Z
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
      + projects.map {
        .setupGap(StatusPlace(project: $0.slug, service: nil), gaps: 2, isAtLeast: false)
      }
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
    cut.contains(
      "cut: \(shown) of 200 such projects shown, by their slugs, and no call lists the others"))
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
  let week = UnsymbolicatedWeek(
    errors: 2, missing: [library], awaited: 1, lastMinute: now.minute - 1, newestUnreadable: nil,
    areReleasesUnread: false)
  let quarter = try #require(SamplingRate(rawValue: 0.25))
  typealias Sender = (service: String, origin: String?, rows: Int, mebibytes: Int)
  /// A day of `rows` with `mebibytes`, of which `ofRows` sent the most rows and `ofBytes` the most bytes, a quarter of each
  /// by its origin's rate, if it has one.
  func full(
    _ rows: Int, mebibytes: Int, countsAlone: Bool = false, isOfDroppedBodies: Bool = false,
    ofRows: Sender? = nil, ofBytes: Sender? = nil
  ) -> StatusLine {
    func sender(_ sent: Sender) -> FullDaySender {
      FullDaySender(
        service: sent.service,
        use: DayUse(
          rows: Portion(all: sent.rows, sampled: sent.origin == nil ? 0 : sent.rows / 4),
          bytes: Portion(
            all: sent.mebibytes << 20, sampled: sent.origin == nil ? 0 : sent.mebibytes << 18)),
        origin: sent.origin.map { FullDaySender.Origin(service: $0, rate: quarter) })
    }
    return .dayFull(
      StatusPlace(project: "shop", service: nil),
      FullDay(
        day: ProjectDay(
          day: now.day, rows: rows, bytes: mebibytes << 20,
          problemsAloneSince: now.adding(-7_200_000_000), countsAloneSince: countsAlone ? now : nil),
        problemsAloneSince: now.adding(-7_200_000_000), isOfDroppedBodies: isOfDroppedBodies,
        ofRows: ofRows.map(sender), ofBytes: ofBytes.map(sender)))
  }
  func unregistered(_ versions: [String], of count: Int) -> StatusLine {
    .unregistered(
      place,
      UnregisteredReleases(
        newest: Listed(versions.map { ReleaseName(version: $0, build: "9") }, of: count),
        step: "post its commits"))
  }
  let words: [(StatusLine, String)] = [
    (
      unregistered(["3.0"], of: 1),
      #"unregistered shop api "3.0 (9)" 1 release since the app's newest deploy, or ever where it has none, that 3 "#
        + "production installs or more said they run and that was never registered, so no deploy, and no verdict judges it. "
        + "Anyone who has the app can send a made-up version: it needs nothing, and leaves this line at the app's next "
        + "deploy. Register one only if you made it, and it is a deploy from then on: post its commits"
    ),
    (
      unregistered(["3.0", "2.9"], of: 5),
      #"unregistered shop api "3.0 (9)","2.9 (9)" 5 releases, the last met named, since the app's newest deploy, or ever "#
        + "where it has none, that 3 production installs or more said they run and that were never registered, so no deploy, "
        + "and no verdict judges them. "
    ),
    (.noSignal(place), "noSignal shop api - no batch ever arrived"),
    (
      .staleSignal(place, lastAt: now),
      "staleSignal shop api - no batch since 2026-12-10T21:59:00Z"
    ),
    (
      .unsymbolicated(place, week),
      #"unsymbolicated shop api "elf c0ffee" in no group and no finding: 2 errors of 7 days, which lacked 1 symbol "#
        + "file (or the error came when the project's day stored counts alone, when no symbol file is read, or had made its "
        + "1000 new groups), 1 still missing: vigil brief --id setup-shop lists those among the first 1000 debug ids of their "
        + "release, each with its step, as many as a brief holds"
    ),
    (
      .unsymbolicated(
        place,
        UnsymbolicatedWeek(
          errors: 2, missing: [], awaited: 0, lastMinute: now.minute - 1, newestUnreadable: nil,
          areReleasesUnread: false)),
      "unsymbolicated shop api - in no group and no finding: 2 errors of 7 days, as the project's day had made its 1000 new "
        + "groups. This line goes at 2026-12-17T21:59:00Z"
    ),
    (
      .tooManyNewGroups(StatusPlace(project: "shop", service: nil), day: now.day),
      "tooManyNewGroups shop - - 1000 new groups on 2026-12-10, the most of a day: until 24:00 UTC an error whose group "
        + "would be one more is counted for its release, in no group, so it opens no finding, and a deploy whose window holds "
        + "one does not pass. No call lists it, but a logged error's line in vigil logs, and the next day makes the group of "
        + "one that comes again. A group is made for each different stack or place in the source, so an app or a server has a few new ones a day: anyone "
        + "who has the app can send made-up crashes, and vigil groups lists the groups"
    ),
    (.tooManyOperationNames(place, newest: ["GET /a/1", "b"]), #"api "GET /a/1","b" past 200 "#),
    (
      full(
        800_000, mebibytes: 800, ofRows: ("api", "ios", 400_000, 8),
        ofBytes: ("api", "ios", 400_000, 8)),
      "dayFull shop - - 2026-12-10 until 24:00 UTC: since 2026-12-10T19:59:00Z only problems are stored, with the lines "
        + "that come with them (a sampled install's crash comes without the lines before it), at 800000 rows and 800 MiB of "
        + "the \(rowsPerProjectDay) rows and 1024 MiB of a project's day. Lines are not counted, nor is a report that "
        + "cannot be read; all else is. api sent the most rows and bytes, 400000 rows and 8 MiB, 100000 rows and 2 MiB of it sampled "
        + "(vigil-admin service set shop ios --rate <rate>, 0.25 now). Where a service sent too much, it logs or crashes in a loop (vigil groups lists its crashes), or somebody else "
        + "has its key: replace a server's: vigil-admin key create shop --kind server, give the new key to every server that "
        + "has the old one, then vigil-admin key revoke"
    ),
    // an app's key is in every copy of the app
    (
      full(800_000, mebibytes: 12, ofRows: ("ios", nil, 400_000, 8)),
      "all else is. ios sent the most rows, 400000 rows and 8 MiB, none of it sampled, so no rate lowers it. Where a "
        + "service sent too much, it logs or crashes in a loop (vigil groups lists its crashes), or somebody else has its key: never "
        + "revoke an app's, which every copy of the app holds"
    ),
    (
      full(
        1_000_000, mebibytes: 1_024, countsAlone: true, ofRows: ("api", "api", 400_000, 8),
        ofBytes: ("ios", "ios", 40, 400)),
      "2026-12-10 until 24:00 UTC: nothing that came since 2026-12-10T21:59:00Z is stored, and from 2026-12-10T19:59:00Z "
        + "till then only problems, with the lines that come with them (a sampled install's crash comes without the lines "
        + "before it), at 1000000 rows and 1024 MiB of the \(rowsPerProjectDay) rows and 1024 MiB of a project's day. Lines "
        + "are not counted, nor is a report that cannot be read; all else is (a crash whose "
        + "frames need a symbol file in no group, so it opens no finding). api sent the most rows, 400000 rows and 8 MiB, "
        + "100000 rows and 2 MiB of it sampled (vigil-admin service set shop api --rate <rate>, 0.25 now). ios "
        + "sent the most bytes, 40 rows and 400 MiB, 10 rows and 100 MiB of it sampled (vigil-admin service set shop ios "
        + "--rate <rate>, 0.25 now). "
        + "Where a service sent too much, it logs or crashes in a loop (vigil groups lists its crashes), or somebody else "
        + "has its key: replace a server's: vigil-admin key create shop --kind server, give the new key to every server that "
        + "has the old one, then vigil-admin key revoke; never revoke an app's, which every copy of the app holds"
    ),
    (
      full(
        40_000, mebibytes: 512, isOfDroppedBodies: true, ofBytes: ("ios", "ios", 40, 400)),
      "of a project's day. Bodies dropped since filled it, so it holds less. Lines are not counted, nor is a report that "
        + "cannot be read; all else is. ios sent the most bytes, 40 rows and 400 MiB, 10 rows and 100 MiB of it sampled "
    ),
    (
      .unsymbolicated(
        place,
        UnsymbolicatedWeek(
          errors: 2, missing: LackedFiles([], of: 1, isAtLeast: true), awaited: 0,
          lastMinute: now.minute - 1, newestUnreadable: nil, areReleasesUnread: false)),
      "unsymbolicated shop api - in no group and no finding: 2 errors of 7 days, which lacked symbol files that vigil has no "
        + "name of (\(orOnAFullDay)), as the project's day had named its 5000 lists of them: vigil brief --id setup-shop lists what the release "
        + "steps left out. These errors stay unread, and this line goes at 2026-12-17T21:59:00Z"
    ),
    (
      .tooManyDebugIDs(place, Listed([ReleaseName(version: "3.0", build: "9")], of: 2)),
      #"tooManyDebugIDs shop api "3.0 (9)" 2 releases, the last met named, with 1000 debug ids, the most that vigil "#
        + "keeps of one: any other id that a call named of them was left out, so a symbol file that only such an id is of is "
        + "in no gap of the setup item, though errors may lack it. Anyone who has the app can send made-up ids. Upload the "
        + "symbol files of a release you made whether a gap names them or not"
    ),
    (
      .tooManyNewReleases(place, day: now.day),
      "tooManyNewReleases shop api - 200 new releases on 2026-12-10 that nobody registered, the most of a day: a call of "
        + "that day whose own release is one more is answered 429 until 00:00 UTC ends the day, which an SDK sends again, and "
        + "the install's later batches wait behind it, its crashes too. Register a release you made, as its release step "
        + "does, and they are taken at once. A crash report that names one more, as one of the version before an update "
        + "does, is left out of the batch that brings it and is not sent again. Anyone who has the app can send made-up versions"
    ),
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

/// A full day is the first thing to know of a project, so what it says leaves room in the status of all for the project's
/// services, and for a line beside it.
@Test func theStatusOfAllHasAFullDayWithAnotherLineOfItsProject() throws {
  let place = StatusPlace(project: "shop", service: nil)
  let rate = try #require(SamplingRate(rawValue: 0.25))
  func most(_ service: String) -> FullDaySender {
    let rows = Portion(all: 900_000, sampled: 800_000)
    let bytes = Portion(all: 900 << 20, sampled: 800 << 20)
    return FullDaySender(
      service: service, use: DayUse(rows: rows, bytes: bytes),
      origin: .init(service: service, rate: rate))
  }
  let full = FullDay(
    day: ProjectDay(
      day: now.day, rows: rowsPerProjectDay, bytes: bytesPerProjectDay, problemsAloneSince: now,
      countsAloneSince: now),
    problemsAloneSince: now, isOfDroppedBodies: false, ofRows: most("shop-api"),
    ofBytes: most("android"))
  let answer = text(
    [.dayFull(place, full), .setupGap(place, gaps: 2, isAtLeast: false)],
    [ProjectStatus(slug: "shop", services: [service("android"), service("shop-api")])])
  #expect(answer.contains("\ndayFull shop - - 2026-12-10 until"), "\(answer)")
  #expect(answer.contains("\nsetupGap shop - "), "\(answer)")
}

/// What a look three hours after the deploy found over the units sampled since, 60 unless given.
private func evidence(
  _ unsymbolicated: Unsymbolicated, pendingReports: Int = 0, before: Int = 500, after: Int = 60,
  of service: JudgedService = .app
) -> Evidence {
  Evidence(
    service: service, lookedAt: hour(3),
    before: Exposure(units: .whole(before), crashed: .whole(0)),
    after: Exposure(units: .whole(after), crashed: .whole(0)),
    unitsToDecide: Sampled(records: 100),
    unsymbolicated: unsymbolicated, pendingReports: pendingReports)
}

/// A service's newest deploy stands in status until its next one, past the time its counts are kept. The time before it
/// goes first, and once a part of it has, one used less is told no more; a slower one is by any release before that ran on
/// after the deploy, so also once none of that time is kept. The tools refuse a time that ends before the kept days.
@Test func whatALookLeftOutIsListedAsFarAsItsCountsAreKept() {
  func said(keptFrom: Timestamp) -> String {
    let decided = Verification.decided(
      verdict: .regressed, evidence: evidence(.none),
      found: Found(
        regressions: [],
        counts: [
          RuleCount(rule: .newError, found: 300, leftOut: 280),
          RuleCount(rule: .duration, found: 23, leftOut: 3),
        ]))
    return text(
      [],
      [
        ProjectStatus(
          slug: "shop", services: [service(newest: deploy(decided, keptFrom: keptFrom))])
      ])
  }
  // the look was three hours after the deploy, whose minutes it compared with as many before it, and one more of each
  let whole = said(keptFrom: hour(-3).adding(-60_000_000))
  #expect(
    whole.contains("--to 2026-12-11T00:59:00Z lists these among them, a slower one"), "\(whole)")
  #expect(!whole.contains("no longer"), "\(whole)")
  let told =
    ", a slower one by this release's p95 over that of the releases before it, where it lists one; one used less can no "
    + "longer be told by its runs, as the time before the deploy is not whole"
  for (keptFrom, shown) in [
    (hour(-3), "2026-12-10T18:59:00Z"),
    // the deploy's own minute, with none before it
    (hour(0).adding(60_000_000), "2026-12-10T22:00:00Z"),
    (hour(3), "2026-12-11T00:59:00Z"),
  ] {
    let partly = said(keptFrom: keptFrom)
    func left(_ tool: String) -> String {
      "the counts before \(shown) are no longer kept: vigil \(tool) --project shop --service ios "
        + "--from 2026-12-10T18:58:00Z --to 2026-12-11T00:59:00Z lists what was met since"
    }
    #expect(partly.contains(left("groups") + ";"), "\(partly)")
    #expect(partly.contains("nothing opens one later; " + left("operations") + told), "\(partly)")
    #expect(!partly.contains("these among them"), "\(partly)")
  }
  let past = said(keptFrom: hour(4))
  #expect(!past.contains("--from"), "\(past)")
  #expect(
    past.contains(
      "nothing opens one later; the counts it compared are no longer kept, so no command lists these"
    ),
    "\(past)")
}

/// Why a verdict is what it is, or when the deploy is looked at next, in the server's own words.
@Test func eachVerdictSaysWhyItIsWhatItIs() {
  func decided(
    _ verdict: Verdict, _ found: [RuleCount] = [], unsymbolicated: Unsymbolicated = .none,
    pendingReports: Int = 0
  ) -> Verification {
    .decided(
      verdict: verdict,
      evidence: evidence(unsymbolicated, pendingReports: pendingReports),
      found: Found(regressions: [], counts: found))
  }
  /// The state that a look which worked leaves, its next one an hour later unless one failed since.
  func watching(
    _ look: Evidence, waitsFor: [Int64] = [], leftOut: NewErrorsLeftOut = .none,
    next: Timestamp = hour(4)
  ) -> Verification {
    .watching(
      nextLookAt: next, waitsFor: waitsFor.map { FindingID(rawValue: $0) },
      newErrorsLeftOut: leftOut, lastLook: look)
  }
  let lacked = Unsymbolicated(errors: 3, missing: [DebugID(kind: .elf, id: "c0ffee")])
  let failed =
    "each look since then failed, and the server's journal says why in its lines verify: failed"
  let daily =
    "the daily pass opens those that go on, and only while the project has fewer than 3 untracked findings open"
  // the minutes of the look and as many before the deploy
  let compared =
    "--project shop --service ios --from 2026-12-10T18:58:00Z --to 2026-12-11T00:59:00Z"
  let why: [(Verification, String)] = [
    (.made(firstLookAt: hour(1)), "watching", "no look yet; next look 2026-12-10T22:59:00Z"),
    (
      watching(evidence(.none, pendingReports: 3)), "watching",
      "at its last look, 2026-12-11T00:59:00Z, it had 60 sessions sampled of the 100 its verdict needs, and 3 reports "
        + "still to be read, which it waits for; next look 2026-12-11T01:59:00Z"
    ),
    (
      watching(evidence(.none, after: 120), waitsFor: [4, 7]), "watching",
      "at its last look, 2026-12-11T00:59:00Z, it had 120 sessions sampled of the 100 its verdict needs; next look "
        + "2026-12-11T01:59:00Z; held back to judge the fixes of findings 4, 7"
    ),
    (
      watching(evidence(.none, of: .server(.windowStillOpen))), "watching",
      "at its last look, 2026-12-11T00:59:00Z, it had 60 root operations sampled of the 100 a pass needs at its "
        + "window's end; next look 2026-12-11T01:59:00Z"
    ),
    (
      watching(
        evidence(.none), leftOut: NewErrorsLeftOut(crashesAndHangs: 30, loggedErrors: 250)),
      "watching",
      "at its last look, 2026-12-11T00:59:00Z, it had 60 sessions sampled of the 100 its verdict needs; next look "
        + "2026-12-11T01:59:00Z; its last look left newError:280 with no finding: \(daily); "
        + "vigil groups \(compared) lists these among them"
    ),
    // a look that failed puts the next one off, and keeps what the last that worked had
    (
      watching(evidence(.none), next: hour(6)), "watching",
      "at its last look that worked, 2026-12-11T00:59:00Z, it had 60 sessions sampled of the 100 its verdict needs; "
        + "\(failed); next look 2026-12-11T03:59:00Z"
    ),
    (
      .made(firstLookAt: hour(2)), "watching",
      "no look has worked since its deploy; \(failed); next look 2026-12-10T23:59:00Z"
    ),
    (decided(.pass), "pass", "-"),
    (
      decided(
        .regressed,
        [
          RuleCount(rule: .newError, found: 2, leftOut: 0),
          RuleCount(rule: .crashRate, found: 1, leftOut: 0),
        ]), "regressed", "found crashRate:1,newError:2"
    ),
    (
      decided(
        .regressed,
        [
          RuleCount(rule: .newError, found: 300, leftOut: 280),
          RuleCount(rule: .errorRate, found: 21, leftOut: 1),
          RuleCount(rule: .failureRate, found: 22, leftOut: 2),
          RuleCount(rule: .duration, found: 23, leftOut: 3),
          RuleCount(rule: .volume, found: 20, leftOut: 0),
        ]), "regressed",
      "found duration:23,errorRate:21,failureRate:22,newError:300,volume:20; "
        + "its verdict left errorRate:1,newError:280 with no finding: \(daily); vigil groups \(compared) lists these "
        + "among them; its verdict left failureRate:2 with no finding: \(daily); vigil operations \(compared) lists these "
        + "among them; its verdict left duration:3 with no finding: nothing opens one later; vigil operations \(compared) "
        + "lists these among them, a slower one by this release's p95 over that of the releases before it, one used less "
        + "by its fewer runs"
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
      .decided(
        verdict: .inconclusive(reason: .tooFewBefore), evidence: evidence(.none, before: 40),
        found: .nothing),
      "inconclusive",
      "40 before it of the 100 sessions sampled a comparison needs"
    ),
    (
      decided(.inconclusive(reason: .unsymbolicated), unsymbolicated: lacked), "inconclusive",
      "3 errors in its window lacked a symbol file, \(orOnAFullDay): vigil brief --id setup-shop"
    ),
    (
      decided(
        .inconclusive(reason: .unsymbolicated),
        unsymbolicated: Unsymbolicated(errors: 3, missing: [])), "inconclusive",
      "3 errors in its window are in no group, as the project's day had made its 1000 new groups"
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

/// The unsymbolicated errors of a week outlast the gap their files were: once none is missing the setup brief says
/// nothing of them, so the line names no brief and says when it goes. A file that was there and could not be read is no
/// gap, and may leave later crashes unread too until that is mended, so where there is one the line names the report that
/// says why.
@Test func unsymbolicatedErrorsNameTheReportThatSaysWhyAFileCouldNotBeRead() {
  let place = StatusPlace(project: "shop", service: "api")
  func line(
    _ files: Int = 5, isAtLeast: Bool = false, awaited: Int, unreadable: ReportID? = nil
  ) -> String {
    let named = (1...min(files, maxMissingListed)).map { DebugID(kind: .elf, id: "file\($0)") }
    let week = UnsymbolicatedWeek(
      errors: 7, missing: LackedFiles(named, of: files, isAtLeast: isAtLeast), awaited: awaited,
      lastMinute: now.minute - 1, newestUnreadable: unreadable, areReleasesUnread: false)
    let answer = text([.unsymbolicated(place, week)], [])
    return answer.split(separator: "\n").last.map(String.init) ?? ""
  }
  #expect(
    line(awaited: 1)
      == #"unsymbolicated shop api "elf file1","elf file2","elf file3" in no group and no finding: 7 errors of 7 days, "#
      + "which lacked 5 symbol files (\(orOnAFullDay)), the first of them named, those still missing first, 1 still missing: vigil brief "
      + "--id setup-shop lists those among the first 1000 debug ids of their release, each with its step, as many as a "
      + "brief holds")
  // some missing and some not, however few
  let fewer = line(2, awaited: 1)
  #expect(
    fewer.contains(
      "lacked 2 symbol files (\(orOnAFullDay)), those still missing first, 1 still missing: "),
    "\(fewer)")
  #expect(!line(awaited: 5).contains("those still missing first"), "all of them are missing")
  let settled = line(awaited: 0)
  #expect(!settled.contains("vigil brief"), "\(settled)")
  let missing =
    "none is missing now, as each was uploaded, before these errors or since, or its binary declared symbol-less"
  let goes = ". These errors stay unread, and this line goes at 2026-12-17T21:59:00Z"
  #expect(settled.hasSuffix(missing + goes), "\(settled)")
  let unreadable =
    ". A file that was there could not be read, and until that is mended it may leave its release's later crashes unread "
    + "too: vigil report --id 7, the newest error it left unread, says why (does_not_parse, has_no_slice_of_its_id or "
    + "past_its_budget)"
  let there = line(awaited: 0, unreadable: ReportID(rawValue: 7))
  #expect(there.hasSuffix(missing + unreadable + goes), "\(there)")
  // of files still missing beside one that could not be read, the line leads to both
  let both = line(awaited: 1, unreadable: ReportID(rawValue: 7))
  #expect(
    both.hasSuffix(
      "of their release, each with its step, as many as a brief holds"
        + unreadable), "\(both)")
}

/// An error that lacked more files than its row names leaves the count the least there are, however many files the other
/// rows name; and that none of the named is missing says nothing of the rest. A count that is exact is said as it is.
@Test func whatIsKnownOfTheFilesACutRowLackedIsSaidAsTheLeast() {
  func line(_ files: Int, isAtLeast: Bool, awaited: Int) -> String {
    let named = (1...maxMissingListed).map { DebugID(kind: .elf, id: "file\($0)") }
    let week = UnsymbolicatedWeek(
      errors: 7, missing: LackedFiles(named, of: files, isAtLeast: isAtLeast), awaited: awaited,
      lastMinute: now.minute - 1, newestUnreadable: nil, areReleasesUnread: false)
    return text([.unsymbolicated(StatusPlace(project: "shop", service: "api"), week)], [])
  }
  let some = line(30, isAtLeast: true, awaited: 20)
  #expect(
    some.contains(
      "which lacked at least 30 symbol files (\(orOnAFullDay)), the first of them named, those still missing first, and some lacked "
        + "files that vigil has no name of, at least 20 still missing: vigil brief --id setup-shop lists those"
    ), "\(some)")
  let none = line(30, isAtLeast: true, awaited: 0)
  #expect(
    none.contains(
      "which lacked at least 30 symbol files (\(orOnAFullDay)), the first of them named, and some lacked files that vigil has no "
        + "name of: none that vigil has the name of is missing now, as each was uploaded, before these errors or since, or its "
        + "binary declared symbol-less. These errors stay unread"
    ),
    "\(none)")
  for awaited in [0, 25] {
    let exact = line(25, isAtLeast: false, awaited: awaited)
    #expect(
      exact.contains("which lacked 25 symbol files (\(orOnAFullDay)), the first of them named"),
      "\(exact)")
    #expect(!exact.contains("at least"), "\(exact)")
    #expect(!exact.contains("no name of"), "\(exact)")
  }
}

/// The row of one service's newest deploy, by field.
private func row(_ deploy: ComparedDeploy) -> [String] {
  let shop = ProjectStatus(slug: "shop", services: [service(newest: deploy)])
  let line = text([], [shop]).split(separator: "\n").last { $0.hasPrefix("shop ios") } ?? ""
  return line.replacing("\"2.0 (212)\"", with: "2.0").split(separator: " ").map(String.init)
}

/// A side with nothing to count is said to be, never written as no value, and errors where nothing was sampled are
/// counted: they have no rate.
@Test func aSideThatHeldNothingIsNoneAndItsErrorsAreCounted() throws {
  let nothing = side(0, failed: nil)
  let row = row(deploy(before: nothing, after: side(0, errors: 3, failed: 0.25)))
  #expect(row[5...8] == ["none>none", "none>none", "none>3_errors", "none>25%"], "\(row)")
  let isNew = deploy(moved: try moved("checkout", isNew: true))
  let shop = ProjectStatus(slug: "shop", services: [service(newest: isNew)])
  let answer = text([], [shop])
  #expect(
    answer.hasSuffix("\nshop ios \"checkout\" none>1000/1000 none>10% none>994.6ms"), "\(answer)")
}

/// Counts are swept after `keptDays`, and a deploy never: beside a time before it that is not all there it is compared
/// with nothing, and nothing of it is said to have moved.
@Test func aDeployWhoseTimeBeforeIsNotKeptIsNotCompared() {
  var old = deploy(
    .decided(verdict: .pass, evidence: evidence(.none), found: .nothing), previousWithin: now)
  old.comparison = nil
  let shop = ProjectStatus(slug: "shop", services: [service(newest: old)])
  let answer = text([], [shop])
  #expect(
    row(old)[3...] == [
      "2026-12-10T21:59:00Z", "pass", "not_kept", "not_kept", "not_kept", "not_kept", "-", "-",
    ])
  #expect(
    answer.hasPrefix(
      "status; not_kept: the time before the newest deploy of 1 service is older than the counts kept, so nothing is "
        + "compared\n"), "\(answer)")
}

/// Two deploys within a window: the time before the newest holds the other's rollout, not one release's steady state.
@Test func aTimeBeforeThatHoldsAnotherDeploySaysSo() {
  let row = row(
    deploy(
      .decided(verdict: .pass, evidence: evidence(.none), found: .nothing),
      previousWithin: now.adding(-3_600_000_000)))
  #expect(
    row.dropFirst(10).joined(separator: " ")
      == "a holds the deploy before it too, at 2026-12-10T20:59:00Z", "\(row)")
}

/// A service whose operations were not read says so, where a dash alone would read as one that ran none.
@Test func operationsNotReadAreSaidToBe() {
  let unread = deploy(areOperationsRead: false)
  let projects = [ProjectStatus(slug: "shop", services: [service(newest: unread)])]
  #expect(row(unread)[8] == "unread")
  let said =
    "unread: too many operations to read at once, so those of 1 service are not compared"
  #expect(
    text([], projects).contains("\(said), and vigil status --project <project> reads one project's")
  )
  #expect(text([], projects, of: "shop").contains(said))
}

/// A call reads the newest releases of a service for gaps, and says of how many it did not.
@Test func theReleasesThatNoGapWasReadOfAreCounted() {
  func said(_ unread: Int) -> String {
    statusText(ServerStatus(lines: [], projects: [], releasesUnread: unread), of: nil)
  }
  #expect(
    said(5_800).contains(
      "; gaps are read of the newest 200 releases of a service that are registered or a server's, and of 200 that nobody "
        + "registered, those with 3 installs or more first, then the newest: 5800 others are not read, so what they lack is in no gap, and no "
        + "unregistered or tooManyDebugIDs line names them"),
    "\(said(5_800))")
  #expect(!said(0).contains("gaps are read"))
}

/// A release's missing files are counted no further than to know that there are more than a brief lists.
@Test func theGapsOfAStatusLineMayBeAtLeastAsMany() {
  let line = StatusLine.setupGap(
    StatusPlace(project: "shop", service: nil), gaps: 21, isAtLeast: true)
  let status = statusText(ServerStatus(lines: [line], projects: [], releasesUnread: 0), of: nil)
  #expect(status.contains(" at least 21 gaps of the release steps: "), "\(status)")
}
