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
  /// The window is longer than `maxLogsWindow`.
  case tooLong(Window)
  case noGroup(GroupID, project: String, service: String)
  case noOperation(String, project: String, service: String)
  /// The id names no finding and no project's setup item.
  case noFinding(String)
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

/// Whose clock the times of a window are by.
public enum WindowClock {
  case servers
  /// A line's: one written by a clock that was behind is kept from its arrival, however old its time.
  case instances
}

/// Where the kept days begin by the server's clock: a window of its times that ends before is refused.
func startOfKept(now: Timestamp) -> Timestamp {
  Timestamp(clampingMilliseconds: now.adding(-Int64(keptDays) * 86_400_000_000).milliseconds)
}

/// The window a query reads: the last `defaultWindowHours` unless given, refused where it ends before the kept days by
/// the server's clock. Left out, the end of one of counts is the last whole minute's, as they are kept by the minute and
/// the one still filling would order a page's rows anew under the page after it.
public func window(
  from: Timestamp?, to: Timestamp?, now: Timestamp, by clock: WindowClock
) throws(QueryRefusal) -> Window {
  // what an answer shows of a time is whole milliseconds, and its window is what the next call is asked of
  let length = defaultWindowHours * 3_600_000_000
  let minute = Timestamp(rawValue: now.minute * 60_000_000)
  let asked: (from: Timestamp, to: Timestamp) =
    switch (to, clock) {
    case (let to?, _): (to.adding(-length), to)
    case (nil, .servers): (minute.adding(-length), minute.adding(-1_000))
    case (nil, .instances):
      (
        Timestamp(clampingMilliseconds: now.milliseconds).adding(-length),
        Timestamp(clampingMilliseconds: now.milliseconds)
      )
    }
  let start = from ?? asked.from
  guard start <= asked.to else {
    throw .fromAfterTo(
      Window(from: start, to: asked.to, keptFrom: nil), isToLeftOut: to == nil)
  }
  let (from, to) = (start, asked.to)
  let keptFrom = startOfKept(now: now)
  guard to >= keptFrom || clock == .instances else { throw .outOfRetention(keptFrom: keptFrom) }
  return Window(from: from, to: to, keptFrom: from < keptFrom ? keptFrom : nil)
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
        service: service.id, window: window, releases: maxReleasesInARow + 1, skip: skip,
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
          id, service: service.id, window: window, releases: maxReleasesOfOne + 1)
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

  /// A service's operations with a run or a problem in the window, past the first `skip`.
  public func operations(slug: String, service: String, window: Window, skip: Int)
    async throws(QueryRefusal) -> OperationsAnswer
  {
    try await query(slug, service: service, window: window) { service, of, tx in
      let names = try tx.operationNames(
        service: service.id, window: window, skip: skip, limit: maxOperationRows)
      let operations = try names.map { name in
        QueriedOperation(
          name: name,
          parts: try tx.operationParts(
            service: service.id, name: name, window: window, by: .release,
            limit: maxReleasesInARow + 1))
      }
      return OperationsAnswer(
        of: of,
        releases: try tx.releases(
          operations.rows.flatMap { $0.parts.prefix(maxReleasesInARow) }.map {
            ReleaseID(rawValue: $0.part)
          }), operations: operations, skipped: skip)
    }
  }

  /// One operation of a service, by release and by hour in the window, with why its kept problems were ones.
  public func operation(_ operation: String, slug: String, service name: String, window: Window)
    async throws(QueryRefusal) -> OperationAnswer
  {
    try await query(slug, service: name, window: window) { service, of, tx in
      guard try tx.hasOperation(operation, service: service.id) else {
        throw QueryRefusal.noOperation(operation, project: slug, service: name)
      }
      let byRelease = try tx.operationParts(
        service: service.id, name: operation, window: window, by: .release,
        limit: maxReleasesOfOne + 1)
      return OperationAnswer(
        of: of, name: operation,
        releases: try tx.releases(
          byRelease.prefix(maxReleasesOfOne).map { ReleaseID(rawValue: $0.part) }),
        byRelease: byRelease,
        byHour: try tx.operationParts(
          service: service.id, name: operation, window: window, by: .hour, limit: maxHourRows + 1),
        reasons: try tx.problemReasons(
          service: service.id, name: operation, window: window, limit: maxReasonRows + 1))
    }
  }

  /// A trace of the project, across its services.
  public func trace(_ id: String, slug: String) async throws(QueryRefusal) -> TraceAnswer {
    try await query { tx in
      let project = try existing(slug, tx)
      return TraceAnswer(
        project: slug, id: id,
        trace: try tx.trace(id, services: try tx.services(project: project).map(\.id)),
        fullDays: try tx.fullDays(of: project, from: 0))
    }
  }

  /// A page of a service's lines at or above `severity` in the window by their instances' clocks. The kept days
  /// bound arrival, so a window that begins before them holds the lines stamped there by a clock that was behind.
  public func logs(
    slug: String, service: String, window: Window, severity: Severity?, instance: String?,
    attribute: Attribute?, holds: String?, skip: Int, limit: Int
  ) async throws(QueryRefusal) -> LogsAnswer {
    guard window.to <= window.from.adding(maxLogsWindow) else {
      throw .tooLong(window)
    }
    return try await query(slug, service: service, window: window) { service, of, tx in
      let filter = LineFilter(
        severities: severity.map { asked in Severity.allCases.filter { $0 >= asked } },
        instance: instance, attribute: attribute, text: holds)
      let page = try tx.linePage(
        service: service.id, filter, window: window, skip: skip, limit: limit)
      return LogsAnswer(
        of: of, severity: severity, instance: instance, attribute: attribute, holds: holds,
        skipped: skip, limit: limit, lines: page.lines, skippedAtItsFirst: page.skippedAtItsFirst,
        fullDays: try tx.fullDays(of: try existing(slug, tx), from: window.from.day))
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
