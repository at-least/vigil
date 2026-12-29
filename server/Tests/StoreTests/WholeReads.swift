import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Testing

@testable import Store

/// Runs `body`, and refuses each statement of vigil's that ran on `store` meanwhile and by its plan can read all of a table that
/// grows, or all that one service, release, group or end of a run has of one. So a statement that a test runs is judged with no list
/// that names it. A test's own statement is marked by `ofATest`.
func refusingWholeReads<T>(
  on store: Store, _ body: () async throws -> T
) async throws -> T {
  var ended: Result<T, any Error>?
  let statements = try await statementsThatRan(on: store.database) {
    // a body that runs nothing is no mistake here
    _ = try await store.read { tx in try tx.count("SELECT 0") }
    do { ended = .success(try await body()) } catch { ended = .failure(error) }
  }
  let answer = try #require(ended).get()
  let refused = try statements.filter { !$0.sql.hasSuffix(testsMark.text) }.compactMap {
    statement in
    let sql = asExcused(statement.sql)
    let found = wholeReads(in: sql, plan: try statement.plan)
    return found.isEmpty ? nil : "`\(sql)`, by \(found)"
  }
  guard refused.isEmpty else { throw CanReadAWholeTable(statements: refused) }
  return answer
}

/// The words of a statement as `excuses` has them: one space between two, and `?` for each value.
private func asExcused(_ sql: String) -> String {
  sql.split(whereSeparator: \.isWhitespace).joined(separator: " ").replacing(/:value\d+/, with: "?")
}

/// The statements that `refusingWholeReads` refuses, each with the lines of its plan, both as `excuses` has them.
struct CanReadAWholeTable: Error, CustomStringConvertible {
  var statements: [String]

  var description: String {
    """
    these can read all of a table, or all that one owner has of a large one:
    \(statements.joined(separator: "\n"))
    Give each an index that begins with what it asks by, a time too, in Schema.swift; or write words of the statement and the \
    line into `excuses` in WholeReads.swift with why it reads little; or, where the statement is a test's own, give it by \
    ofATest(…)
    """
  }
}

/// The lines of `plan` that `refusingWholeReads` refuses, as `excuses` has them; `sql` is so too.
func wholeReads(in sql: String, plan: [String]) -> [String] {
  // a plan's lines have no depth here: those after one that begins a subquery are its own, until another begins. How a
  // subquery sorts its rows or puts several queries together begins none
  var isOfEachRow = false
  return plan.compactMap { line in
    // SQLite makes an index of the whole table for this one statement
    if line.utf8.contains(" AUTOMATIC ".utf8) { return line }
    // by the bytes: to Swift a blank and an accent that a name begins with are one Character
    guard line.utf8.starts(with: "SCAN ".utf8) || line.utf8.starts(with: "SEARCH ".utf8) else {
      if line.contains(/^(CORRELATED |(SCALAR|LIST) SUBQUERY |MATERIALIZE |CO-ROUTINE )/) {
        isOfEachRow = line.hasPrefix("CORRELATED ")
      }
      return nil
    }
    guard let step = Step(line, in: sql) else { return nil }
    let isRefused =
      switch step.read {
      case .scan where isOfEachRow: true
      case .scan, .walk, .minOrMax: !step.readsLittle && !isExcused(step, in: sql)
      case .seek(let columns):
        (isOfNoOwner(columns, in: sql) || isOfAllThatAnOwnerHas(step.table, by: columns, in: sql))
          && !step.readsLittle && !isExcused(step, in: sql)
      }
    return isRefused ? step.line : nil
  }
}

/// The tables that do not grow with what is sent, each with why. Every other one does.
private let boundedTables: [String: String] = [
  "projects": "a person makes each",
  "ingest_keys": "a person makes each",
  "api_tokens": "a person makes each",
  "symbolless_binaries": "a person declares each",
  "services": "a project has a few: an app's two, and a server's each by its name",
  "run_names":
    "a service has `maxRunNames` of production's at the most, as many that debug builds alone ran, and `otherRuns`",
  "sender_days": "a project has two rows for each kept day",
  "problems":
    "a project has one for each cause, of which its apps open `maxNewAppProblemsPerDay` a day at the most, swept once nothing of them is met, and its servers a few",
  "fixes": "a service has one for each commit that somebody marked a problem fixed by",
  "fix_releases": "a fix has a row for each release that holds it",
  "absences":
    "vigil's own stops, and of each project at the most one a minute in which the door refused its servers, for the days that are counted",
  "silences":
    "a service has one at the most for each of its processes that was killed or fell silent, for the days that runs are kept",
  "looks": "one row",
]

