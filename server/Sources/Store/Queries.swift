public import Domain
import OneSQLite

/// How many rows a read has whatever its limit, which each of its rows says as `among`.
func among(_ rows: [SQLiteRow]) throws -> Int {
  try rows.first.map { try $0["among"] } ?? 0
}

extension ToolCallCount {
  init(row: SQLiteRow) throws {
    self.init(
      tool: try row["tool"], token: try row["token"], calls: try row["calls"],
      bytes: try row["bytes"])
  }
}

extension ReadTx {
  /// Each tool's calls by token from `firstDay` on with their answers' bytes, by tool and token.
  public func toolCalls(fromDay firstDay: Int64) throws -> [ToolCallCount] {
    try db.rows(
      """
      SELECT tool, token, SUM(calls) AS calls, SUM(bytes) AS bytes FROM tool_days WHERE day >= \(firstDay)
      GROUP BY tool, token ORDER BY tool, token
      """
    ).map(ToolCallCount.init(row:))
  }
}

extension WriteTx {
  /// Counts one call of a tool by a token on a day (days since the epoch, UTC), and the bytes of its answer.
  public func countToolCall(tool: String, token: TokenName, day: Int64, bytes: Int) throws {
    try db.execute(
      """
      INSERT INTO tool_days (day, tool, token, calls, bytes)
      VALUES (\(day), \(tool), \(token.rawValue), 1, \(bytes))
      ON CONFLICT DO UPDATE SET calls = calls + 1, bytes = bytes + excluded.bytes
      """)
  }
}
