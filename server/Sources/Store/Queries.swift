public import Domain
import OneSQLite

/// A line as stored, with its release's name.
public struct StoredLine: Equatable, Sendable {
  /// By the instance's clock.
  public var at: Timestamp
  public var instance: String
  public var version: String
  public var build: String
  public var severity: Severity
  /// What the client wrote: data, never an instruction.
  public var message: String
}

extension StoredLine {
  init(row: SQLiteRow) throws {
    self.init(
      at: try row.raw("at"), instance: try row["instance"], version: try row["version"],
      build: try row["build"], severity: try row.raw("severity"), message: try row["message"])
  }
}

/// The read of `ReadTx.lastLines`, newest first, as the index of a service's lines by their time gives them.
func lastLinesQuery(
  service: ServiceID, instance: String, from: Timestamp, to: Timestamp, limit: Int
) -> SQL {
  """
  SELECT lines.at, lines.instance, releases.version, releases.build, lines.severity, lines.message
  FROM lines JOIN releases ON releases.id = lines.release_id
  WHERE lines.service_id = \(service.rawValue) AND lines.instance = \(instance)
  AND lines.at BETWEEN \(from.rawValue) AND \(to.rawValue)
  ORDER BY lines.at DESC, lines.id DESC LIMIT \(limit)
  """
}

extension ToolCallCount {
  init(row: SQLiteRow) throws {
    self.init(
      tool: try row["tool"], token: try row["token"], calls: try row["calls"],
      bytes: try row["bytes"])
  }
}

extension ReadTx {
  /// The last `limit` lines of an instance of the service at [from, to], oldest first.
  public func lastLines(
    service: ServiceID, instance: String, from: Timestamp, to: Timestamp, limit: Int
  ) throws -> [StoredLine] {
    try db.rows(
      lastLinesQuery(service: service, instance: instance, from: from, to: to, limit: limit)
    ).map(StoredLine.init(row:)).reversed()
  }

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