/// The indexes that hold a few rows of their table alone, however many it has, each with why.
private let smallIndexes: [String: String] = [
  "reports_waiting": "the reports that the worker is yet to read",
  "reports_failed": "the reports whose read failed and is tried again",
  "reports_being_read": "the report that the worker reads now",
  "instances_living": "the processes that live, or that fell silent since the last look",
]

/// The columns by which a table has a few rows, however many it holds, each with why.
private let boundedOwners: [String: (column: String, why: String)] = [
  "release_debug_ids": ("release_id", "a release has `maxDebugIDsPerRelease`"),
  "first_installs": ("release_id", "a release has `installsOfALiveRelease` until it is live"),
  "run_ends": (
    "name_id",
    "a name has one for each part and word of `maxPartsPerName` and `maxWordsPerName`, and as many that debug builds alone met"
  ),
]

/// The columns of which a value is shared by any number of rows: what holds to them alone reads each kept day of these.
private let owners: Set<String> = [
  "project_id", "service_id", "release_id", "group_id", "end_id", "name_id",
]

/// Whether the seek holds to an owner that the statement wants to be none: the reports of no group are those of every project.
private func isOfNoOwner(_ columns: [String], in sql: String) -> Bool {
  columns.contains { owners.contains($0) && sql.contains("\($0) IS NULL") }
}

private func isOfAllThatAnOwnerHas(_ table: String, by columns: [String], in sql: String) -> Bool {
  guard owners.isSuperset(of: columns), !endsAtItsFirstRow(table, by: columns, in: sql),
    !isListedToALimit(table, by: columns, in: sql)
  else { return false }
  let written = sql.firstMatch(of: /^(DELETE FROM|INSERT INTO|UPDATE) "?(\w+)/)
  guard let written else { return true }
  // of a write, a line on a table that it does not name is SQLite's look for the rows that refer to one that goes
  let words = sql.split { !$0.isLetter && !$0.isNumber && $0 != "_" }
  guard words.contains(where: { $0 == table }) else { return false }
  // a page of a deletion takes each row that it reads, as many as its limit; one that asks by a time reads others too
  let isAPage =
    written.output.1 == "DELETE FROM" && written.output.2 == table && sql.contains(" LIMIT ?")
  return !isAPage || asksByATime(sql)
}

/// Whether the statement asks only if the owner has a row, and by nothing that the seek leaves out.
private func endsAtItsFirstRow(_ table: String, by columns: [String], in sql: String) -> Bool {
  sql.matches(of: /EXISTS \(SELECT 1 FROM (\w+) WHERE ([^()]*)\)/).contains {
    $0.output.1 == table && $0.output.2.split(separator: " AND ").count == columns.count
  }
}

/// Whether the statement lists the rows of the owners that it is given, one owner after the other, and ends at a limit: it asks by
/// nothing that the seek leaves out.
private func isListedToALimit(_ table: String, by columns: [String], in sql: String) -> Bool {
  sql.matches(
    of: /AS going CROSS JOIN "?(\w+)"? ON "?\w+"? = going\.value( AND [^()]*)? LIMIT \?\)/
  )
  .contains { found in
    let others = found.output.2.map { $0.split(separator: " AND ").count } ?? 0
    return found.output.1 == table && 1 + others == columns.count
  }
}

/// The tables with rows of a time, which a statement can ask for.
private let tablesOfATime: Set<String> = [
  "reports", "batches", "batch_launches", "runs", "run_hours", "group_hours", "launch_hours",
]

