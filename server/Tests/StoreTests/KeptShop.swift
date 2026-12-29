import Domain
import Foundation
import OneSQLite
import Testing
import VigilHarness

@testable import Store

/// Round which all of the shop stands.
let noonOfTheShop = Timestamp(rawValue: 1_765_454_400_000_000)
private let noon = noonOfTheShop
let aSecond: Int64 = 1_000_000
let anHour: Int64 = 3600 * aSecond
/// When a look judges what was lost and awaited: after all that is kept.
let aDayLater = noonOfTheShop.adding(24 * anHour)
/// When the minute's look before that one was made: long enough ago for a run that it knew of to be looked at (`waitForAnError`), and not so long that
/// vigil was away since (`awayAfter`), by which nothing that was lost would have been heard to be.
let theMinuteBefore = aDayLater.adding(-2 * waitForAnError)

func sha(_ number: Int) -> CommitSHA {
  let digits = String(number, radix: 16)
  return CommitSHA(rawValue: String(repeating: "0", count: 40 - digits.count) + digits)
}

/// On which days the kept releases were named last, and whether they went live: how many of them a read of the releases goes through.
enum ReleasesNamed: String, CaseIterable {
  case twentyFiveADay
  case allOnOneDay
  case allOnOneDayAndNoneIsLive

  /// How many days before the newest one the release of a number was named, of so many: a later one is named no earlier.
  fileprivate func daysAgo(of kept: Int) -> SQL {
    self == .twentyFiveADay ? "(\(kept) - value) / 25" : "0"
  }
  fileprivate var liveAt: Timestamp? { self == .allOnOneDayAndNoneIsLive ? nil : noon }
}

/// Which processes of the shop a look is to find lost, a page of each: by whether another came in their place, and by what else lived.
enum LostOnes: String, CaseIterable {
  /// Killed, each before the next one started, and nothing else lived until `aliveFrom`.
  case killedAlone
  case killedBesideOthers
  case silentAlone
  case silentBesideOthers

  static let aPage = 100

  /// The host of one of them, which it has for itself but for those that are kept.
  func host(_ number: Int) -> String { "of \(self) \(number)" }
  /// `host` of the process that is kept as the one of `value`, a page of each order after the other.
  fileprivate static let hostOfAKeptOne: SQL = {
    let orders = allCases.enumerated().reduce("" as SQL) { orders, one in
      "\(sql: orders) WHEN \(one.offset) THEN \("of \(one.element) ")"
    }
    return
      "CASE value / \(aPage) % \(allCases.count)\(sql: orders) END || value % \(aPage)"
  }()

  var wereKilled: Bool { self == .killedAlone || self == .killedBesideOthers }
  /// The last sign of the first of them. The next one's is ten seconds later.
  var firstLost: Timestamp {
    switch self {
    case .killedAlone: noon.adding(3600 * aSecond)
    case .silentAlone: noon.adding(5400 * aSecond)
    case .killedBesideOthers: noon.adding(9000 * aSecond)
    case .silentBesideOthers: noon.adding(10800 * aSecond)
    }
  }
}

/// A kind of the processes that are kept: how each lived, by its number `value` from 1 on. All of them stopped, or a look has judged them.
private struct KeptLives {
  let name: String
  let host: SQL
  let startedAt: SQL
  let lastAt: SQL
  /// `NULL` for one that a look judged.
  let stoppedAt: SQL

  init(
    _ name: String, on host: SQL = "'web ' || value % 100", from startedAt: SQL, to lastAt: SQL,
    stoppedAt: SQL? = nil
  ) {
    self.name = name
    self.host = host
    self.startedAt = startedAt
    self.lastAt = lastAt
    self.stoppedAt = stoppedAt ?? lastAt
  }

