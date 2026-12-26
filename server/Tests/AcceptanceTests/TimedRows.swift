import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

// What the tests of the two methods that send all (SendBatch, SendServerBatch) read of the server's database.

let hourMilliseconds: Int64 = 3_600_000

/// The rows of a query on the server's database, each its columns joined by `|`, as `sqlite3` prints them.
func stored(_ server: Server, _ query: String) throws -> [String] {
  try command([
    "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path, query,
  ]).split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
}

/// Changes the server's database by hand, for a state that would take a test hours to come to.
func change(_ server: Server, _ statement: String) throws {
  try command([
    "sqlite3", "-bail", "-cmd", ".timeout 10000", server.folder.appending(path: "vigil.db").path,
    statement,
  ])
}

/// What was counted of each name, part, outcome, word and hour, as `RunTally` writes it. The runs of the buckets are held to
/// the row's own number too.
func countedRuns(_ server: Server) throws -> [String] {
  try stored(
    server,
    """
    SELECT name, kind, part, outcome, word, hour, runs, SUM(value ->> 1), SUM(value ->> 2), SUM(value ->> 3)
    FROM run_hours JOIN run_ends ON run_ends.id = end_id JOIN run_names ON run_names.id = name_id, json_each(durations -> 'buckets')
    GROUP BY end_id, release_id, hour
    """
  ).sorted()
}

/// What a test sent of runs, counted by itself.
struct RunTally {
  private var runs: [String: (count: Int, database: Int64, outside: Int64)] = [:]

  mutating func add(
    _ name: String, kind: String, part: String = "", outcome: String, word: String = "",
    atMilliseconds: Int64, database: Int64 = 0, outside: Int64 = 0
  ) {
    let key = "\(name)|\(kind)|\(part)|\(outcome)|\(word)|\(atMilliseconds / hourMilliseconds)"
    var sum = runs[key] ?? (0, 0, 0)
    sum = (sum.count + 1, sum.database + database, sum.outside + outside)
    runs[key] = sum
  }

  var rows: [String] {
    runs.map { "\($0)|\($1.count)|\($1.count)|\($1.database)|\($1.outside)" }.sorted()
  }

  var count: Int { runs.values.reduce(0) { $0 + $1.count } }
}

/// The tables that the methods of today fill, and that those that send all leave alone.
private let countedByToday = [
  "deploys", "error_minutes", "exposure_minutes", "group_installs", "group_releases",
  "group_shares", "lines",
  "operation_minutes", "operation_names", "operations", "project_days", "release_installs",
  "service_days",
  "unsymbolicated_minutes",
]

/// Those of `countedByToday` that hold a row.
func filledByToday(_ server: Server) throws -> [String] {
  try stored(
    server,
    countedByToday.map { "SELECT '\($0)' WHERE EXISTS (SELECT 1 FROM \($0))" }
      .joined(separator: " UNION ALL "))
}

/// The last line of the journal of a message, as its JSON.
func lastLine(_ server: Server, _ msg: String) async throws -> String {
  try await waitForJournal(server, #""msg":"\#(msg)""#)
  return try server.journal().last { $0.contains(#""msg":"\#(msg)""#) } ?? ""
}

/// Ends the test where a query's rows are not `rows`, both shown.
func requireRows(
  _ server: Server, _ query: String, is rows: [String],
  sourceLocation: SourceLocation = #_sourceLocation
) throws {
  let found = try stored(server, query)
  try #require(found == rows, sourceLocation: sourceLocation)
}
