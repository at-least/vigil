import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Testing

@testable import Store

/// Runs `body`, and refuses each statement of vigil's that ran on `store` meanwhile and by its plan can read all of a table, or
/// all that one service, release, group or operation has of a table that grows with what is sent. So a statement that a test runs
/// is judged with no list that names it. A test's own statement is marked by `ofATest`.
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
    Give each an index that begins with what it asks by, in Schema.swift; or write the line into `excused` in WholeReads.swift \
    with why it reads little; or, where the statement is a test's own, give it by ofATest(…)
    """
  }
}

/// The lines of `plan` that `refusingWholeReads` refuses.
func wholeReads(in sql: String, plan: [String]) -> [String] {
  plan.filter { line in
    guard excused[line] == nil else { return false }
    // SQLite makes an index of the whole table for this one statement
    if line.contains(" AUTOMATIC ") { return true }
    guard let step = Step(line, in: sql) else { return false }
    switch step.read {
    case .scan, .minOrMax: return true
    case .seek(let columns):
      return isOfAllThatAnOwnerHas(step.table, by: columns, in: sql)
        && (excusedWithoutATime[line] == nil || asksByATime(sql))
    }
  }
}

/// The tables with a row for each record, launch, batch, minute or install that is sent.
private let largeTables: Set<String> = [
  "lines", "operations", "reports", "batches", "batch_launches", "error_minutes",
  "operation_minutes", "exposure_minutes",
  "unsymbolicated_minutes", "group_installs",
]

/// The columns that say whose a row of these is: what holds to them alone reads each kept day of it.
private let owners: Set<String> = [
  "project_id", "service_id", "release_id", "group_id", "name",
]

private func isOfAllThatAnOwnerHas(_ table: String, by columns: [String], in sql: String) -> Bool {
  guard largeTables.contains(table), owners.isSuperset(of: columns) else { return false }
  // of a write, a line on another table is mostly the look for the rows that refer to one that goes
  let written = sql.firstMatch(of: /^(DELETE FROM|INSERT INTO|UPDATE) "?(\w+)/)
  guard let written else { return true }
  // a project's deletion takes all that its owners have, and the sweep what is before a time
  return written.output.2 == table && sql.contains(" < ")
}

/// Whether the statement asks for the rows of a time, so that a seek by their owner alone reads rows that it then leaves out.
private func asksByATime(_ sql: String) -> Bool {
  sql.contains(/\b(minute|hour|received_at|at)"? (BETWEEN|[<>=])/)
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

  /// Nil for a line that reads no table: what a list of the call's own, a CTE or a subquery gave, whose own lines say what
  /// they read, or how rows are sorted or put together.
  init?(_ line: String, in sql: String) {
    guard let step = line.firstMatch(of: /^(SCAN|SEARCH) (\w+)/), !line.contains(" VIRTUAL TABLE "),
      line != "SCAN CONSTANT ROW"
    else { return nil }
    let name = String(step.output.2)
    let words = sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !words.contains("\(name) AS ("), !words.contains("\(name) AS MATERIALIZED ("),
      !words.contains(") AS \(name)")
    else { return nil }
    // of a table with another name in the statement, its own
    table =
      words.matches(of: /(\w+)"? AS (\w+)/).first { $0.output.2 == name }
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

private let isOfAPerson =
  "a person makes each row, or a release step, and nothing that an app sends"
private let findingsAreFew = "a fault has a few findings, and an event none"
private let isAQueue =
  "the index holds the reports of that state alone, and each read takes the first or changes them all"
private let isNewestFirst =
  "the read goes from the newest on, or from the first, and ends after the few that it is to give"
private let isOfABrief = "a brief gives what one operation did in all the kept days"
private let isAReleasesUnsymbolicated =
  "a brief or a status asks for all that a release lacked, which has a row a minute only where its symbol files are missing"

/// The lines of a plan that `refusingWholeReads` lets stand in every statement, each with why it reads little.
private let excused: [String: String] = [
  "SCAN api_tokens USING INDEX sqlite_autoindex_api_tokens_1": isOfAPerson,
  "SCAN projects USING COVERING INDEX sqlite_autoindex_projects_1": isOfAPerson,
  "SCAN ingest_keys": isOfAPerson,
  "SCAN services USING COVERING INDEX sqlite_autoindex_services_1":
    "a project has a few services, and a page of the sweep goes through the names of each",
  "SCAN deploys USING COVERING INDEX sqlite_autoindex_deploys_1": isOfAPerson,
  "SCAN deploys USING INDEX deploys_watching":
    "the index holds the deploys that are still watched alone",
  "SCAN findings": findingsAreFew,
  "SCAN findings USING INDEX findings_by_group": findingsAreFew,
  "SCAN findings USING COVERING INDEX findings_by_group": findingsAreFew,
  "SCAN findings USING INDEX findings_fixed": "the index holds the findings that are fixed alone",
  "SCAN operation_names":
    "a service has a bounded count of names, and the sweep asks of each whether a minute is left",
  "SCAN project_days": "a project has a row for each kept day",
  "SCAN service_days": "a service has a row for each kept day and origin",
  "SCAN service_days USING COVERING INDEX sqlite_autoindex_service_days_1":
    "a service has a row for each kept day and origin, read as a service is deleted",
  "SCAN reports USING INDEX reports_waiting": isAQueue,
  "SCAN reports USING COVERING INDEX reports_waiting": isAQueue,
  "SCAN reports USING INDEX reports_failed": isAQueue,
  "SCAN reports USING INDEX reports_being_read": isAQueue,
  "SCAN reports USING COVERING INDEX reports_being_read": isAQueue,
  "SEARCH reports USING INDEX reports_waiting": isAQueue,
  // of all that one owner has
  "SEARCH error_minutes USING INDEX sqlite_autoindex_error_minutes_1 (group_id=?)":
    "of the groups of a look that are read further, a bounded count, each one's minutes in the other releases",
  "SEARCH reports USING INDEX reports_unreadable (service_id=?)":
    "the index holds the reports with a file that could not be read alone, of which there mostly is none",
  "SEARCH reports USING INDEX reports_by_release (release_id=?)":
    "a look counts those of its release that are still to be read, once a pass for each deploy that is due",
]

/// Those that `refusingWholeReads` lets stand in a statement that asks by no time, and so for all that the owner has.
private let excusedWithoutATime: [String: String] = [
  "SEARCH operation_minutes USING PRIMARY KEY (service_id=? AND name=?)": isOfABrief,
  "SEARCH operation_minutes USING INDEX operation_minutes_by_release (release_id=? AND service_id=? AND name=?)":
    isOfABrief,
  "SEARCH operations USING INDEX operations_problems (service_id=? AND name=?)": isOfABrief,
  "SEARCH operations USING INDEX operations_by_name (service_id=? AND name=?)": isNewestFirst,
  "SEARCH reports USING INDEX reports_by_group (group_id=?)": isNewestFirst,
  "SEARCH reports USING INDEX reports_ungrouped (service_id=?)": isNewestFirst,
  "SEARCH unsymbolicated_minutes USING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=?)":
    isAReleasesUnsymbolicated,
  "SEARCH unsymbolicated_minutes USING COVERING INDEX sqlite_autoindex_unsymbolicated_minutes_1 (release_id=?)":
    isAReleasesUnsymbolicated,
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
    "SEARCH releases USING COVERING INDEX sqlite_autoindex_releases_1 (service_id=?)",
  ] {
    #expect(wholeReads(in: read, plan: [line]) == [])
  }
  // one operation's brief is of all its days, and a window's read is not
  let ofItsName = "SEARCH operation_minutes USING PRIMARY KEY (service_id=? AND name=?)"
  let ofABrief = "SELECT SUM(count) FROM operation_minutes WHERE service_id = ? AND name = ?"
  #expect(wholeReads(in: ofABrief, plan: [ofItsName]) == [])
  #expect(
    wholeReads(in: ofABrief + " AND minute BETWEEN ? AND ?", plan: [ofItsName]) == [ofItsName])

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
    let project = try await store.write { tx in try tx.fill("a", batches: 2) }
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
        project: project, instance: "i", from: at, to: at.adding(300_000_000), limit: 10)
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