  /// In every place that a life can have towards the lost ones.
  static let all: [KeptLives] = {
    let at = noon.rawValue
    let (alone, silent) = (
      LostOnes.killedAlone.firstLost.rawValue, LostOnes.silentAlone.firstLost.rawValue
    )
    // at the last sign of the first lost one of a page itself, and after it
    let atALoss: SQL = "CASE value % 2 WHEN 0 THEN \(alone) ELSE \(silent) END + value / 2"
    return [
      KeptLives(
        "short", from: "\(at) - (value + 1) * 30 * \(aSecond)",
        to: "\(at) - value * 30 * \(aSecond)",
        stoppedAt: "NULL"),
      KeptLives(
        "long", from: "\(at) - 3 * \(anHour) - value * 10 * \(aSecond)",
        to: "\(at) - value * 10 * \(aSecond)"),
      KeptLives(
        "from a thousand years ago", from: "\(at) - 1000 * 8766 * \(anHour) + value",
        to: "\(at) - value * \(aSecond)"),
      KeptLives(
        "with a sign after the stop", from: "\(at) - 2 * \(anHour) - value * \(aSecond)",
        to: "\(at) - value", stoppedAt: "\(at) - \(anHour) - value * \(aSecond)"),
      KeptLives(
        "alive", from: "\(at) + 2 * \(anHour) - value", to: "\(at) + 4 * \(anHour) + value"),
      KeptLives(
        "later", from: "\(at) + 6 * \(anHour) + value * \(aSecond)",
        to: "\(at) + 6 * \(anHour) + value * \(aSecond) + 1000"),
      KeptLives("of no length", from: atALoss, to: atALoss),
      KeptLives(
        "that stopped before the start", from: atALoss, to: atALoss,
        stoppedAt: "\(at) - 5 * \(anHour) - value"),
      KeptLives(
        "long before on a lost one's host", on: LostOnes.hostOfAKeptOne,
        from: "\(at) - 2 * \(anHour) - value * \(aSecond)",
        to: "\(at) - 2 * \(anHour) - value * \(aSecond) + 1000"),
      // so long after each loss that none of them came in the place of a silent one
      KeptLives(
        "long after on a lost one's host", on: LostOnes.hostOfAKeptOne,
        from: "\(at) + 7 * \(anHour) + value * \(aSecond)",
        to: "\(at) + 7 * \(anHour) + value * \(aSecond) + 1000"),
    ]
  }()

  /// So many of the kind, and as many of a debug build.
  func rows(of service: ServiceID, release: ReleaseID) -> SQL {
    """
    SELECT \(service.rawValue), \(name) || ' ' || value || CASE counts WHEN 0 THEN ' of a debug build' ELSE '' END,
    \(sql: host), \(release.rawValue), \(sql: startedAt) AS started_at, \(sql: lastAt) AS last_at, \(sql: stoppedAt) AS stopped_at,
    counts, \(sql: stoppedAt) IS NULL, 0 FROM numbers CROSS JOIN builds
    """
  }
}

/// A server with so many of each thing that is kept: releases, marked problems, fixes, absences, processes, runs, and hours of counts.
struct KeptShop: Sendable {
  var store: Store
  let project: ProjectID
  let api: StoredService
  /// The last that is live, and holds no fix.
  let release: ReleaseID
  /// An open problem, that a mark or a dismissal is of.
  let open: ProblemID
  /// The commit of a fix that no release holds yet.
  let fix = sha(1)

