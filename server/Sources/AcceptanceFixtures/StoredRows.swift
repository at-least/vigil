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
