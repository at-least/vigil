public import AgentAnswers
import Blobs
public import Domain
import Foundation
import Store

/// A refused query, worded once by HTTP.
public enum QueryRefusal: Error, Equatable, Sendable {
  case noProject(slug: String)
  /// The project has no such service, but these.
  case noService(String, project: String, services: [String])
  /// The window ends before the kept data starts.
  case outOfRetention(keptFrom: Timestamp)
  /// `isToLeftOut` of one whose end the call did not name, so its refusal says where that is.
  case fromAfterTo(Window, isToLeftOut: Bool)
  case noGroup(GroupID, project: String, service: String)
  /// The read ran past `queryTimeLimit` and was interrupted.
  case timedOut
  /// The read never ran: other reads held every reader for `queryTimeLimit`, or the call was cancelled first.
  case neverRan
  /// A read met what is lost of the database.
  case databaseLost(DatabaseLost)
  /// The database or a body did not read: the server's fault, its error for the journal.
  case storage(String)
}

/// How long an agent's question may hold a reader: a question past it is refused, never retried unchanged.
public let queryTimeLimit: Duration = .seconds(10)

/// Where the kept days begin: a window that ends before is refused.
func startOfKept(now: Timestamp) -> Timestamp {
  Timestamp(clampingMilliseconds: now.adding(-Int64(keptDays) * 86_400_000_000).milliseconds)
}

/// The window a query reads: the last `defaultWindowHours` unless given, refused where it ends before the kept days.
public func askedWindow(from: Timestamp?, to: Timestamp?, now: Timestamp) throws(QueryRefusal)
  -> Window
{
  // what an answer shows of a time is whole milliseconds, and its window is what the next call is asked of
  let end = to ?? Timestamp(clampingMilliseconds: now.milliseconds)
  let start = from ?? end.adding(-defaultWindowHours * 3_600_000_000)
  guard start <= end else {
    throw .fromAfterTo(Window(from: start, to: end, keptFrom: nil), isToLeftOut: to == nil)
  }
  let keptFrom = startOfKept(now: now)
  guard end >= keptFrom else { throw .outOfRetention(keptFrom: keptFrom) }
  return Window(from: start, to: end, keptFrom: start < keptFrom ? keptFrom : nil)
}

extension Service {
  /// An agent's read: on a snapshot, interrupted past `queryTimeLimit`.
  func query<T: Sendable>(_ body: @Sendable (ReadTx) throws -> T)
    async throws(QueryRefusal)
    -> T
  {
    do {
      return try await store.read(within: queryTimeLimit, body)
    } catch let refusal as QueryRefusal {
      throw refusal
    } catch StoreError.timedOut {
      throw .timedOut
    } catch StoreError.noReader {
      throw .neverRan
    } catch is CancellationError {
      throw .neverRan
    } catch let lost as DatabaseLost {
      throw .databaseLost(lost)
    } catch {
      throw .storage(String(describing: error))
    }
  }

  /// A body's bytes, its failure the server's.
  func body(_ key: String) throws(QueryRefusal) -> Data {
    do {
      return try blobs.read(BlobKey(rawValue: key))
    } catch {
      throw .storage(String(describing: error))
    }
  }

  /// A query of one service in a window, `read` given the service's row and what the answer says it is of.
  func query<T: Sendable>(
    _ slug: String, service name: String, window: Window,
    _ read: @escaping @Sendable (StoredService, ServiceWindow, ReadTx) throws -> T
  ) async throws(QueryRefusal) -> T {
    try await query { tx in
      let project = try existing(slug, tx)
      guard let service = try tx.service(project: project, name: name) else {
        throw QueryRefusal.noService(
          name, project: slug, services: try tx.services(project: project).map(\.name))
      }
      return try read(
        service,
        ServiceWindow(project: slug, service: name, kind: service.kind, window: window), tx)
    }
  }

  private func existing(_ slug: String, _ tx: ReadTx) throws -> ProjectID {
    guard let project = try tx.project(slug: slug) else {
      throw QueryRefusal.noProject(slug: slug)
    }
    return project.id
  }

  /// A service's groups with events in the window, past the first `skip`.
  public func groups(slug: String, service: String, window: Window, skip: Int)
    async throws(QueryRefusal) -> GroupsAnswer
  {
    try await query(slug, service: service, window: window) { service, of, tx in
      // a release more than is shown tells that there are older ones
      let groups = try tx.groups(
        of: service, window: window, releases: maxReleasesInARow + 1, skip: skip,
        limit: maxGroupRows)
      return GroupsAnswer(
        of: of,
        releases: try tx.releases(
          groups.rows.flatMap { $0.byRelease.prefix(maxReleasesInARow).map(\.release) }),
        groups: groups, skipped: skip)
    }
  }

  /// One group of a service, with its reports in the window past the newest `skip`.
  public func group(_ id: GroupID, slug: String, service name: String, window: Window, skip: Int)
    async throws(QueryRefusal) -> GroupAnswer
  {
    try await query(slug, service: name, window: window) { service, of, tx in
      guard
        let group = try tx.group(
          id, of: service, window: window, releases: maxReleasesOfOne + 1)
      else { throw QueryRefusal.noGroup(id, project: slug, service: name) }
      let reports = try tx.groupReports(
        id, window: window, skip: skip, limit: maxGroupReportRows + 1)
      let page = Array(reports.prefix(maxGroupReportRows))
      return GroupAnswer(
        of: of,
        releases: try tx.releases(
          group.byRelease.prefix(maxReleasesOfOne).map(\.release) + page.map(\.release)),
        group: group, reports: page, skipped: skip, isCut: reports.count > page.count,
        hours: skip > 0 ? [] : try tx.groupHours(id, window: window, limit: maxHourRows + 1))
    }
  }

  /// A report with its body where that is kept, past the first `skip` parts of it; nil where no report has the id.
  public func report(_ id: ReportID, skip: Int) async throws(QueryRefusal) -> ReportAnswer? {
    guard let report = try await query({ tx in try tx.report(id) }) else { return nil }
    return ReportAnswer(report: report, body: try report.blobKey.map(body), skipped: skip)
  }

  /// Counts one call of a tool by a token on the day of `now`, and the bytes of its answer.
  public func countToolCall(tool: String, token: TokenName, bytes: Int, now: Timestamp) async throws
  {
    try await store.write { tx in
      try tx.countToolCall(tool: tool, token: token, day: now.day, bytes: bytes)
    }
  }
}