  /// `marked` is how many marked problems there are, where they are not as many as the rest.
  init(_ store: Store, keeping kept: Int, marked: Int? = nil, _ named: ReleasesNamed) async throws {
    self.store = store
    let numbers = try storedJSON(Array(1...kept))
    (project, api, release, open) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let release = try tx.ensureRelease(
        service: api.id, version: "c1", build: "", at: noon.adding(-anHour))
      try tx.db.execute(
        """
        INSERT INTO releases (service_id, version, build, made_day, seen_day, live_at, registered_at, commits)
        SELECT \(api.id.rawValue), 'kept ' || value, '', \(noon.day) - \(sql: named.daysAgo(of: kept)),
        \(noon.day) - \(sql: named.daysAgo(of: kept)),
        \(named.liveAt?.rawValue), \(noon.rawValue), json_array(printf('%040x', 1000000 + value)) FROM json_each(\(numbers))
        """)
      // long before what is judged, at noon, while the silent ones were lost, and after
      try tx.db.execute(
        """
        INSERT INTO absences (project_id, from_at, to_at)
        SELECT CASE WHEN numbers.value % 2 THEN \(project.rawValue) END, times.value + numbers.value, times.value + numbers.value + 1
        FROM json_each(\(numbers)) AS numbers CROSS JOIN
        json_each(\(try storedJSON([
          noon.adding(-10 * anHour), noon, LostOnes.silentAlone.firstLost, noon.adding(10 * anHour),
        ].map(\.rawValue)))) AS times
        """)
      let lives = KeptLives.all.map { $0.rows(of: api.id, release: release) }
      try tx.db.execute(
        """
        WITH numbers AS MATERIALIZED (SELECT value FROM json_each(\(numbers))), builds (counts) AS (VALUES (1), (0))
        INSERT INTO instances (service_id, instance, host, release_id, started_at, last_at, stopped_at, counts, is_judged,
        life_node)
        \(sql: lives.dropFirst().reduce(lives[0]) { "\(sql: $0) UNION ALL \(sql: $1)" })
        """)
      try tx.putMadeLivesUnderTheirNodes()
      let flow = try tx.runName("order", kind: .flow, of: api.id)
      let ok = try tx.runEnd(of: flow, part: "", outcome: .ok, word: "")
      try tx.db.execute(
        """
        INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, ok_duration_bucket, database_us, outside_us, calls, trace_id, span_id,
        before, caller, counts) SELECT \(api.id.rawValue), \(release.rawValue), \(ok.rawValue), 'kept 1',
        \(noon.rawValue) - value * 60000000, 5, \(durationBucket(of: 5)), 1, 1, '[]', zeroblob(16), zeroblob(8), '[]', 'device:1', 1 FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO run_hours (end_id, release_id, hour, runs, durations) SELECT \(ok.rawValue), \(release.rawValue), \(noon.hour) - value, 1,
        \(try storedJSON(oneRun)) FROM json_each(\(numbers))
        """)
      func opened(_ host: String) throws -> ProblemID {
        let opened = try tx.found(
          .restarted(api.id, host: SentText(host)), by: .restarted, title: SentText(host), of: api,
          in: release, at: noon
        ) { .restarted(ProblemFacts.Restart(lastSign: noon, startedAt: noon)) }
        return try #require(opened?.problem)
      }
      let markedProblem = try opened("marked")
      try tx.markFixed(
        try #require(try tx.read.problem(markedProblem)), by: sha(1), who: "claude", at: noon)
      let open = try opened("open")
      try tx.db.execute(
        """
        INSERT INTO problems (project_id, cause, service_id, release_id, title, rules, facts, opened_at, state, state_since, mark, found,
        found_from, found_at) SELECT project_id, replace(cause, '"marked"', '"kept ' || value || '"'), service_id, release_id, 'kept ' || value,
        rules, facts, opened_at, state, state_since, replace(mark, \(sha(1).rawValue), printf('%040x', 2000000 + value)), found, found_from,
        found_at FROM problems CROSS JOIN json_each(\(try storedJSON(Array(1...(marked ?? kept))))) WHERE problems.id = \(markedProblem.rawValue)
        """)
      // those the problems are marked with, which no release holds yet, and as many that no problem is marked with now, which one holds
      try tx.db.execute(
        """
        INSERT INTO fixes (service_id, commit_sha) SELECT service_id, \(sql: commitOfTheFix) FROM problems WHERE mark IS NOT NULL
        ON CONFLICT DO NOTHING
        """)
      try tx.db.execute(
        """
        INSERT INTO fixes (service_id, commit_sha) SELECT \(api.id.rawValue), printf('%040x', 3000000 + value) FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO fix_releases (fix_id, release_id) SELECT fixes.id, releases.id FROM fixes JOIN releases ON releases.version = 'kept 1'
        WHERE fixes.commit_sha >= printf('%040x', 3000001)
        """)
      return (project, api, release, open)
    }
  }
}

