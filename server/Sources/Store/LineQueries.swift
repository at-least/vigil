public import Domain
import OneSQLite

/// Which of a service's lines are asked for.
public struct LineFilter: Equatable, Sendable {
  /// The severities at or above the asked one; nil for every line.
  public var severities: [Severity]?
  public var instance: String?
  public var attribute: Attribute?
  /// What the message holds, letter case told apart.
  public var text: String?

  public init(
    severities: [Severity]?, instance: String?, attribute: Attribute?, text: String?
  ) {
    self.severities = severities
    self.instance = instance
    self.attribute = attribute
    self.text = text
  }
}

/// A page of a service's lines.
public struct LinePage: Equatable, Sendable {
  /// One more than the page holds, where more follow it.
  public var lines: [QueriedLine]
  /// How many of the lines left out before it are at its first line's time.
  public var skippedAtItsFirst: Int
}

/// The columns `QueriedInstance(row:)` reads, of a table joined with `releases` and `services`.
private func instanceColumns(of table: SQL) -> SQL {
  """
  services.name AS service, releases.version, releases.build, \(sql: table).instance,
  \(sql: table).counts, (SELECT host FROM instances WHERE instances.service_id = \(sql: table).service_id
  AND instances.instance = \(sql: table).instance) AS host
  """
}

extension QueriedInstance {
  init(row: SQLiteRow) throws {
    self.init(
      service: try row["service"], version: try row["version"], build: try row["build"],
      instance: try row["instance"], host: try row["host"], counts: try row["counts"])
  }
}

private let lineColumns: SQL = """
  lines.id, lines.at, lines.severity, lines.message, lines.attributes, lines.trace_id, lines.span_id,
  \(sql: instanceColumns(of: "lines"))
  """

extension QueriedLine {
  init(row: SQLiteRow) throws {
    self.init(
      at: try row.raw("at"), from: try QueriedInstance(row: row), severity: try row.raw("severity"),
      message: try row["message"], attributes: try row.json("attributes"),
      traceID: try row["trace_id"], spanID: try row["span_id"])
  }
}

/// The condition of `filter` but for its severities.
private func matches(_ filter: LineFilter) -> SQL {
  let attribute: SQL =
    if let asked = filter.attribute {
      """
      AND EXISTS (SELECT 1 FROM json_each(lines.attributes) AS held
      WHERE json_extract(held.value, '$.key') = \(asked.key) AND json_extract(held.value, '$.value') = \(asked.value))
      """
    } else { "" }
  let text: SQL =
    if let asked = filter.text { "AND instr(lines.message, \(asked)) > 0" } else { "" }
  return """
    (\(filter.instance) IS NULL OR lines.instance = \(filter.instance)) \(sql: attribute) \(sql: text)
    """
}

/// The read of `ReadTx.linePage`: the lines at or above a severity are each severity's own first ones, read by its index and
/// merged, as one read of several severities sorts all of the window's.
func linePageQuery(
  service: ServiceID, _ filter: LineFilter, window: Window, skip: Int, limit: Int
) -> SQL {
  func first(_ severity: Severity?) -> SQL {
    let of: SQL = if let severity { "AND lines.severity = \(severity.rawValue)" } else { "" }
    return """
      SELECT * FROM (SELECT lines.id, lines.at FROM lines WHERE lines.service_id = \(service.rawValue) \(sql: of)
      AND lines.at BETWEEN \(window.from.rawValue) AND \(window.last.rawValue) AND \(sql: matches(filter))
      ORDER BY lines.at, lines.id LIMIT \(skip + limit))
      """
  }
  var each: SQL = first(filter.severities?.first)
  for severity in filter.severities?.dropFirst() ?? [] {
    each = "\(sql: each) UNION ALL \(sql: first(severity))"
  }
  return """
    SELECT \(sql: lineColumns) FROM (\(sql: each) ORDER BY at, id LIMIT \(limit) OFFSET \(skip)) AS page
    CROSS JOIN lines ON lines.id = page.id JOIN releases ON releases.id = lines.release_id
    JOIN services ON services.id = lines.service_id ORDER BY lines.at, lines.id
    """
}

/// How many of the filter's lines stand before the one of the id at its time.
func linesBeforeQuery(
  service: ServiceID, _ filter: LineFilter, at time: Timestamp, before id: Int64
) -> SQL {
  // each severity's own by its index, and every one's by the index of times
  func before(_ severity: Severity?) -> SQL {
    let of: SQL = if let severity { "AND lines.severity = \(severity.rawValue)" } else { "" }
    return """
      SELECT lines.id FROM lines WHERE lines.service_id = \(service.rawValue) \(sql: of)
      AND lines.at = \(time.rawValue) AND lines.id < \(id) AND \(sql: matches(filter))
      """
  }
  var each: SQL = before(filter.severities?.first)
  for severity in filter.severities?.dropFirst() ?? [] {
    each = "\(sql: each) UNION ALL \(sql: before(severity))"
  }
  return "SELECT COUNT(*) FROM (\(sql: each))"
}