/// Whether the statement asks for the rows of a time, so that a seek by their owner alone reads rows that it then leaves out.
private func asksByATime(_ sql: String) -> Bool {
  sql.contains(/\b(hour|received_at|at)"? (BETWEEN|[<>=])/)
}

private func isExcused(_ step: Step, in sql: String) -> Bool {
  excuses.contains { excuse in
    excuse.line == step.line && excuse.statements.contains(where: sql.contains)
      && (excuse.leavesATimeOut || !tablesOfATime.contains(step.table) || !asksByATime(sql))
  }
}

/// A line of a plan that reads a table.
private struct Step {
  enum Read {
    case scan, minOrMax
    /// By the row's id with one end open: page after page it goes through the whole table, whatever each page leaves out.
    case walk
    /// By the columns of the key that it holds to.
    case seek([String])
  }

  /// As SQLite writes it, but for these: the table by its own name, whatever the statement calls it, and nothing of whether the
  /// index holds all that is read (`COVERING`), which says nothing of how many rows are.
  var line: String
  var table: String
  var read: Read
  var index: String?

  /// Whatever the statement, by what the table, the index or the owner bounds.
  var readsLittle: Bool {
    if boundedTables[table] != nil { return true }
    if let index, smallIndexes[index] != nil { return true }
    guard case .seek(let columns) = read, let owner = boundedOwners[table] else { return false }
    return columns.contains(owner.column)
  }

  /// Nil for a line that reads no table: what a list of the call's own, a CTE or a subquery gave, whose own lines say what
  /// they read, or how rows are sorted or put together.
  init?(_ line: String, in sql: String) {
    guard
      let step = line.firstMatch(
        of: /^(SCAN|SEARCH) ([^\s(]\S*)/.matchingSemantics(.unicodeScalar)),
      !line.contains(" VIRTUAL TABLE "),
      line != "SCAN CONSTANT ROW"
    else { return nil }
    let name = String(step.output.2)
    guard !sql.contains("\(name) AS ("), !sql.contains("\(name) AS MATERIALIZED ("),
      !sql.contains(") AS \(name)")
    else { return nil }
    index = line.firstMatch(of: /INDEX (\w+)/).map { String($0.output.1) }
    let table =
      sql.matches(of: /(\w+)"? AS (\w+)/).first { $0.output.2 == name }
      .map { String($0.output.1) } ?? name
    self.table = table
    self.line =
      "\(step.output.1) \(table)"
      + line[step.range.upperBound...].replacing(" COVERING ", with: " ")
    if step.output.1 == "SCAN" {
      read = .scan
    } else if line.contains(/USING INTEGER PRIMARY KEY \(rowid[<>]\?\)/) {
      read = .walk
    } else if let key = line.firstMatch(of: /\(([^()]+)\)( LEFT-JOIN| EXISTS)?$/) {
      read = .seek(key.output.1.matches(of: /(\w+|<expr>)[=<>]/).map { String($0.output.1) })
    } else {
      read = .minOrMax
    }
  }
}

/// A line of a plan that `refusingWholeReads` lets stand in the statements named, and in no other.
private struct Excuse {
  /// Words of each statement, as `asExcused` has them, which no other one that is planned by this line holds.
  var statements: [String]
  /// As `Step.line` has it.
  var line: String
  /// Why it reads little.
  var why: String
  /// Whether the statement asks by a time that is not in the seek, which `why` tells of too.
  var leavesATimeOut = false
}

/// The end of a page of a project's deletion that takes what refers to the first rows of a table.
private let pageOfWhatRefers =
  "WHERE service_id IN (SELECT id FROM services WHERE project_id = ?) LIMIT ?) LIMIT ?))"
private let whyAPageOfWhatRefersReadsLittle =
  "a page of a project's deletion lists the first rows of the table, as many as its limit"

private let excuses: [Excuse] = [
  Excuse(
    statements: [
      "(SELECT COALESCE(SUM(events), 0) FROM group_hours WHERE group_id = groups.id",
      "AS part, SUM(events) AS events FROM group_hours WHERE group_id = ?",
    ],
    line: "SEARCH group_hours USING PRIMARY KEY (group_id=?)",
    why:
      "an agent asks for a group's events in a window: it has a row an hour of the kept days, and then one a day, in each of the "
      + "releases that met it", leavesATimeOut: true),
  Excuse(
    statements: ["(SELECT MIN(release_id) FROM group_hours WHERE group_id = going.value)"],
    line: "SEARCH group_hours USING PRIMARY KEY (group_id=?)",
    why: "the key is by the release next, so the first of a group's rows is of the first release"),
  Excuse(
    statements: ["SELECT group_id FROM group_hours WHERE release_id = ? LIMIT ?"],
    line: "SEARCH group_hours USING INDEX group_hours_by_release (release_id=?)",
    why: "a page of the sweep lists the groups of a release's first rows, as many as its limit"),
  Excuse(
    statements: [
      "DELETE FROM group_hours WHERE group_id IN (SELECT value FROM json_each(?)) AND release_id = ?"
    ],
    line: "SEARCH group_hours USING PRIMARY KEY (group_id=? AND release_id=?)",
    why:
      "a page of the sweep deletes each row that it reads, of the groups whose rows it has counted"
  ),
  Excuse(
    statements: [pageOfWhatRefers],
    line: "SEARCH groups USING INDEX sqlite_autoindex_groups_1 (service_id=?)",
    why: whyAPageOfWhatRefersReadsLittle),
  Excuse(
    statements: [pageOfWhatRefers],
    line: "SEARCH releases USING INDEX sqlite_autoindex_releases_1 (service_id=?)",
    why: whyAPageOfWhatRefersReadsLittle),
  // the releases of a service: an app's calls make `maxNewReleasesPerDay` a day of those that nobody registered, which are swept,
  // and a server has one for each version that ran
  Excuse(
    statements: [
      "FROM releases CROSS JOIN group_hours ON group_hours.release_id = releases.id",
      "SELECT version, build FROM releases WHERE service_id = ? AND version <> ? ORDER BY id DESC LIMIT 1",
    ],
    line: "SEARCH releases USING INDEX sqlite_autoindex_releases_1 (service_id=?)",
    why: "each release of the service is asked for, each once"),
  Excuse(
    statements: [
      "(registered_at IS NOT NULL OR build = '') ORDER BY seen_day DESC LIMIT ?) AS made",
      "(registered_at IS NOT NULL OR build = '') AND commits IS NOT NULL ORDER BY seen_day DESC LIMIT ?) AS made",
    ],
    line: "SEARCH releases USING INDEX releases_registered (service_id=?)",
    why: "the index has the days in order, so a mark takes the newest `maxReleasesRead` of them"),
  Excuse(
    statements: ["SELECT COALESCE(MAX(id), 0) FROM runs"], line: "SEARCH runs",
    why: "the table is in the order of its ids, so the greatest is its last row's"),
  Excuse(
    statements: ["SELECT id FROM run_ends WHERE id > ? ORDER BY id LIMIT ?"],
    line: "SEARCH run_ends USING INTEGER PRIMARY KEY (rowid>?)",
    why:
      "the sweep looks at each end, as none says that its last run went, and a name has one for each part and word of "
      + "`maxPartsPerName` and `maxWordsPerName` at the most"),
  Excuse(
    statements: ["registered_at IS NULL AND build <> '' AND service_id = ? AND seen_day >= ?"],
    line: "SEARCH releases USING INDEX releases_unregistered_by_day (service_id=?)",
    why:
      "a status asks for those that a call named in the kept days, and the sweep takes the index's others"
  ),
]

/// What the rule refuses and what it lets stand, by lines as SQLite writes them.
@Test func aPlanThatCanReadAWholeTableIsRefused() {
  let read = "SELECT detail FROM runs AS r WHERE r.end_id = ? AND r.at > ?"
  for line in [
    "SCAN runs", "SCAN runs USING INDEX runs_by_time",
    "SEARCH runs USING AUTOMATIC COVERING INDEX (detail=?)", "SEARCH runs",
    // an accent that a name begins with is of one Character with the blank before it
    "SCAN \u{301}runs", "SEARCH runs USING AUTOMATIC \u{301}INDEX (detail=?)",
    // the time that it asks by reached no index
    "SEARCH runs USING INDEX runs_by_end (end_id=?)",
    // from a row on, a page of all
    "SEARCH runs USING INTEGER PRIMARY KEY (rowid>?)",
  ] {
    #expect(wholeReads(in: read, plan: [line]) == [line])
  }
  // said by the table's own name, as an excuse has it
  #expect(
    wholeReads(in: read, plan: ["SCAN r USING COVERING INDEX runs_by_time"]) == [
      "SCAN runs USING INDEX runs_by_time"
    ])
  for line in [
    "SEARCH r USING INDEX runs_by_end (end_id=? AND at>?)", "SCAN CONSTANT ROW",
    "SEARCH r USING INTEGER PRIMARY KEY (rowid>? AND rowid<?)",
    "SCAN (subquery-1)",
    "SCAN json_each VIRTUAL TABLE INDEX 1:", "USE TEMP B-TREE FOR ORDER BY",
    // what the table, the index or the owner bounds
    "SCAN projects", "SCAN reports USING INDEX reports_waiting",
    "SEARCH release_debug_ids USING PRIMARY KEY (release_id=?)",
  ] {
    #expect(wholeReads(in: read, plan: [line]) == [])
  }
  // an owner within another has any number of rows too
  let ofItsEvents = "SELECT hour, events FROM group_hours WHERE group_id = ? AND release_id = ?"
  let ofAGroupInARelease = "SEARCH group_hours USING PRIMARY KEY (group_id=? AND release_id=?)"
  #expect(wholeReads(in: ofItsEvents, plan: [ofAGroupInARelease]) == [ofAGroupInARelease])

  // an excuse is of one statement: another by the same line is refused, and so is that one once it asks by a time
  let ofItsGroup = "SEARCH group_hours USING PRIMARY KEY (group_id=?)"
  let first = "(SELECT MIN(release_id) FROM group_hours WHERE group_id = going.value)"
  #expect(wholeReads(in: "SELECT \(first)", plan: [ofItsGroup]) == [])
  #expect(
    wholeReads(in: "SELECT \(first) WHERE hour BETWEEN ? AND ?", plan: [ofItsGroup])
      == [ofItsGroup])
  let another = "SELECT SUM(events) FROM group_hours WHERE group_id = ?"
  #expect(wholeReads(in: another, plan: [ofItsGroup]) == [ofItsGroup])

  // what is read again for each row of another is no whole table, however few rows it has
  let ofEachRow = "CORRELATED SCALAR SUBQUERY 1"
  #expect(wholeReads(in: read, plan: [ofEachRow, "SCAN services"]) == ["SCAN services"])
  #expect(wholeReads(in: read, plan: [ofEachRow, "LIST SUBQUERY 2", "SCAN services"]) == [])
  for line in [
    "USE TEMP B-TREE FOR ORDER BY", "COMPOUND QUERY", "LEFT-MOST SUBQUERY", "UNION ALL",
    "UNION USING TEMP B-TREE",
  ] {
    #expect(
      wholeReads(in: read, plan: [ofEachRow, line, "SCAN services"]) == ["SCAN services"], "\(line)"
    )
  }

  // what is in no group is every project's, however short the time
  let ofNoGroup = "SEARCH reports USING INDEX reports_by_group (group_id=? AND received_at>?)"
  let ofTheHour = "SELECT 1 FROM reports WHERE release_id = ? AND received_at >= ? AND group_id"
  #expect(wholeReads(in: ofTheHour + " IS NULL", plan: [ofNoGroup]) == [ofNoGroup])
  #expect(wholeReads(in: ofTheHour + " = ?", plan: [ofNoGroup]) == [])

  let ofItsOwn = "WITH met AS MATERIALIZED (SELECT 1) SELECT * FROM met"
  #expect(wholeReads(in: ofItsOwn, plan: ["SCAN met"]) == [])

  let ofItsRelease = "SEARCH launch_hours USING PRIMARY KEY (release_id=?)"
  let swept =
    "DELETE FROM launch_hours WHERE rowid IN (SELECT rowid FROM launch_hours WHERE hour < ?)"
  #expect(wholeReads(in: swept, plan: [ofItsRelease]) == [ofItsRelease])
  // the look for the hours of a release that goes
  #expect(wholeReads(in: "DELETE FROM releases WHERE id = ?", plan: [ofItsRelease]) == [])
  // a page of a deletion takes each row that it reads
  let page =
    "DELETE FROM launch_hours WHERE (rowid) IN (SELECT rowid FROM launch_hours WHERE release_id = ? LIMIT ?)"
  #expect(wholeReads(in: page, plan: [ofItsRelease]) == [])
  for write in [
    "UPDATE launch_hours SET crashed = 0 WHERE release_id = ?",
    "DELETE FROM launch_hours WHERE release_id = ? AND hour <= ?",
    "DELETE FROM launch_hours WHERE release_id = ?",
    // of another table than the one that it writes
    "INSERT INTO run_hours SELECT 1, release_id, hour FROM launch_hours WHERE release_id = ?",
    "UPDATE groups SET seen_day = 1 WHERE id IN (SELECT first_release_id FROM launch_hours WHERE release_id = ?)",
  ] {
    #expect(wholeReads(in: write, plan: [ofItsRelease]) == [ofItsRelease], "\(write)")
  }
  // whether there is a row the first one answers, but not whether there is one of a time that the seek leaves out
  let ifAny =
    "UPDATE groups SET seen_day = 1 WHERE NOT EXISTS (SELECT 1 FROM launch_hours WHERE release_id = groups.id"
  #expect(wholeReads(in: ifAny + ")", plan: [ofItsRelease]) == [])
  #expect(wholeReads(in: ifAny + " AND hour < ?)", plan: [ofItsRelease]) == [ofItsRelease])
}

