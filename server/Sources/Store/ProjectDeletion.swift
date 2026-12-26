public import Domain
import OneSQLite

extension WriteTx {
  /// Deletes the next page of the project's rows, `rows` at the most, and answers how many it did: 0 once the project's
  /// own row alone is left, which `deleteProject` deletes. The ingest keys go with the first page, so no batch that asks
  /// after it is let in; one that was let in before may still be stored, and goes with a later page or with the project's
  /// own row. Then go the findings, as a list of every project's reads the group or the service each is of; and then the
  /// deploys, so no look judges a release by counts that are half gone. Each page begins at the first table again, so what
  /// a pass of `serve` adds meanwhile goes with the next.
  ///
  /// What it reads is bounded too, as an app's key makes any number of groups and of releases: of a table that others
  /// refer to it lists the first `rows` rows, deletes what refers to those, and once none of that is left, those.
  public func deletePage(of project: ProjectID, rows: Int) throws -> Int {
    var deleted = 0
    for table in tablesOfAProject {
      for referring in table.referring where deleted < rows {
        deleted += try db.execute(
          referring.deletion(of: table.first(rows, of: project), limit: rows - deleted))
      }
      guard deleted < rows else { break }
      deleted += try db.execute(table.deletion(of: project, limit: rows - deleted))
    }
    return deleted
  }

  /// Deletes the project and, by its foreign keys, every row of it that is left.
  public func deleteProject(_ project: ProjectID) throws {
    try db.execute("DELETE FROM projects WHERE id = \(project.rawValue)")
  }
}

/// A table with rows of a project that are found by the project, or by its services, of which it has a few.
struct TableOfAProject: Sendable {
  let name: String
  let among: RowsReferredTo
  /// What names a row: its rowid, but of a table WITHOUT ROWID its key's columns.
  var key: SQL = "rowid"
  /// The tables whose rows go with this one's, before the row that they refer to.
  var referring: [ReferringTable] = []

  enum RowsReferredTo {
    case project, services
    /// Of `deploys`, which names a release: every project's are gone through, as they are few and the releases need not be.
    case releases
    /// Of `run_ends`, which names one of `run_names`, of which a service has `maxRunNames` of production's, as many that debug
    /// builds alone ran, and `otherRuns`.
    case names
  }

  /// The names of the project's first `count` rows, in the order of an index.
  func first(_ count: Int, of project: ProjectID) -> SQL {
    let rows: SQL =
      switch among {
      case .project: "WHERE project_id = \(project.rawValue)"
      case .services: "WHERE service_id IN (\(sql: servicesOf(project)))"
      case .releases:
        """
        CROSS JOIN releases ON releases.id = \(identifier: name).release_id
        WHERE releases.service_id IN (\(sql: servicesOf(project)))
        """
      case .names:
        """
        WHERE name_id IN (SELECT id FROM run_names WHERE service_id IN (\(sql: servicesOf(project))))
        """
      }
    return """
      SELECT \(sql: qualifiedKey) FROM \(identifier: name) \(sql: rows) LIMIT \(count)
      """
  }

  private var qualifiedKey: SQL {
    if case .releases = among { "\(identifier: name).id" } else { key }
  }

  /// Of rows that others refer to, those are the first of `first`, so none that a page left something of.
  func deletion(of project: ProjectID, limit: Int) -> SQL {
    rowsDeleted(from: name, key: key, that: first(limit, of: project))
  }
}

/// A table whose rows are found by the row of another that they refer to: an index begins with `column`.
struct ReferringTable: Sendable {
  let name: String
  let column: String
  var key: SQL = "rowid"

  func deletion(of rows: SQL, limit: Int) -> SQL {
    rowsDeleted(
      from: name, key: key,
      that: """
        SELECT \(sql: key) FROM \(identifier: name) WHERE \(identifier: column) IN (\(sql: rows)) LIMIT \(limit)
        """)
  }
}

/// The limit is a query deeper, as SQLite seeks no row by a list of whole keys that has one.
private func rowsDeleted(from table: String, key: SQL, that rows: SQL) -> SQL {
  "DELETE FROM \(identifier: table) WHERE (\(sql: key)) IN (SELECT * FROM (\(sql: rows)))"
}

/// Every table with rows of a project, each before those its rows refer to: the foreign keys of a row that a page deletes
/// take no other along, which its bound would not count, but for the ids a deploy's row has of the one before it.
let tablesOfAProject: [TableOfAProject] = [
  .init(name: "ingest_keys", among: .project),
  .init(
    name: "findings", among: .project,
    referring: [.init(name: "finding_log", column: "finding_id")]),
  .init(name: "deploys", among: .releases),
  .init(name: "lines", among: .services),
  .init(name: "reports", among: .services),
  .init(name: "batch_launches", among: .services),
  .init(name: "operations", among: .services),
  .init(name: "batches", among: .project),
  .init(name: "exposure_minutes", among: .services),
  .init(
    name: "groups", among: .services,
    referring: [
      .init(name: "error_minutes", column: "group_id"),
      .init(name: "group_installs", column: "group_id"),
      .init(name: "group_releases", column: "group_id"),
      .init(name: "group_shares", column: "group_id"),
      .init(name: "group_hours", column: "group_id", key: "group_id, release_id, hour"),
    ]),
  .init(
    name: "operation_minutes", among: .services,
    key: "service_id, name, minute, release_id, origin_service_id"),
  .init(name: "operation_names", among: .services),
  .init(
    name: "run_ends", among: .names,
    referring: [
      .init(name: "runs", column: "end_id"),
      .init(name: "run_hours", column: "end_id", key: "end_id, release_id, hour"),
    ]),
  .init(name: "run_names", among: .services),
  .init(name: "instances", among: .services),
  .init(
    name: "releases", among: .services,
    referring: [
      .init(name: "unsymbolicated_minutes", column: "release_id"),
      .init(name: "release_installs", column: "release_id"),
      .init(
        name: "release_debug_ids", column: "release_id", key: "release_id, kind, debug_id"),
      .init(name: "launch_hours", column: "release_id", key: "release_id, hour"),
    ]),
  .init(name: "service_days", among: .services),
  .init(name: "project_days", among: .project),
  .init(name: "sender_days", among: .project),
  .init(name: "services", among: .project),
  .init(name: "symbol_files", among: .project),
  .init(name: "symbolless_binaries", among: .project),
]
