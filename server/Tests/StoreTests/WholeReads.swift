import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Testing

@testable import Store

/// Runs `body`, and refuses each statement of vigil's that ran on `store` meanwhile and by its plan can read all of a table that
/// grows, or all that one service, release, group or operation has of one. So a statement that a test runs is judged with no list
/// that names it. A test's own statement is marked by `ofATest`.
func refusingWholeReads<T>(
  on store: Store, _ body: () async throws -> T
) async throws -> T {
  var ended: Result<T, any Error>?
  let statements = try await statementsWithPlans(runOn: store.database) {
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
    if line.contains(" AUTOMATIC ") { return line }
    guard line.hasPrefix("SCAN ") || line.hasPrefix("SEARCH ") else {
      if line.contains(/^(CORRELATED |(SCALAR|LIST) SUBQUERY |MATERIALIZE |CO-ROUTINE )/) {
        isOfEachRow = line.hasPrefix("CORRELATED ")
      }
      return nil
    }
    guard let step = Step(line, in: sql) else { return nil }
    let isRefused =
      switch step.read {
      case .scan where isOfEachRow: true
      case .scan, .minOrMax: !step.readsLittle && !isExcused(step, in: sql)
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
  "operation_names": "a service has `maxOperationNames` at the most",
  "run_names":
    "a service has `maxRunNames` of production's at the most, as many that debug builds alone ran, and `otherRuns`",
  "sender_days": "a project has two rows for each kept day",
  "project_days": "a project has a row for each kept day",
  "service_days": "a service has a row for each kept day and origin",
]

/// The indexes that hold a few rows of their table alone, however many it has, each with why.
private let smallIndexes: [String: String] = [
  "deploys_watching": "the deploys that are still watched, a week each",
  "findings_fixed": "the findings that are fixed and yet to be verified",
  "findings_open": "the open findings, which an agent's work ends",
  "reports_waiting": "the reports that the worker is yet to read",
  "reports_failed": "the reports whose read failed and is tried again",
  "reports_being_read": "the report that the worker reads now",
  "reports_unreadable":
    "the reports with a file that could not be read, of which there mostly is none",
]

/// The columns by which a table has a few rows, however many it holds, each with why.
private let boundedOwners: [String: (column: String, why: String)] = [
  "deploys": ("release_id", "a release has one"),
  "group_releases": ("group_id", "a group has one for each release that met it"),
  "group_shares": ("group_id", "a group has `maxShareValues` of a dimension"),
  "release_debug_ids": ("release_id", "a release has `maxDebugIDsPerRelease`"),
  "release_installs": ("release_id", "a release has `liveInstalls`"),
  "run_ends": (
    "name_id",
    "a name has one for each part and word of `maxPartsPerName` and `maxWordsPerName`, and as many that debug builds alone met"
  ),
]

/// The columns of which a value is shared by any number of rows: what holds to them alone reads each kept day of these.
private let owners: Set<String> = [
  "project_id", "service_id", "origin_service_id", "release_id", "group_id", "name", "severity",
  "end_id", "name_id",
]

/// Whether the seek holds to an owner that the statement wants to be none: the reports of no group are those of every project.
private func isOfNoOwner(_ columns: [String], in sql: String) -> Bool {
  columns.contains { owners.contains($0) && sql.contains("\($0) IS NULL") }
}

private func isOfAllThatAnOwnerHas(_ table: String, by columns: [String], in sql: String) -> Bool {
  guard owners.isSuperset(of: columns), !endsAtItsFirstRow(table, by: columns, in: sql) else {
    return false
  }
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

/// The tables with rows of a time, which a statement can ask for.
private let tablesOfATime: Set<String> = [
  "lines", "operations", "reports", "batches", "batch_launches", "error_minutes",
  "operation_minutes", "exposure_minutes", "unsymbolicated_minutes", "group_installs",
  "runs", "run_hours", "group_hours", "launch_hours",
]

/// Whether the statement asks for the rows of a time, so that a seek by their owner alone reads rows that it then leaves out.
private func asksByATime(_ sql: String) -> Bool {
  sql.contains(/\b(minute|hour|received_at|at)"? (BETWEEN|[<>=])/)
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
    guard let step = line.firstMatch(of: /^(SCAN|SEARCH) (\w+)/), !line.contains(" VIRTUAL TABLE "),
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
    statements: ["WITH named AS MATERIALIZED (SELECT group_releases.release_id FROM findings"],
    line: "SEARCH group_hours USING PRIMARY KEY (group_id=?)",
    why:
      "a page of the sweep lists the releases that a finding's group was met in: of each such group a row an hour of the kept "
      + "days, and then one a day"),
  Excuse(
    statements: ["(SELECT MIN(release_id) FROM group_hours WHERE group_id = going.value)"],
    line: "SEARCH group_hours USING PRIMARY KEY (group_id=?)",
    why: "the key is by the release next, so the first of a group's rows is of the first release"),
  Excuse(
    statements: [#"DELETE FROM "deploys" WHERE (rowid) IN"#],
    line: "SCAN deploys USING INDEX sqlite_autoindex_deploys_1",
    why:
      "a page of a project's deletion goes through every project's: a release has one at the most, an app's once its release "
      + "step registered it, and a server's once a batch names it, by a key that no copy of an app holds: as many as were "
      + "deployed, which are few beside what their processes send"),
  Excuse(
    statements: [pageOfWhatRefers],
    line: "SEARCH groups USING INDEX sqlite_autoindex_groups_1 (service_id=?)",
    why: whyAPageOfWhatRefersReadsLittle),
  Excuse(
    statements: [pageOfWhatRefers],
    line: "SEARCH releases USING INDEX sqlite_autoindex_releases_1 (service_id=?)",
    why: whyAPageOfWhatRefersReadsLittle),
  Excuse(
    statements: [
      #"WHERE "finding_id" IN (SELECT rowid FROM "findings" WHERE project_id = ? LIMIT ?) LIMIT ?))"#
    ],
    line: "SEARCH findings USING INDEX findings_by_project (project_id=?)",
    why: whyAPageOfWhatRefersReadsLittle),
  // the findings: a look and a daily pass open a bounded count of them each, and none is swept
  Excuse(
    statements: ["FROM findings WHERE json_extract(subject, '$.operation.rule') IN"],
    line: "SCAN findings",
    why: "the daily pass lists the operations that a finding names once, for all that it asks of"),
  Excuse(
    statements: [
      "is_new AND NOT is_named AS is_unnamed_new",
      "WITH named AS MATERIALIZED (SELECT group_releases.release_id FROM findings",
    ],
    line: "SCAN findings USING INDEX findings_by_group",
    why:
      "a look and a page of the sweep list the groups that a finding names once, for all that they ask of"
  ),
  Excuse(
    statements: ["AND json_extract(findings.subject, '$.operation.name') = ?"],
    line: "SEARCH findings USING INDEX findings_by_project (project_id=?)",
    why: "of a project's findings, the newest of one operation: all of them where it has none"),
  // the releases of a service: an app's calls make `maxNewReleasesPerDay` a day of those that nobody registered, which are swept,
  // and a server has one for each deploy
  Excuse(
    statements: [
      // each is named, so that its own rows of the time are sought by it
      "release_id IN (SELECT id FROM releases WHERE service_id",
      "FROM releases CROSS JOIN error_minutes ON error_minutes.release_id = releases.id",
      "releases.service_id = (SELECT service_id FROM releases WHERE id = ?) AND releases.id < ?",
      // the newest deploy of a service, as another is made and for the status
      "services.id = (SELECT service_id FROM releases WHERE id = ?) ORDER BY deploys.id DESC LIMIT 1",
      "FROM releases AS of JOIN deploys AS made ON made.release_id = of.id",
      // the commit that an agent's fix names
      "json_each(releases.commits) AS registered WHERE releases.service_id",
    ],
    line: "SEARCH releases USING INDEX sqlite_autoindex_releases_1 (service_id=?)",
    why: "each release of the service is asked for, each once"),
  Excuse(
    statements: ["FROM releases INDEXED BY releases_registered JOIN deploys ON"],
    line: "SEARCH releases USING INDEX releases_registered (service_id=?)",
    why:
      "a status asks once for a service's newest deploy among the releases that a call named or that are a server's"
  ),
  Excuse(
    statements: ["registered_at IS NULL AND build <> '' AND service_id = ? AND seen_day >= ?"],
    line: "SEARCH releases USING INDEX releases_unregistered_by_day (service_id=?)",
    why:
      "the gaps are of those that a call named in the kept days, and the sweep takes the index's others"
  ),
  Excuse(
    statements: ["FROM group_releases JOIN groups ON groups.id = group_releases.group_id"],
    line: "SEARCH group_releases USING INDEX group_releases_by_release (release_id=?)",
    why:
      "a brief lists what a deploy's release met: a project makes `maxNewGroupsPerDay` groups a day"
  ),
  // what one operation, group or release has in all the kept days
  Excuse(
    statements: ["SELECT release_id FROM operation_minutes WHERE service_id = ? AND name = ?"],
    line: "SEARCH operation_minutes USING PRIMARY KEY (service_id=? AND name=?)",
    why: "a brief lists the releases of one operation in all the kept days"),
  Excuse(
    statements: ["WHERE service_id = ? AND name = ? AND release_id = ?"],
    line:
      "SEARCH operation_minutes USING INDEX operation_minutes_by_release (release_id=? AND service_id=? AND name=?)",
    why: "a brief gives what one operation did in each of a few releases in all the kept days"),
  Excuse(
    statements: [
      "SELECT reason, COUNT(*) AS count, COUNT(*) OVER () AS among FROM operations",
      "WHERE operations.id IN (SELECT id FROM operations INDEXED BY operations_problems",
    ],
    line: "SEARCH operations USING INDEX operations_problems (service_id=? AND name=?)",
    why:
      "a brief counts the reasons of one operation's problems, and finds the first and the newest of them: all that it has, of "
      + "which the index holds nothing else"),
  Excuse(
    statements: [
      "AND operations.counts AND (operations.problem OR operations.sampled) ORDER BY",
      "SELECT attributes FROM operations WHERE service_id = ? AND name = ? AND counts",
    ],
    line: "SEARCH operations USING INDEX operations_by_name (service_id=? AND name=?)",
    why:
      "the read goes from the first or the newest on and ends after the few, or the 200, that it is to give: it passes a debug "
      + "build's runs alone, and those sent beside a problem. One that asks for problems alone, which are rare, would "
      + "pass every sound run, and goes by their own index"),
  Excuse(
    statements: ["WHERE reports.group_id = ? AND json_extract(reports.symbolication, '$.done')"],
    line: "SEARCH reports USING INDEX reports_by_group (group_id=?)",
    why:
      "the read goes from the first or the newest on and ends after the few that it is to give: a report is in a group once it "
      + "was read, so it passes none"),
  Excuse(
    statements: ["json_type(symbolication, '$.done') IS NOT NULL ORDER BY id DESC LIMIT"],
    line: "SEARCH reports USING INDEX reports_ungrouped (service_id=?)",
    why:
      "the read goes from the newest on and ends after the few that it is to give: the index holds these reports alone"
  ),
  Excuse(
    statements: ["OR next_try_at IS NOT NULL) AND counts"],
    line: "SEARCH reports USING INDEX reports_by_release (release_id=?)",
    why:
      "a look counts those of its release that are still to be read, once a pass for each deploy that is due, and goes through "
      + "those of its other days too", leavesATimeOut: true),
  Excuse(
    statements: ["is_new AND NOT is_named AS is_unnamed_new"],
    line: "SEARCH error_minutes USING INDEX sqlite_autoindex_error_minutes_1 (group_id=?)",
    why:
      "of the groups of a look that are read further, a bounded count, each one's minutes in the other releases, and of those "
      + "past the window too", leavesATimeOut: true),
  Excuse(
    statements: [
      "SELECT count FROM unsymbolicated_minutes WHERE release_id = ?",
      "releases.id < ? AND EXISTS (SELECT 1 FROM json_each(unsymbolicated_minutes.missing",
      "AS file WHERE release_id = ? AND",
    ],
    line:
      "SEARCH unsymbolicated_minutes USING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=?)",
    why:
      "a brief asks for all that a release lacked, which has a row a minute only where its symbol files are missing"
  ),
]

/// What the rule refuses and what it lets stand, by lines as SQLite writes them.
@Test func aPlanThatCanReadAWholeTableIsRefused() {
  let read = "SELECT message FROM lines AS l WHERE l.service_id = ? AND l.at > ?"
  for line in [
    "SCAN lines", "SCAN lines USING INDEX lines_by_time",
    "SEARCH lines USING AUTOMATIC COVERING INDEX (message=?)", "SEARCH lines",
    // the time that it asks by reached no index
    "SEARCH lines USING INDEX lines_by_time (service_id=?)",
  ] {
    #expect(wholeReads(in: read, plan: [line]) == [line])
  }
  // said by the table's own name, as an excuse has it
  #expect(
    wholeReads(in: read, plan: ["SCAN l USING COVERING INDEX lines_by_time"]) == [
      "SCAN lines USING INDEX lines_by_time"
    ])
  for line in [
    "SEARCH l USING INDEX lines_by_time (service_id=? AND at>?)", "SCAN CONSTANT ROW",
    "SCAN (subquery-1)",
    "SCAN json_each VIRTUAL TABLE INDEX 1:", "USE TEMP B-TREE FOR ORDER BY",
    // what the table, the index or the owner bounds
    "SCAN projects", "SCAN reports USING INDEX reports_waiting",
    "SEARCH deploys USING COVERING INDEX sqlite_autoindex_deploys_1 (release_id=?)",
  ] {
    #expect(wholeReads(in: read, plan: [line]) == [])
  }
  // a severity is no narrower than its service
  let ofASeverity = "SEARCH lines USING INDEX lines_by_severity (service_id=? AND severity=?)"
  #expect(wholeReads(in: read, plan: [ofASeverity]) == [ofASeverity])

  // an excuse is of one statement: another by the same line is refused, and so is that one once it asks by a time
  let ofItsName = "SEARCH operation_minutes USING PRIMARY KEY (service_id=? AND name=?)"
  let releases =
    "SELECT release_id FROM operation_minutes WHERE service_id = ? AND name = ?"
  #expect(wholeReads(in: releases, plan: [ofItsName]) == [])
  #expect(
    wholeReads(in: releases + " AND minute BETWEEN ? AND ?", plan: [ofItsName]) == [ofItsName])
  let another = "SELECT SUM(count) FROM operation_minutes WHERE service_id = ? AND name = ?"
  #expect(wholeReads(in: another, plan: [ofItsName]) == [ofItsName])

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

  let ofItsRelease =
    "SEARCH error_minutes USING INDEX error_minutes_by_time (release_id=?)"
  let swept =
    "DELETE FROM error_minutes WHERE rowid IN (SELECT rowid FROM error_minutes WHERE minute < ?)"
  #expect(wholeReads(in: swept, plan: [ofItsRelease]) == [ofItsRelease])
  // the look for the minutes of a release that goes
  #expect(wholeReads(in: "DELETE FROM releases WHERE id = ?", plan: [ofItsRelease]) == [])
  // a page of a deletion takes each row that it reads
  let page =
    "DELETE FROM error_minutes WHERE (rowid) IN (SELECT rowid FROM error_minutes WHERE release_id = ? LIMIT ?)"
  #expect(wholeReads(in: page, plan: [ofItsRelease]) == [])
  for write in [
    "UPDATE error_minutes SET count = 0 WHERE release_id = ?",
    "DELETE FROM error_minutes WHERE release_id = ? AND minute <= ?",
    "DELETE FROM error_minutes WHERE release_id = ?",
    // of another table than the one that it writes
    "INSERT INTO group_releases SELECT group_id, release_id, 1 FROM error_minutes WHERE release_id = ?",
    "UPDATE groups SET seen_day = 1 WHERE id IN (SELECT group_id FROM error_minutes WHERE release_id = ?)",
  ] {
    #expect(wholeReads(in: write, plan: [ofItsRelease]) == [ofItsRelease], "\(write)")
  }
  // whether there is a row the first one answers, but not whether there is one of a time that the seek leaves out
  let ifAny =
    "UPDATE groups SET seen_day = 1 WHERE NOT EXISTS (SELECT 1 FROM error_minutes WHERE release_id = groups.id"
  #expect(wholeReads(in: ifAny + ")", plan: [ofItsRelease]) == [])
  #expect(wholeReads(in: ifAny + " AND minute < ?)", plan: [ofItsRelease]) == [ofItsRelease])
}

/// The reads of a service's days that the other tests of the store do not ask for, as the service's own tests hold what they
/// answer.
@Test func theReadsThatTheServiceAloneAsksReadNoWholeTable() async throws {
  try await withStore { store, _ in
    let at = Timestamp(rawValue: 1_765_400_000_000_000)
    _ = try await store.write { tx in try tx.fill("a", batches: 2) }
    try await store.read { tx in
      let (app, api) = (ServiceID(rawValue: 1), ServiceID(rawValue: 2))
      let (release, group) = (ReleaseID(rawValue: 1), GroupID(rawValue: 1))
      let minutes = at.minute...at.minute + 5
      let window = Window(from: at, to: at.adding(300_000_000), keptFrom: nil)
      for service in [app, api] {
        for kind in [OperationPartKind.hour, .release] {
          let parts = try tx.operationParts(
            service: service, name: "pay", window: window, by: kind, limit: 10)
          #expect(!parts.isEmpty)
        }
      }
      for problemsAlone in [true, false] {
        _ = try tx.sampleOperations(
          service: app, name: "pay", problemsAlone: problemsAlone, newest: 2)
      }
      _ = try tx.operationByRelease(service: app, name: "pay", limit: 10)
      _ = try tx.failureReasons(service: app, name: "pay", limit: 10)
      _ = try tx.keptProblems(service: app, name: "pay", release: release, at: at, enough: 3)
      let asked = try tx.group(group, service: app, window: window, releases: 10)
      #expect(asked != nil)
      _ = try tx.groupHours(group, window: window, limit: 10)
      _ = try tx.groupReports(group, window: window, skip: 0, limit: 10)
      _ = try tx.keptBodies(of: group, inHourOf: at, besides: ReportID(rawValue: 1), enough: 2)
      _ = try tx.exposedUnits(service: app, minutes: minutes)
      _ = try tx.exposures(service: app, release: release, before: minutes, after: minutes)
      _ = try tx.deploysRangedBy(release: release)
      _ = try tx.unregisteredReleases(of: app, madeOn: at.day)
      _ = try tx.oldestWaitingReport()
      _ = try tx.fixedFindings(service: app, heldBy: release)
      _ = try tx.errorEvents(service: app, release: release, before: minutes, after: minutes)
      _ = try tx.lastLines(
        service: app, instance: "i", from: at, to: at.adding(300_000_000), limit: 10)
      for severities in [nil, [Severity.warn, .error]] {
        for attribute in [nil, Attribute(key: "k", value: "v")] {
          _ = try tx.linePage(
            service: app,
            LineFilter(severities: severities, instance: "i", attribute: attribute, text: "x"),
            window: window, skip: 1, limit: 10)
        }
      }
    }
  }
}

/// The same of what a timed batch is stored by: whether a name, an end, a count and a phone's kept lines have a place.
@Test func whatStoresATimedBatchReadsNoWholeTable() async throws {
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
            of: name, saidByAProcessFrom: at)
        }
        #expect(try !tx.findsTheCountsFull(of: shop, sender: sender, at: at))
      }
      for expected in [true, false] {
        #expect(
          try tx.read.hasRoomForKeptLines(of: "i", service: app, project: shop, at: at) == expected)
        let lines = try tx.insertTimedReport(
          TimedReportInput(
            kind: .lines, dedupeKey: "lines", at: at, content: .lines(blobKey: "k"), traceID: nil,
            spanID: nil, requestID: nil, attributes: [], before: [], launch: nil, group: nil,
            counts: true),
          service: app, release: ReleaseID(rawValue: 1), instance: "i", at: at)
        #expect((lines != nil) == expected, "a second of one key is not stored")
      }
    }
  }
}