/// A list that ends at its limit reads no more than that, unless it leaves out rows that the seek has read.
@Test func aListOfWhatRefersToALimitReadsNoWholeTable() {
  let ofItsRelease = "SEARCH launch_hours USING PRIMARY KEY (release_id=?)"
  func listed(_ end: String) -> [String] {
    let refers = "CROSS JOIN \"launch_hours\" ON \"release_id\" = going.value"
    return wholeReads(
      in: "SELECT * FROM (SELECT 1 FROM json_each(?) AS going \(refers)\(end))",
      plan: [ofItsRelease])
  }
  #expect(listed(" LIMIT ?") == [])
  #expect(listed("") == [ofItsRelease])
  #expect(listed(" AND crashed > ? LIMIT ?") == [ofItsRelease])
}

/// The reads of a service's days that the other tests of the store do not ask for, as the service's own tests hold what they
/// answer.
@Test func theReadsThatTheServiceAloneAsksReadNoWholeTable() async throws {
  try await withStore { store, _ in
    let at = Timestamp(rawValue: 1_765_400_000_000_000)
    let (shop, app) = try await store.write { tx in
      let shop = try tx.fill("a", batches: 2)
      return (shop, try tx.ensureService(project: shop, name: "ios"))
    }
    try await store.read { tx in
      let group = GroupID(rawValue: 1)
      let window = Window(from: at, to: at.adding(300_000_000), keptFrom: nil)
      let asked = try tx.group(group, of: app, window: window, releases: 10)
      #expect(asked != nil)
      _ = try tx.groupHours(group, window: window, limit: 10)
      _ = try tx.groupReports(group, window: window, skip: 0, limit: 10)
      _ = try tx.unregisteredReleases(of: app.id, madeOn: at.day)
      _ = try tx.oldestWaitingReport()
      _ = try tx.newestRelease(of: app.id)
      _ = try tx.errorsLackingAFile(of: app.id, since: at)
      _ = try tx.readReleases(of: app.id, project: shop, keptFrom: 1, limit: 9)
    }
  }
}

