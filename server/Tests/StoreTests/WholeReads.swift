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
    let found = wholeReads(in: statement.sql, plan: try statement.plan)
    return found.isEmpty ? nil : "`\(statement.sql)`, by \(found)"
  }
  guard refused.isEmpty else { throw CanReadAWholeTable(statements: refused) }
  return answer
}

/// The statements that `refusingWholeReads` refuses, each with the lines of its plan.
struct CanReadAWholeTable: Error, CustomStringConvertible {
  var statements: [String]

  var description: String {
    """
    these can read all of a table, or all that one owner has of a large one:
    \(statements.joined(separator: "\n"))
    Give each an index that begins with what it asks by, a time too, in Schema.swift; or write the statement and the line into \
    `excuses` in WholeReads.swift with why it reads little; or, where the statement is a test's own, give it by ofATest(…)
    """
  }
}

/// The lines of `plan` that `refusingWholeReads` refuses.
func wholeReads(in statement: String, plan: [String]) -> [String] {
  let sql = statement.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  // a plan's lines have no depth here: those after one that begins a subquery are its own, until another begins
  var isOfEachRow = false
  return plan.filter { line in
    // SQLite makes an index of the whole table for this one statement
    if line.contains(" AUTOMATIC ") { return true }
    guard line.hasPrefix("SCAN ") || line.hasPrefix("SEARCH ") else {
      isOfEachRow = line.hasPrefix("CORRELATED ")
      return false
    }
    guard let step = Step(line, in: sql) else { return false }
    switch step.read {
    case .scan where isOfEachRow: return true
    case .scan, .minOrMax: return !step.readsLittle && !isExcused(line, of: step.table, in: sql)
    case .seek(let columns):
      return isOfAllThatAnOwnerHas(step.table, by: columns, in: sql) && !step.readsLittle
        && !isExcused(line, of: step.table, in: sql)
    }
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
  "project_days": "a project has a row for each kept day",
  "service_days": "a service has a row for each kept day and origin",
  "tool_days": "a kept day has a row for each tool and token",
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
  "group_shares": ("group_id", "a group has `maxShareValues` of a dimension"),
  "release_debug_ids": ("release_id", "a release has `maxDebugIDsPerRelease`"),
  "release_installs": ("release_id", "a release has `liveInstalls`"),
]

/// The columns of which a value is shared by any number of rows: what holds to them alone reads each kept day of these.
private let owners: Set<String> = [
  "project_id", "service_id", "origin_service_id", "release_id", "group_id", "name", "severity",
]

private func isOfAllThatAnOwnerHas(_ table: String, by columns: [String], in sql: String) -> Bool {
  guard owners.isSuperset(of: columns) else { return false }
  // of a write, a line on another table is mostly the look for the rows that refer to one that goes
  let written = sql.firstMatch(of: /^(DELETE FROM|INSERT INTO|UPDATE) "?(\w+)/)
  guard let written else { return true }
  // a project's deletion takes all that its owners have, and the sweep what is before a time
  return written.output.2 == table && sql.contains(" < ")
}

/// The tables with rows of a time, which a statement can ask for.
private let tablesOfATime: Set<String> = [
  "lines", "operations", "reports", "batches", "batch_launches", "error_minutes",
  "operation_minutes", "exposure_minutes", "unsymbolicated_minutes", "group_installs",
]

/// Whether the statement asks for the rows of a time, so that a seek by their owner alone reads rows that it then leaves out.
private func asksByATime(_ sql: String) -> Bool {
  sql.contains(/\b(minute|hour|received_at|at)"? (BETWEEN|[<>=])/)
}

private func isExcused(_ line: String, of table: String, in sql: String) -> Bool {
  excuses.contains { excuse in
    excuse.line == line && excuse.statements.contains(where: sql.contains)
      && (excuse.leavesATimeOut || !tablesOfATime.contains(table) || !asksByATime(sql))
  }
}

/// A line of a plan that reads a table.
private struct Step {
  enum Read {
    case scan, minOrMax
    /// By the columns of the key that it holds to.
    case seek([String])
  }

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
    // of a table with another name in the statement, its own
    table =
      sql.matches(of: /(\w+)"? AS (\w+)/).first { $0.output.2 == name }
      .map { String($0.output.1) } ?? name
    if step.output.1 == "SCAN" {
      read = .scan
    } else if let key = line.firstMatch(of: /\(([^()]+)\)( LEFT-JOIN| EXISTS)?$/) {
      read = .seek(key.output.1.matches(of: /(\w+|<expr>)[=<>]/).map { String($0.output.1) })
    } else {
      read = .minOrMax
    }
  }
}

/// A line of the plan of one statement that `refusingWholeReads` lets stand there, and in no other.
private struct Excuse {
  /// Words that the statement alone has, or each of a few that read alike, with one space between two.
  var statements: [String]
  var line: String
  /// Why it reads little.
  var why: String
  /// Whether the statement asks by a time that is not in the seek, which `why` tells of too.
  var leavesATimeOut = false
}

private let excuses: [Excuse] = [
  Excuse(
    statements: [#"DELETE FROM "deploys" WHERE (rowid) IN"#],
    line: "SCAN deploys USING COVERING INDEX sqlite_autoindex_deploys_1",
    why:
      "a page of a project's deletion goes through every project's: a release has one at the most, an app's once its release "
      + "step registered it, and a server's once a batch names it, by a key that no copy of an app holds: as many as were "
      + "deployed, which are few beside what their processes send"),
  // the findings: a look and a daily pass open a bounded count of them each, and none is swept
  Excuse(
    statements: ["FROM findings WHERE json_extract(subject, '$.operation.rule') IN"],
    line: "SCAN findings",
    why: "the daily pass lists the operations that a finding names once, for all that it asks of"),
  Excuse(
    statements: ["ranked AS (SELECT *, is_new AND NOT is_named AS is_unnamed_new"],
    line: "SCAN findings USING COVERING INDEX findings_by_group",
    why: "a look lists the groups that a finding names once, for all that it met"),
  Excuse(
    statements: ["ranked AS (SELECT *, is_new AND NOT is_named AS is_unnamed_new"],
    line: "SCAN findings USING INDEX findings_by_group",
    why: "a look lists the groups that a finding names once, for all that it met"),
  Excuse(
    statements: ["WITH named AS MATERIALIZED (SELECT group_releases.release_id FROM findings"],
    line: "SCAN findings USING COVERING INDEX findings_by_group",
    why: "a page of the sweep lists the releases of the groups that a finding names once"),
  Excuse(
    statements: [
      "json_extract(findings.subject, '$.operation.name') = :value3 AND json_extract(findings.subject, '$.operation.rule') IN"
    ],
    line: "SEARCH findings USING INDEX findings_by_project (project_id=?)",
    why: "of a project's findings, the newest of one operation: all of them where it has none"),
  // the releases of a service: an app's calls make `maxNewReleasesPerDay` a day of those that nobody registered, which are swept,
  // and a server has one for each deploy
  Excuse(
    statements: [
      "FROM error_minutes WHERE release_id IN (SELECT id FROM releases WHERE service_id",
      "FROM unsymbolicated_minutes WHERE release_id IN (SELECT id FROM releases WHERE service_id",
      "AS file WHERE release_id IN (SELECT id FROM releases WHERE service_id",
      "FROM exposure_minutes WHERE service_id = :value1 AND release_id IN (SELECT id FROM releases",
      "FROM operations INDEXED BY operations_problems WHERE service_id = :value1 AND name = :value2 AND release_id IN",
      "WHERE group_id = groups.id AND release_id IN (SELECT id FROM releases WHERE service_id",
      "FROM releases CROSS JOIN error_minutes ON error_minutes.release_id = releases.id",
      "releases.service_id = (SELECT service_id FROM releases WHERE id = :value1) AND releases.id < :value2",
    ],
    line: "SEARCH releases USING COVERING INDEX sqlite_autoindex_releases_1 (service_id=?)",
    why: "each release of the service is named, so that its own rows are sought by it"),
  Excuse(
    statements: [
      "services.id = (SELECT service_id FROM releases WHERE id = :value1) ORDER BY deploys.id DESC LIMIT 1"
    ],
    line: "SEARCH releases USING COVERING INDEX sqlite_autoindex_releases_1 (service_id=?)",
    why: "a new deploy asks for the one before it, among each release of the service"),
  Excuse(
    statements: ["FROM releases AS of JOIN deploys AS made ON made.release_id = of.id"],
    line: "SEARCH of USING COVERING INDEX sqlite_autoindex_releases_1 (service_id=?)",
    why: "the status asks for the newest deploy of a service, among each release of it"),
  Excuse(
    statements: ["json_each(releases.commits) AS registered WHERE releases.service_id"],
    line: "SEARCH releases USING INDEX sqlite_autoindex_releases_1 (service_id=?)",
    why:
      "an agent's fix names a commit, which is looked for in those of each release of the service"),
  Excuse(
    statements: ["FROM releases INDEXED BY releases_registered JOIN deploys ON"],
    line: "SEARCH releases USING COVERING INDEX releases_registered (service_id=?)",
    why:
      "a status asks once for a service's newest deploy among the releases that a call named or that are a server's"
  ),
  Excuse(
    statements: [
      "FROM releases INDEXED BY releases_unregistered_by_day WHERE registered_at IS NULL AND build <> '' AND service_id = :value5 AND seen_day >=",
      "FROM releases INDEXED BY releases_unregistered_by_day WHERE registered_at IS NULL AND build <> '' AND service_id = :value4 AND seen_day >=",
    ],
    line: "SEARCH releases USING INDEX releases_unregistered_by_day (service_id=?)",
    why:
      "the gaps are of those that a call named in the kept days, and the sweep takes the index's others"
  ),
  // the releases that met a group, and the groups that a release met
  Excuse(
    statements: ["AND release_id IN (SELECT release_id FROM group_releases WHERE group_id"],
    line:
      "SEARCH group_releases USING COVERING INDEX sqlite_autoindex_group_releases_1 (group_id=?)",
    why: "each release that met the group is named, so that its minutes are sought by it"),
  Excuse(
    statements: ["WITH named AS MATERIALIZED (SELECT group_releases.release_id FROM findings"],
    line:
      "SEARCH group_releases USING COVERING INDEX sqlite_autoindex_group_releases_1 (group_id=?)",
    why: "a page of the sweep keeps each release of a group that a finding names"),
  Excuse(
    statements: ["SELECT events FROM group_releases WHERE group_id = :value1 AND release_id"],
    line:
      "SEARCH group_releases USING INDEX sqlite_autoindex_group_releases_1 (group_id=? AND release_id=?)",
    why: "it is the table's whole key, of one row"),
  Excuse(
    statements: ["FROM group_releases JOIN groups ON groups.id = group_releases.group_id"],
    line: "SEARCH group_releases USING INDEX group_releases_by_release (release_id=?)",
    why:
      "a brief lists what a deploy's release met: a project makes `maxNewGroupsPerDay` groups a day"
  ),
  // what one operation, group or release has in all the kept days
  Excuse(
    statements: ["SELECT release_id FROM operation_minutes WHERE service_id = :value1 AND name"],
    line: "SEARCH operation_minutes USING PRIMARY KEY (service_id=? AND name=?)",
    why: "a brief lists the releases of one operation in all the kept days"),
  Excuse(
    statements: [
      "FROM operation_minutes WHERE service_id = :value1 AND name = :value2 AND release_id = :value3",
      "FROM operation_minutes, json_each(operation_minutes.durations) AS bucket WHERE service_id = :value1 AND name = :value2 AND release_id = :value3 GROUP BY",
    ],
    line:
      "SEARCH operation_minutes USING INDEX operation_minutes_by_release (release_id=? AND service_id=? AND name=?)",
    why: "a brief gives what one operation did in each of a few releases in all the kept days"),
  Excuse(
    statements: ["SELECT reason, COUNT(*) AS count, COUNT(*) OVER () AS among FROM operations"],
    line: "SEARCH operations USING INDEX operations_problems (service_id=? AND name=?)",
    why: "a brief counts the reasons of one operation's problems, which the index holds alone"),
  Excuse(
    statements: [
      "FROM operations INDEXED BY operations_problems WHERE service_id = :value1 AND name = :value2 AND problem AND counts ORDER BY id"
    ],
    line: "SEARCH operations USING COVERING INDEX operations_problems (service_id=? AND name=?)",
    why:
      "a brief finds the first and the newest of one operation's problems, which the index holds alone"
  ),
  Excuse(
    statements: ["AND operations.counts AND (operations.problem OR operations.sampled) ORDER BY"],
    line: "SEARCH operations USING INDEX operations_by_name (service_id=? AND name=?)",
    why:
      "the read goes from the first or the newest on and ends after the few that it is to give: it passes a debug build's "
      + "runs and those sent beside a problem alone, and a read of problems alone, which are rare, goes by their own index"
  ),
  Excuse(
    statements: ["SELECT attributes FROM operations WHERE service_id = :value1 AND name"],
    line: "SEARCH operations USING INDEX operations_by_name (service_id=? AND name=?)",
    why:
      "the read goes from the newest on and ends after its few hundred: it passes a debug build's runs alone"
  ),
  Excuse(
    statements: [
      "WHERE reports.group_id = :value1 AND json_extract(reports.symbolication, '$.done')"
    ],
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
    statements: ["ranked AS (SELECT *, is_new AND NOT is_named AS is_unnamed_new"],
    line: "SEARCH error_minutes USING INDEX sqlite_autoindex_error_minutes_1 (group_id=?)",
    why:
      "of the groups of a look that are read further, a bounded count, each one's minutes in the other releases, and of those "
      + "past the window too", leavesATimeOut: true),
  Excuse(
    statements: [
      "SELECT count FROM unsymbolicated_minutes WHERE release_id",
      "FROM unsymbolicated_minutes JOIN releases ON releases.id = unsymbolicated_minutes.release_id WHERE releases.service_id = (SELECT service_id FROM releases WHERE id = :value1) AND releases.id < :value2 AND EXISTS",
    ],
    line:
      "SEARCH unsymbolicated_minutes USING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=?)",
    why:
      "a brief asks for all that a release lacked, which has a row a minute only where its symbol files are missing"
  ),
  Excuse(
    statements: ["AS file WHERE release_id = :value1 AND"],
    line:
      "SEARCH unsymbolicated_minutes USING COVERING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=?)",
    why:
      "a brief asks for all that a release lacked, which has a row a minute only where its symbol files are missing"
  ),
]

/// What the rule refuses and what it lets stand, by lines as SQLite writes them.
@Test func aPlanThatCanReadAWholeTableIsRefused() {
  let read = "SELECT message FROM lines AS l WHERE l.service_id = ? AND l.at > ?"
  for line in [
    "SCAN lines", "SCAN lines USING COVERING INDEX lines_by_time", "SCAN l",
    "SEARCH lines USING AUTOMATIC COVERING INDEX (message=?)", "SEARCH lines",
    // the time that it asks by reached no index
    "SEARCH lines USING INDEX lines_by_time (service_id=?)",
    "SEARCH l USING INDEX lines_by_time (service_id=?)",
  ] {
    #expect(wholeReads(in: read, plan: [line]) == [line])
  }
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
  let ofASeverity = "SEARCH l USING INDEX lines_by_severity (service_id=? AND severity=?)"
  #expect(wholeReads(in: read, plan: [ofASeverity]) == [ofASeverity])

  // an excuse is of one statement: another by the same line is refused, and so is that one once it asks by a time
  let ofItsName = "SEARCH operation_minutes USING PRIMARY KEY (service_id=? AND name=?)"
  let releases =
    "SELECT release_id FROM operation_minutes WHERE service_id = :value1 AND name = :value2"
  #expect(wholeReads(in: releases, plan: [ofItsName]) == [])
  #expect(
    wholeReads(in: releases + " AND minute BETWEEN ? AND ?", plan: [ofItsName]) == [ofItsName])
  let another = "SELECT SUM(count) FROM operation_minutes WHERE service_id = ? AND name = ?"
  #expect(wholeReads(in: another, plan: [ofItsName]) == [ofItsName])

  // what is read again for each row of another is no whole table, however few rows it has
  let ofEachRow = "CORRELATED SCALAR SUBQUERY 1"
  #expect(wholeReads(in: read, plan: [ofEachRow, "SCAN services"]) == ["SCAN services"])
  #expect(wholeReads(in: read, plan: [ofEachRow, "LIST SUBQUERY 2", "SCAN services"]) == [])

  let ofItsOwn = "WITH met AS MATERIALIZED (SELECT 1) SELECT * FROM met"
  #expect(wholeReads(in: ofItsOwn, plan: ["SCAN met"]) == [])

  let ofItsRelease =
    "SEARCH error_minutes USING COVERING INDEX error_minutes_by_time (release_id=?)"
  let swept =
    "DELETE FROM error_minutes WHERE rowid IN (SELECT rowid FROM error_minutes WHERE minute < ?)"
  #expect(wholeReads(in: swept, plan: [ofItsRelease]) == [ofItsRelease])
  // the look for the minutes of a release that goes
  #expect(wholeReads(in: "DELETE FROM releases WHERE id = ?", plan: [ofItsRelease]) == [])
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
