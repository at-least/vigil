import OneSQLite
import Testing

@testable import Store

/// The columns that refer to another table's row and that no index begins with, each with why none is needed. SQLite reads
/// the whole of the table for each row deleted of the one referred to, also where no row is left that refers to it.
private let withoutAnIndex: [String: String] = [
  "ingest_keys.project_id": "some keys a project, read once as a project is deleted",
  "service_days.origin_service_id":
    "a service has a row a day and origin for the kept days alone, read once for each service deleted",
]

/// `project delete` deletes a release, a service, a group and a project while every other write waits, and SQLite looks in
/// each table that refers to one for the rows it takes along.
@Test func theRowsAForeignKeyTakesAlongAreFoundThroughAnIndex() async throws {
  try await withStore { store, _ in
    let keys = try await store.storedValues(
      ["child", "column"],
      """
      SELECT made.name AS child, held."from" AS "column" FROM sqlite_schema AS made,
      pragma_foreign_key_list(made.name) AS held WHERE made.type = 'table' ORDER BY 1, 2
      """
    ).map { $0.map { String($0.dropFirst("TEXT ".count)) } }
    #expect(keys.count > 30, "\(keys)")
    var scanned: [String] = []
    for key in keys {
      let plan = try await store.storedValues(
        ["detail"],
        """
        EXPLAIN QUERY PLAN SELECT 1 FROM \(identifier: key[0]) WHERE \(identifier: key[1]) = 1
        """
      ).flatMap { $0 }
      let isSought = plan.contains { $0.contains(" (\(key[1])=?") }
      if !isSought { scanned.append("\(key[0]).\(key[1])") }
    }
    #expect(
      scanned == withoutAnIndex.keys.sorted(),
      "give each on the left alone an index that begins with it, in Schema.swift, or say here why it needs none"
    )
  }
}