/// The same of what a batch is stored by: whether a name, an end, a count and a phone's kept lines have a place.
@Test func whatStoresABatchReadsNoWholeTable() async throws {
  try await withStore { store, _ in
    let at = Timestamp(rawValue: 1_765_400_000_000_000)
    try await store.write { tx in
      let shop = try tx.fill("a", batches: 2)
      let (app, api) = (ServiceID(rawValue: 1), ServiceID(rawValue: 2))
      let ofServer = ReleaseID(rawValue: 2)
      for (service, sender) in [(app, IngestKeyKind.app), (api, .server)] {
        let day = ArrivalDay(service: service, sender: sender, at: at)
        for counts in [false, true] {
          var ends = RunEnds(of: service, sender: sender, counts: counts)
          let name = try ends.name("met", kind: .work, in: tx)
          _ = try ends.flow("met", in: tx)
          let end = try ends.end(of: name, part: "p", outcome: .ok, word: "w", in: tx)
          _ = try ends.endOfOthers(.failed, in: tx)
          var durations = RunDurations()
          durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
          for _ in 1...2 {
            #expect(
              try tx.countRuns(durations, of: end, release: ofServer, hour: at.hour, on: day))
          }
          try tx.sawOK(of: name, at: at)
          try tx.setRule(
            FlowRule(faults: [], repeatedAfter: 3, longestSilenceSeconds: nil, followedBy: []),
            of: name, saidByAProcessFrom: at, at: at)
        }
        #expect(try !tx.findsTheCountsFull(of: shop, sender: sender, at: at))
      }
      for expected in [true, false] {
        #expect(
          try tx.read.hasRoomForKeptLines(of: "i", service: app, project: shop, at: at) == expected)
        let lines = try tx.insertReport(
          ReportInput(
            kind: .lines, dedupeKey: "lines", at: at, content: .lines(blobKey: "k"), traceID: nil,
            spanID: nil, requestID: nil, attributes: [], before: [], launch: nil, group: nil,
            counts: true),
          service: app, release: ReleaseID(rawValue: 1), instance: "i", at: at)
        #expect((lines != nil) == expected, "a second of one key is not stored")
      }
    }
  }
}
