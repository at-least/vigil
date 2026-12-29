import Domain
import Foundation
import Reports
import Testing

@testable import Ingest
@testable import Service
@testable import Store

// What a shop's server and its app send, as their plans, for the tests of what opens a problem.

/// The start of a day.
let morning = Timestamp(rawValue: 1_765_411_200_000_000)
let aSecond: Int64 = 1_000_000
let aMinute = 60 * aSecond
let anHour = 60 * aMinute
let aDay = 24 * anHour

/// The project of `withService`.
let theShop = ProjectID(rawValue: 1)

/// The id of a trace or a span of the number.
func id(_ number: Int, bytes: Int) -> Data {
  Data((0..<bytes).reversed().map { $0 < 8 ? UInt8(truncatingIfNeeded: number >> ($0 * 8)) : 0 })
}

/// A run of the server's, a flow's unless another kind is given: its trace is of its number and its span is 1, but where it ran inside
/// another.
func ran(
  _ name: String, _ outcome: RunOutcome = .ok, _ word: String = "", kind: RunKind = .flow,
  at time: Timestamp, trace: Int, span: Int = 1, inside parent: Int? = nil, ms: Int64 = 20,
  caller: String? = nil, subject: String? = nil, part: String = ""
) -> PlannedRun {
  PlannedRun(
    kind: kind, name: name, part: part, outcome: outcome, word: word, at: time,
    durationMicroseconds: ms * 1_000, databaseMicroseconds: 0, outsideMicroseconds: 0, calls: [],
    detail: nil, caller: caller, subject: subject, requestID: nil, traceID: id(trace, bytes: 16),
    spanID: id(span, bytes: 8), parentSpanID: parent.map { id($0, bytes: 8) }, before: [])
}

/// An error that the server logged in the function, which is its group.
func logged(
  _ function: String, _ severity: Severity = .error, at time: Timestamp, trace: Int? = nil,
  key: String = UUID().uuidString
) -> PlannedReport {
  PlannedReport(
    kind: .loggedError, release: ReleaseName(version: "", build: ""), dedupeKey: key, at: time,
    content: .logged(
      LoggedError(
        atMilliseconds: time.milliseconds, severity: severity, message: function, count: 1,
        site: .swift(SourceFrame(fileID: "Shop/Orders.swift", function: function, line: 1)))),
    traceID: trace.map { lowercaseHex(id($0, bytes: 16)) }, spanID: nil, requestID: nil,
    attributes: [],
    before: [])
}

/// A process of the shop's server.
struct ShopProcess {
  var release = "c1"
  var instance = "i1"
  var host = "web-1"
  var startedAt = morning.adding(-aMinute)

  func sent(
    _ runs: [PlannedRun] = [], errors: [PlannedReport] = [], more: [MoreErrors] = [],
    rules: [PlannedRule] = [], stoppedAt: Timestamp? = nil, id: String = UUID().uuidString
  ) -> PlannedBatch {
    let release = ReleaseName(version: release, build: "")
    return PlannedBatch(
      batchID: id, service: "shop-api", release: release, counts: true, instance: instance,
      sender: .server(PlannedProcess(host: host, startedAt: startedAt, stoppedAt: stoppedAt)),
      runs: runs,
      reports: errors.map {
        var report = $0
        report.release = release
        return report
      }, moreErrors: more, rules: rules, leftOut: LeftOut())
  }
}

/// What the app sends of an install: `launches` where the batch is the first of a launch.
func phone(
  _ runs: [PlannedRun] = [], crashes: [PlannedReport] = [], install: String = "p1",
  version: String = "1", launched: Timestamp? = nil, id: String = UUID().uuidString
) -> PlannedBatch {
  let release = ReleaseName(version: version, build: "1")
  return PlannedBatch(
    batchID: id, service: "android", release: release, counts: true, instance: install,
    sender: .app(
      PlannedLaunch(
        began: launched,
        launch: ReportLaunch(osVersion: "16", deviceModel: "Pixel 10", appBinaries: []),
        debugIDs: [], mapIDLeftOut: false)),
    runs: runs,
    reports: crashes.map {
      var report = $0
      report.release = release
      return report
    }, moreErrors: [], rules: [], leftOut: LeftOut())
}

/// A crash in the method, whose group needs no symbol file.
func crashed(in method: String, at time: Timestamp) -> PlannedReport {
  PlannedReport(
    kind: .androidExit, release: ReleaseName(version: "", build: ""), dedupeKey: UUID().uuidString,
    at: time,
    content: .file(
      encoded(
        AndroidExit(
          releaseVersion: nil, releaseBuild: nil, reason: 4, status: 0, importance: 100, pssKB: 0,
          rssKB: 0, atMilliseconds: time.milliseconds, description: nil, processName: "p", pid: 1,
          trace: nil,
          javaStackTrace: "java.lang.Error: gone\n\tat app.shop.Cart.\(method)(Cart.kt:8)\n"))),
    traceID: nil, spanID: nil, requestID: nil, attributes: [], before: [])
}

