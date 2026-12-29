import Domain
import OneSQLite

@testable import Store

extension WriteTx {
  /// Puts each process that a test made by a statement of its own, with 0 for its `life_node`, under the node that `sawInstance` would have kept it
  /// under. It holds a page of them at a time.
  func putMadeLivesUnderTheirNodes() throws {
    var passed: Int64 = 0
    while true {
      let page = try db.rows(
        """
        SELECT rowid AS id, started_at, \(sql: livedUntil) AS ended_at FROM instances WHERE rowid > \(passed) ORDER BY rowid LIMIT 5000
        """)
      guard let last = page.last else { return }
      passed = try last["id"]
      let nodes = try page.map { row -> [Int64] in
        [
          try row["id"], lifeNode(from: try row.raw("started_at"), to: try row.raw("ended_at")),
        ]
      }
      try db.execute(
        """
        UPDATE instances SET life_node = made.value ->> 1 FROM json_each(\(try storedJSON(nodes))) AS made
        WHERE instances.rowid = made.value ->> 0
        """)
    }
  }
}