/// The trace of a run that a statement makes as the one of `number`: one that no other has and that is past every one there is, so that a seek of it
/// ends at the same place each time.
func nextTrace(_ number: SQL) -> SQL {
  "unhex(printf('%032x', (SELECT MAX(id) FROM runs) + \(sql: number)))"
}

/// The durations of one run.
let oneRun: RunDurations = {
  var durations = RunDurations()
  durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
  return durations
}()

extension KeptShop {
  /// Has a process of the shop's release give its last sign at noon.
  func lose(_ instance: String) async throws {
    _ = try await store.write { tx in
      try tx.sawInstance(
        instance, host: "lost", of: api.id, release: release, startedAt: noon.adding(-anHour),
        stoppedAt: nil, counts: true, at: noon)
    }
  }

  /// Has a page of processes give their last signs, each on a host that no other of them is on, where the next one starts if it was killed.
  func lose(_ which: LostOnes) async throws {
    try await store.write { tx in
      for number in 0..<LostOnes.aPage {
        let (name, host) = ("\(which) \(1000 + number)", which.host(number))
        let last = which.firstLost.adding(Int64(number) * 10 * aSecond)
        try tx.sawInstance(
          name, host: host, of: api.id, release: release, startedAt: last.adding(-5 * aSecond),
          stoppedAt: nil, counts: true, at: last)
        guard which.wereKilled else { continue }
        let stopped = last.adding(1000)
        try tx.sawInstance(
          "after \(name)", host: host, of: api.id, release: release, startedAt: last.adding(1),
          stoppedAt: stopped, counts: true, at: stopped)
      }
    }
  }

  /// Makes the runs that the next look at runs is to look at, all of them and no other, with `minute` for the last look, which knew of them.
  func haveLookedAtNext(
    since minute: Timestamp = noon, _ make: @Sendable (WriteTx) throws -> Void
  ) async throws {
    try await store.write { tx in
      _ = try tx.beginMinute(at: minute, isTheFirst: true, refused: [])
      try tx.db.execute("UPDATE looks SET runs_through = runs_next")
      try make(tx)
      _ = try tx.lookAtRuns(at: minute)
    }
  }

  /// So many runs of a flow more: five refusals of the one caller are one too many, and `receipt` is to follow an `ok` of `order`.
  func run(
    _ flow: String, _ outcome: RunOutcome, word: String = "", times: Int = 1,
    at time: Timestamp = noon, in tx: WriteTx
  ) throws {
    let name = try tx.runName(flow, kind: .flow, of: api.id)
    let end = try tx.runEnd(of: name, part: "", outcome: outcome, word: word)
    try tx.db.execute(
      """
      INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, ok_duration_bucket, database_us, outside_us, calls, trace_id, span_id,
      before, subject, caller, counts) SELECT \(api.id.rawValue), \(release.rawValue), \(end.rawValue), 'kept 1', \(time.rawValue), 5,
      \(outcome == .ok ? durationBucket(of: 5) : nil), 1, 1, '[]', \(sql: nextTrace("value")), zeroblob(8), '[]', 'order:1', 'often', 1 FROM json_each(\(try storedJSON(Array(1...times))))
      """)
  }

  /// A batch's sign of a process at `aDayLater`.
  func sign(of instance: String, startedAt: Timestamp, in tx: WriteTx) throws {
    try tx.sawInstance(
      instance, host: "of the sign", of: api.id, release: release, startedAt: startedAt,
      stoppedAt: nil, counts: true, at: aDayLater)
  }