func rule(
  _ flow: String, faults: [String] = [], repeatedAfter: Int = 5, longestSilence: Int64? = nil,
  followedBy: [FollowRule] = []
) -> PlannedRule {
  PlannedRule(
    flow: flow,
    rule: FlowRule(
      faults: faults, repeatedAfter: repeatedAfter, longestSilenceSeconds: longestSilence,
      followedBy: followedBy))
}

/// A problem in a few words: the rules that found it, its state and what it is of.
struct Told: Equatable, CustomStringConvertible {
  var rules: [Rule]
  var state: ProblemState
  var title: String
  var description: String { "\(rules.map(\.rawValue)) \(state) `\(title)`" }

  init(_ rules: Rule..., state: ProblemState = .open, of title: String) {
    (self.rules, self.state, self.title) = (rules, state, title)
  }

  init(_ problem: StoredProblem) {
    (rules, state, title) = (problem.rules, problem.state, problem.title.rawValue)
  }
}

extension Service {
  /// Stores what the shop sent, which arrives at `now`.
  @discardableResult
  func take(_ batch: PlannedBatch, at now: Timestamp) async throws -> StoredBatch {
    try await store(batch, of: theShop, at: now)
  }

  func allProblems() async throws -> [StoredProblem] {
    try await problems(of: theShop, limit: 1_000)
  }

  func told() async throws -> [Told] { try await allProblems().map(Told.init) }

  /// The minute's looks of so many minutes after `now`, as a running vigil makes them; answers the time of the last.
  @discardableResult
  func lookFor(minutes: Int = 3, after now: Timestamp) async throws -> Timestamp {
    var now = now
    for _ in 0..<minutes {
      now = now.adding(aMinute)
      _ = try await lookEachMinute(now: now, isTheFirst: false, wentOn: {})
    }
    return now
  }

  @discardableResult
  func lookHourly(at now: Timestamp) async throws -> Look {
    try await lookEachHour(now: now, wentOn: {})
  }

  /// Registers a release of the server's, or the app's with a build, with its commits, the newest first.
  func release(_ version: String, app: Bool = false, commits: [String]? = nil, at now: Timestamp)
    async throws
  {
    let commits = commits ?? [String(repeating: "0", count: 40)]
    _ = try await register(
      slug: "shop", service: app ? "android" : "shop-api", version: version, build: app ? "1" : "",
      commits: commits.joined(separator: "\n"), now: now)
  }

  /// Has three installs launch a registered version of the app, which is live from then on.
  func goLive(_ version: String, at now: Timestamp) async throws {
    try await release(version, app: true, at: now)
    for install in ["p1", "p2", "p3"] {
      try await take(phone(install: install, version: version, launched: now), at: now)
    }
  }
}

extension WriteTx {
  /// Has the shop's server a problem of a cause that rose, which came to `state`.
  func rose(_ cause: Cause, titled title: String, in state: ProblemState) throws {
    let server = try ensureService(project: theShop, name: "shop-api")
    let release = try ensureRelease(service: server.id, version: "c1", build: "", at: morning)
    let news = try found(
      cause, by: .more, title: SentText(title), of: server, in: release, at: morning
    ) { .more(.init(since: Share(2, of: 2), before: Share(0, of: 2))) }
    let id = try #require(news?.problem)
    try set(state, of: id, at: morning)
  }

  /// Has the servers' day of `now` make all the rows of counts that its runs may, as a batch then finds.
  func fillTheCounts(of project: ProjectID, at now: Timestamp) throws {
    let service = try ensureService(project: project, name: "shop-api").id
    let release = try ensureRelease(service: service, version: "c1", build: "", at: now)
    let day = ArrivalDay(service: service, sender: .server, at: now)
    // each an hour of long ago, a row of its own
    for hour in 0..<maxNewRunCountsPerDay {
      try countLaunch(
        of: release, at: Timestamp(clampingHours: Int64(hour)), isCrashed: false, on: day)
    }
    try #require(try findsTheCountsFull(of: project, sender: .server, at: now))
  }

  /// Has the servers' day of `now` use up what it has for runs that ended `ok`.
  func storeProblemsAlone(of project: ProjectID, at now: Timestamp) throws {
    let day = try read.senderDay(now.day, of: project, sender: .server)
    let reached = try addToDay(
      rows: Int(holding: Double(rowsPerSenderDay) * shareForEverything), bytes: 0, of: project,
      sender: .server, day, at: now)
    try #require(reached == [.problemsAlone])
  }

  /// Has the servers' day of `now` use up all that it has for rows.
  func storeCountsAlone(of project: ProjectID, at now: Timestamp) throws {
    let day = try read.senderDay(now.day, of: project, sender: .server)
    let reached = try addToDay(
      rows: rowsPerSenderDay, bytes: 0, of: project, sender: .server, day, at: now)
    try #require(reached.contains(.countsAlone))
  }
}