extension ReadTx {
  /// The service's lines of `filter` in the window by their instances' clocks, past the first `skip`: by time, then
  /// arrival, so a line that arrives later sorts after every one before it at its time and a skip still counts the same
  /// lines. At most `limit`, and one more where more follow.
  public func linePage(
    service: ServiceID, _ filter: LineFilter, window: Window, skip: Int, limit: Int
  ) throws -> LinePage {
    let rows = try db.rows(
      linePageQuery(service: service, filter, window: window, skip: skip, limit: limit + 1))
    guard skip > 0, let first = rows.first else {
      return LinePage(lines: try rows.map(QueriedLine.init(row:)), skippedAtItsFirst: 0)
    }
    let skipped =
      try db.value(
        linesBeforeQuery(
          service: service, filter, at: try first.raw("at"), before: try first["id"])) ?? 0
    return LinePage(lines: try rows.map(QueriedLine.init(row:)), skippedAtItsFirst: skipped)
  }
}

/// The most rows of a kind one answer reads of a trace in a service, the first to arrive: a client chooses a trace's id, and may send
/// any number of rows under one. Of each at its texts' bounds (Ingest's TextBounds) an answer holds up to 205 MB of lines, each a
/// message of 64 KiB and 32 attributes of 1,152 bytes, and 76 MB of operations; attributes of control characters alone are
/// six times as long in their JSON. A guess, measured on no app.
public let maxTraceRows = 2_000

/// The three reads of `ReadTx.trace` of one service, each by its table's index of traces and services, so another project's
/// rows of the same id are not read.
func traceQueries(service: ServiceID, _ traceID: String) -> (
  operations: SQL, lines: SQL, errors: SQL
) {
  func rows(_ columns: SQL, _ table: SQL, _ joined: SQL = "") -> SQL {
    """
    SELECT \(sql: columns) FROM \(sql: table) CROSS JOIN services ON services.id = \(sql: table).service_id
    JOIN releases ON releases.id = \(sql: table).release_id \(sql: joined)
    WHERE \(sql: table).trace_id = \(traceID) AND \(sql: table).service_id = \(service.rawValue)
    ORDER BY \(sql: table).id LIMIT \(maxTraceRows + 1)
    """
  }
  return (
    rows(
      """
      operations.span_id, operations.parent_span_id, operations.name, operations.started_at, operations.duration_us,
      operations.outcome, operations.reason, operations.attributes, operations.problem,
      \(sql: instanceColumns(of: "operations"))
      """, "operations"),
    rows(lineColumns, "lines"),
    rows(
      """
      reports.id, COALESCE(reports.at, reports.logged_at, reports.received_at) AS at, reports.group_id, groups.title,
      \(sql: instanceColumns(of: "reports"))
      """, "reports", "LEFT JOIN groups ON groups.id = reports.group_id")
  )
}

extension ReadTx {
  /// The services' rows of the trace, at most `maxTraceRows` of each kind in each.
  public func trace(_ id: String, services: [ServiceID]) throws -> QueriedTrace {
    var all = QueriedTrace(operations: [], lines: [], errors: [], hasMore: false)
    for service in services {
      let one = try trace(id, service: service)
      all.operations += one.operations
      all.lines += one.lines
      all.errors += one.errors
      all.hasMore = all.hasMore || one.hasMore
    }
    return all
  }

  private func trace(_ id: String, service: ServiceID) throws -> QueriedTrace {
    let queries = traceQueries(service: service, id)
    let operations = try db.rows(queries.operations).map { row in
      TracedOperation(
        from: try QueriedInstance(row: row), spanID: try row["span_id"],
        parentSpanID: try row["parent_span_id"], name: try row["name"],
        startedAt: try row.raw("started_at"), durationMicroseconds: try row["duration_us"],
        outcome: try row.raw("outcome"), reason: try row["reason"],
        attributes: try row.json("attributes"), isProblem: try row["problem"])
    }
    let lines = try db.rows(queries.lines).map(QueriedLine.init(row:))
    let errors = try db.rows(queries.errors).map { row in
      TracedError(
        report: try row.raw("id"), from: try QueriedInstance(row: row), at: try row.raw("at"),
        group: try row.rawIfAny("group_id"), title: try row["title"])
    }
    return QueriedTrace(
      operations: Array(operations.prefix(maxTraceRows)), lines: Array(lines.prefix(maxTraceRows)),
      errors: Array(errors.prefix(maxTraceRows)),
      hasMore: [operations.count, lines.count, errors.count].contains { $0 > maxTraceRows })
  }
}
