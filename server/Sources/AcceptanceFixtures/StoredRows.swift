import Foundation
import VigilHarness

/// The `sql` blocks of RUNBOOK.md, in its order.
func runbookQueries() throws -> [String] {
  let runbook = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
  return runbook.components(separatedBy: "```sql\n").dropFirst().compactMap {
    $0.components(separatedBy: "```").first
  }
}

/// The rows of a query on the server's database, each its columns joined by `|`, as `sqlite3` prints them.
func stored(_ server: Server, _ query: String) throws -> [String] {
  try command([
    "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path, query,
  ]).split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
}

/// The rows of each statement of the one query of RUNBOOK.md that holds `text`, on the server's own database: what an
/// operator reads there and no agent's answer says, as the exposure of a release or the deploys before the newest.
func runbookRows(_ server: Server, _ text: String, _ replacing: [(String, String)]) throws -> [Data]
{
  let queries = try runbookQueries().filter { $0.contains(text) }
  guard queries.count == 1, var query = queries.first else {
    throw HarnessError(
      description: "\(queries.count) queries of RUNBOOK.md hold \(text), and one is read here")
  }
  for (placeholder, value) in replacing {
    query = query.replacing(placeholder, with: value)
  }
  return try query.split(separator: ";\n").map { statement in
    let answer = try command([
      "sqlite3", "-bail", "-json", server.folder.appending(path: "vigil.db").path,
      String(statement),
    ])
    // no row is no text, and no array of none
    return Data((answer.isEmpty ? "[]" : answer).utf8)
  }
}

/// The id of a project, as a query names it.
private func id(ofProject slug: String) -> String {
  "(SELECT id FROM projects WHERE slug = '\(slug)')"
}

/// A deploy as it is stored.
struct StoredDeploy: Decodable {
  struct Range {
    var commits: [String]?
    var unknown: String?
  }
  struct Rose: Equatable {
    var rule: String
    var group: Int64?
  }
  struct Missing: Decodable {
    var kind: String
    var id: String
  }
  struct Unsymbolicated: Decodable {
    var errors: Int
    var missing: Listed
    struct Listed: Decodable {
      var rows: [Missing]
      var count: Int
    }
  }
  struct Verification {
    /// watching or decided.
    var state: String
    var verdict: String?
    var reason: String?
    var regressions: [Rose]?
    var unsymbolicated: Unsymbolicated?
    var pendingReports: Int?
    var waitsForFixes: [Int64]?
  }
  var id: Int64
  var service: String
  var version: String
  var range: Range
  var verification: Verification
  var findings: [Int64]

  /// The JSON of a value with a case, as its column holds it: `{"<case>": {…}}`.
  private struct StoredRange: Decodable {
    struct Known: Decodable { var commits: [String] }
    struct Unknown: Decodable { var reason: String }
    var known: Known?
    var unknown: Unknown?
  }
  private struct StoredVerification: Decodable {
    struct Watching: Decodable { var waitsFor: [Int64] }
    struct Decided: Decodable {
      struct Reason: Decodable { var reason: String? }
      /// Its rule's case, by the name of it, with the numbers that rule compared.
      typealias Regression = [String: Compared]
      struct Compared: Decodable { var group: Int64? }
      struct Evidence: Decodable {
        var unsymbolicated: Unsymbolicated
        var pendingReports: Int
      }
      var verdict: [String: Reason]
      struct Found: Decodable { var regressions: [Regression] }
      var evidence: Evidence
      var found: Found
    }
    var watching: Watching?
    var decided: Decided?
  }
  private enum CodingKeys: String, CodingKey {
    case id, service, version, range, verification, findings
  }

  init(from decoder: any Decoder) throws {
    let row = try decoder.container(keyedBy: CodingKeys.self)
    func json<Value: Decodable>(_ key: CodingKeys) throws -> Value {
      try JSONDecoder().decode(
        Value.self, from: Data(try row.decode(String.self, forKey: key).utf8))
    }
    id = try row.decode(Int64.self, forKey: .id)
    service = try row.decode(String.self, forKey: .service)
    version = try row.decode(String.self, forKey: .version)
    findings = (try json(.findings) as [Int64]).sorted()
    let storedRange: StoredRange = try json(.range)
    range = Range(commits: storedRange.known?.commits, unknown: storedRange.unknown?.reason)
    let stored: StoredVerification = try json(.verification)
    if let decided = stored.decided {
      let evidence = decided.evidence
      verification = Verification(
        state: "decided", verdict: decided.verdict.keys.first,
        reason: decided.verdict.values.first?.reason,
        regressions: decided.found.regressions.flatMap { regression in
          regression.map { Rose(rule: $0.key, group: $0.value.group) }
        }, unsymbolicated: evidence.unsymbolicated.errors > 0 ? evidence.unsymbolicated : nil,
        pendingReports: evidence.pendingReports > 0 ? evidence.pendingReports : nil)
    } else {
      let waitsFor = stored.watching?.waitsFor ?? []
      verification = Verification(
        state: "watching", waitsForFixes: waitsFor.isEmpty ? nil : waitsFor)
    }
  }
}

/// The project's deploys, the newest first.
func deploys(_ server: Server, _ project: String = "shop") throws -> [StoredDeploy] {
  let rows = try runbookRows(
    server, "d.previous_id, d.range", [("?", id(ofProject: project))])
  return try JSONDecoder().decode([StoredDeploy].self, from: rows[0]).reversed()
}

/// What a release's app counted: its sessions, those that crashed, and how many of each the counts were made of.
struct Exposure: Decodable, Equatable {
  var units: Double
  var sampled: Int
  var crashed: Double
  var crashedSampled: Int

  enum CodingKeys: String, CodingKey {
    case units, crashed
    case sampled = "units_sampled"
    case crashedSampled = "crashed_sampled"
  }
}

/// What the project's app or server counted, by release.
func exposure(_ server: Server, _ project: String = "shop", kind: String = "app") throws
  -> [Exposure]
{
  let service =
    "(SELECT id FROM services WHERE kind = '\(kind)' AND project_id = \(id(ofProject: project)))"
  return try JSONDecoder().decode(
    [Exposure].self, from: try runbookRows(server, "AS units_sampled", [("?", service)])[0])
}

/// The sessions and crashed sessions sampled of the project's app. The tests that ask it send launches sampled at the
/// rate 1, so each weighs 1 and the estimate is what was sampled: a release whose two differ is refused.
func sessions(_ server: Server, _ project: String = "shop") throws -> (Int, Int) {
  let rows = try exposure(server, project)
  for row in rows
  where row.units != Double(row.sampled) || row.crashed != Double(row.crashedSampled) {
    throw HarnessError(
      description: "a release's estimate is not what was sampled at weight 1: \(row)")
  }
  return (rows.reduce(0) { $0 + $1.sampled }, rows.reduce(0) { $0 + $1.crashedSampled })
}
