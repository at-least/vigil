public import Domain
import OneSQLite

extension WriteTx {
  /// Deletes the next page of the project's rows, `rows` at the most, and answers how many it did: 0 once the project's
  /// own row alone is left, which `deleteProject` deletes. The ingest keys go with the first page, so no batch is taken
  /// after it; then the findings, as a list of every project's reads the group or the service each is of; and then the
  /// deploys, so no look judges a release by counts that are half gone. Each page begins at the first table again, so what
  /// a pass of `serve` adds meanwhile goes with the next.
  public func deletePage(of project: ProjectID, rows: Int) throws -> Int {
    var deleted = 0
    for table in tablesOfAProject where deleted < rows {
      deleted += try db.execute(table.deletion(of: project, limit: rows - deleted))
    }
    return deleted
  }

  /// Deletes the project and, by its foreign keys, every row of it that is left.
  public func deleteProject(_ project: ProjectID) throws {
    try db.execute("DELETE FROM projects WHERE id = \(project.rawValue)")
  }
}

/// A table with rows of a project, and how they are found.
struct TableOfAProject: Sendable {
  let name: String
  /// The column an index of the table begins with, by which its rows are sought.
  let column: String
  let among: RowsReferredTo
  /// What names a row: its rowid, but of a table WITHOUT ROWID its key's columns.
  var key: SQL = "rowid"

  enum RowsReferredTo {
    case project, services, releases, groups, findings
  }

  /// The limit is a query deeper, as SQLite seeks no row by a list of whole keys that has one.
  func deletion(of project: ProjectID, limit: Int) -> SQL {
    let services = servicesOf(project)
    let rows: SQL =
      switch among {
      case .project: "\(project.rawValue)"
      case .services: services
      case .releases: "SELECT id FROM releases WHERE service_id IN (\(sql: services))"
      case .groups: "SELECT id FROM groups WHERE service_id IN (\(sql: services))"
      case .findings: "SELECT id FROM findings WHERE project_id = \(project.rawValue)"
      }
    return """
      DELETE FROM \(identifier: name) WHERE (\(sql: key)) IN (SELECT * FROM (SELECT \(sql: key) FROM \(identifier: name)
      WHERE \(identifier: column) IN (\(sql: rows)) LIMIT \(limit)))
      """
  }
}

/// Every table with rows of a project, each before those its rows refer to: the foreign keys of a row that a page deletes
/// take no other along, which its bound would not count, but for the ids a deploy's row has of the one before it.
let tablesOfAProject: [TableOfAProject] = [
  .init(name: "ingest_keys", column: "project_id", among: .project),
  .init(name: "finding_log", column: "finding_id", among: .findings),
  .init(name: "findings", column: "project_id", among: .project),
  .init(name: "deploys", column: "release_id", among: .releases),
  .init(name: "lines", column: "service_id", among: .services),
  .init(name: "reports", column: "service_id", among: .services),
  .init(name: "batch_launches", column: "service_id", among: .services),
  .init(name: "operations", column: "service_id", among: .services),
  .init(name: "batches", column: "project_id", among: .project),
  .init(name: "exposure_minutes", column: "service_id", among: .services),
  // by its releases, as a service has many times more groups
  .init(name: "error_minutes", column: "release_id", among: .releases),
  .init(name: "group_installs", column: "release_id", among: .releases),
  .init(name: "group_releases", column: "release_id", among: .releases),
  .init(name: "group_shares", column: "group_id", among: .groups),
  .init(name: "groups", column: "service_id", among: .services),
  .init(name: "unsymbolicated_minutes", column: "release_id", among: .releases),
  .init(
    name: "operation_minutes", column: "service_id", among: .services,
    key: "service_id, name, minute, release_id, origin_service_id"),
  .init(name: "operation_names", column: "service_id", among: .services),
  .init(name: "release_installs", column: "release_id", among: .releases),
  .init(
    name: "release_debug_ids", column: "release_id", among: .releases,
    key: "release_id, kind, debug_id"),
  .init(name: "releases", column: "service_id", among: .services),
  .init(name: "service_days", column: "service_id", among: .services),
  .init(name: "instances", column: "service_id", among: .services),
  .init(name: "services", column: "project_id", among: .project),
  .init(name: "symbol_files", column: "project_id", among: .project),
  .init(name: "symbolless_binaries", column: "project_id", among: .project),
]