  /// `count` runs of `order` at noon, of one subject, that a flow was to follow within a minute.
  func awaited(_ count: Int, followedBy follower: String, subject: String) async throws
    -> [AwaitedRun]
  {
    try await store.write { tx in
      let order = try tx.runName("order", kind: .flow, of: api.id)
      try tx.db.execute(
        """
        INSERT INTO awaited (name_id, release_id, flow, subject, at, within_seconds, due_at)
        SELECT \(order.rawValue), \(release.rawValue), \(follower), \(subject), \(noon.rawValue), 60, \(noon.rawValue)
        FROM json_each(\(try storedJSON(Array(1...count))))
        """)
      return try tx.read.awaitedRuns(dueAt: noon, after: nil, limit: count)
    }
  }

  /// A page of runs as a look a day later judges them, all of which come to `wanted`.
  func judgedPage(
    followedBy follower: String, subject: String, at now: Timestamp = aDayLater,
    comeTo wanted: @Sendable (AwaitedRunIs) -> Bool
  ) async throws -> [JudgedRun] {
    let runs = try await awaited(100, followedBy: follower, subject: subject)
    let judged = try await store.read { tx in try runs.map { try tx.judge($0, at: now) } }
    try #require(judged.count == 100)
    try #require(judged.allSatisfy { wanted($0.cameTo) })
    return judged
  }

  /// A flow that is refused in the release: the cause of a rise of it.
  func refusals(_ name: String) async throws -> Cause {
    try await store.write { tx in
      let id = try tx.runName(name, kind: .flow, of: api.id)
      _ = try tx.runEnd(of: id, part: "", outcome: .refused, word: "full")
      return .end(id, .refused, word: SentText("full"))
    }
  }

  /// Says of each release of the service that it holds the fix of the problem.
  func haveEveryRelease(holdTheFixOf problem: ProblemID, in tx: WriteTx) throws {
    try tx.db.execute(
      """
      INSERT INTO fix_releases (fix_id, release_id) SELECT \(sql: idOfTheFix(of: problem)), id FROM releases
      WHERE service_id = \(api.id.rawValue) ON CONFLICT DO NOTHING
      """)
  }

  /// A problem that is marked fixed, whose fix every release holds.
  func marked() async throws -> StoredProblem {
    try await store.write { tx in
      let problem = try #require(try tx.read.problem(open))
      try tx.markFixed(problem, by: fix, who: "claude", at: noon)
      try haveEveryRelease(holdTheFixOf: open, in: tx)
      return try #require(try tx.read.problem(open))
    }
  }

  /// `count` groups of errors that no problem is of, as a batch has counted them.
  func groups(_ count: Int) async throws -> [GroupID] {
    try await store.write { tx in
      let day = ArrivalDay(service: api.id, sender: .server, at: noon)
      return try (0..<count).map { number in
        let group = try #require(
          try tx.group(
            fingerprint: "\(number)", title: "\(number)", outcome: .loggedError, isAWarning: false,
            release: release, on: day))
        _ = try tx.countEvents(1, in: group, release: release, at: noon, on: day)
        return group
      }
    }
  }

  /// `count` runs that failed, each with a word of its own.
  func failures(_ count: Int, in tx: WriteTx) throws {
    let pay = try tx.runName("pay", kind: .flow, of: api.id)
    for number in 0..<count {
      let end = try tx.runEnd(of: pay, part: "", outcome: .failed, word: "error \(number)")
      try tx.db.execute(
        """
        INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, database_us, outside_us, calls, trace_id, span_id,
        before, counts) VALUES (\(api.id.rawValue), \(release.rawValue), \(end.rawValue), 'kept 1', \(noon.rawValue), 5, 1, 1, '[]',
        \(sql: nextTrace("1")), zeroblob(8), '[]', 1)
        """)
    }
  }
}

/// A shop in a store of its own, whose statements nothing else notes.
func withShop<Answer: Sendable>(
  keeping kept: Int, releases named: ReleasesNamed = .twentyFiveADay,
  _ body: @Sendable (KeptShop) async throws -> Answer
) async throws -> Answer {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let answer = try await body(try await KeptShop(store, keeping: kept, named))
    try await store.close()
    return answer
  }
}
