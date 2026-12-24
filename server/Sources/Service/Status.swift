public import AgentAnswers
public import Domain
import Findings
import Foundation
import Setup
import Store
import Verify

extension Service {
  /// What the status tool answers of every project, or of the one `slug` names: the status lines that stand now, and
  /// each service's newest deploy beside the time before it.
  public func status(slug: String?, now: Timestamp) async throws(QueryRefusal) -> ServerStatus {
    try await query { tx in
      let projects = try tx.projects().filter { slug == nil || $0.slug == slug }
        .map { try withNewestDeploys($0, tx) }
      if let slug, projects.isEmpty {
        throw QueryRefusal.noProject(slug: slug)
      }
      let keptFrom = sweepBounds(now: now, watching: try tx.watchingDeploys()).aggregatesBefore
        .minute
      var namesLeft = maxComparedNames
      let standing = try standingLines(tx, of: projects, now: now)
      return ServerStatus(
        lines: standing.lines,
        projects: try projects.map { project, services in
          let open = try tx.openFindings(project: project.id)
          return ProjectStatus(
            slug: project.slug,
            services: try services.map { service, newest in
              ServiceStatus(
                name: service.name, kind: service.kind,
                newest: try newest.map {
                  try compared(
                    $0, of: service.id, keptFrom: keptFrom, namesLeft: &namesLeft, tx, now: now)
                },
                open: open.filter { $0.service == service.id }.map { ($0.rule, $0.count) })
            })
        }, releasesUnread: standing.unread)
    }
  }
}

/// A project with its services by name, each with its newest deploy where it has one.
typealias DeployedProject = (
  project: Project, services: [(service: StoredService, newest: NewestDeploy?)]
)

func withNewestDeploys(_ project: Project, _ tx: ReadTx) throws -> DeployedProject {
  (
    project,
    try tx.services(project: project.id).map { ($0, try tx.newestDeploy(of: $0.id)) }
  )
}

/// The operation names one status reads the windows of: past them a service's operations are not compared, and the
/// answer says so, where one of many services would else run past `queryTimeLimit` and answer nothing. A guess: a name
/// with a run each minute of both days takes some milliseconds.
let maxComparedNames = 4 * maxOperationNames

/// The deploy beside the time before it, where the counts of both are kept, as they are from the minute `keptFrom` on: a
/// day of which a part is swept is no day to compare with. Its operations are read only while their names are within
/// `namesLeft`, which they are taken from.
private func compared(
  _ deploy: NewestDeploy, of service: ServiceID, keptFrom: Int64, namesLeft: inout Int,
  _ tx: ReadTx, now: Timestamp
) throws -> ComparedDeploy {
  let minutes = deploy.watched.comparedMinutes(at: now)
  func compared(_ comparison: ComparedDeploy.Comparison?) -> ComparedDeploy {
    ComparedDeploy(
      id: deploy.id, version: deploy.version, build: deploy.build, watched: deploy.watched,
      previousWithin: deploy.previousAt.flatMap {
        minutes.before.contains($0.minute) ? $0 : nil
      }, verification: deploy.verification, keptFrom: startOfKept(now: now),
      comparison: comparison)
  }
  // the time before begins first
  guard minutes.before.lowerBound >= keptFrom else { return compared(nil) }
  let names = try tx.operationNameCount(of: service)
  let areOperationsRead = names <= namesLeft
  if areOperationsRead {
    namesLeft -= names
  }
  let exposures = try tx.exposures(
    service: service, release: deploy.release, before: minutes.before, after: minutes.after)
  let errors = try tx.errorEvents(
    service: service, release: deploy.release, before: minutes.before, after: minutes.after)
  let operations =
    areOperationsRead
    ? try tx.operationWindows(
      service: service, release: deploy.release, before: minutes.before, after: minutes.after) : []
  return compared(
    ComparedDeploy.Comparison(
      before: .init(
        exposure: exposures.before, errors: errors.before,
        failed: failureShare(of: operations.flatMap { $0.origins.map(\.before) })),
      after: .init(
        exposure: exposures.after, errors: errors.after,
        failed: failureShare(of: operations.flatMap { $0.origins.map(\.after.runs) })),
      moved: movedMost(operations, limit: maxMovedOperations), areOperationsRead: areOperationsRead)
  )
}

/// The status lines of the server and of `projects` that stand now, read in `tx`, and how many releases were not read for
/// them (`newestReleases`).
func standingLines(_ tx: ReadTx, of projects: [DeployedProject], now: Timestamp) throws
  -> (lines: [StatusLine], unread: Int)
{
  var unread = 0
  let fixed = try tx.fixedFindings()
  let week = now.adding(-untrackedWeek).minute...now.minute
  let facts = try projects.map { project, services in
    let (releases, unreadOfIt) = try newestReleases(
      of: project.id, services: services.map(\.service.id), tx, now: now)
    unread += unreadOfIt.reduce(0) { $0 + $1.count }
    let gaps = setupGaps(of: releases)
    return ProjectFacts(
      slug: project.slug,
      services: try services.map { service, newest in
        ServiceFacts(
          name: service.name, lastBatchAt: service.lastBatchAt, hasDeploy: newest != nil,
          unregistered: unregistered(gaps.rows, of: service.name, project: project.slug),
          unsymbolicatedWeek: try tx.unsymbolicated(
            service: service.id, of: project.id, minutes: week
          ).map {
            UnsymbolicatedWeek(
              errors: $0.errors, missing: $0.missing, awaited: $0.awaited,
              lastMinute: $0.lastMinute,
              newestUnreadable: try tx.newestReportOfAnUnreadableFile(
                service: service.id, since: week.lowerBound),
              areReleasesUnread: unreadOfIt.contains { $0.service == service.id })
          },
          newestPastTheNames: try tx.newestPastTheOperationNames(
            of: service.id, minutes: week, limit: maxNewestNames),
          fullOfNewReleases: try [now.day, now.day - 1].first { day in
            try tx.unregisteredReleases(of: service.id, madeOn: day) >= maxNewReleasesPerDay
          }, fullReleases: fullReleases(releases, of: service.name))
      },
      fixes: fixed.filter { $0.projectID == project.id }.map {
        FixFacts(
          finding: $0.id, rule: fixRule(of: $0.evidence, outcome: $0.groupOutcome),
          commit: $0.commit, declaredAt: $0.declaredAt, deploys: $0.deploys)
      },
      setupGaps: (gaps.count, gaps.isAtLeast),
      fullOfNewGroups: try [now.day, now.day - 1].first { day in
        try tx.newGroups(on: day, of: project.id) >= maxNewGroupsPerDay
      },
      fullDays: try tx.fullDays(of: project.id, from: now.day - 1).map {
        FullDayFacts(day: $0, services: try tx.serviceDays($0.day, of: project.id))
      })
  }
  let lines = standingStatus(
    backlog: Backlog(
      waiting: try tx.waitingReports(), oldestWaitingAt: try tx.oldestWaitingReport(),
      failed: try tx.failedReports()), projects: facts, now: now)
  return (lines, unread)
}

/// The app's releases that a gap says run unregistered. A server's are deploys all the same, which the setup item alone
/// names.
private func unregistered(_ gaps: [Gap], of service: String, project: String)
  -> UnregisteredReleases?
{
  guard ServiceKind(named: service) == .app else { return nil }
  let owed = gaps.compactMap { gap -> (release: ReleaseName, step: String)? in
    if case .notRegistered(service, let version, let build) = gap {
      (ReleaseName(version: version, build: build), gap.step(project: project))
    } else {
      nil
    }
  }
  return owed.last.map { last in
    UnregisteredReleases(
      newest: Listed(owed.suffix(maxNewestNames).reversed().map(\.release), of: owed.count),
      step: last.step)
  }
}

/// The service's releases that hold as many debug ids as one may, nil of none.
private func fullReleases(_ releases: [ProductionRelease], of service: String)
  -> Listed<ReleaseName>?
{
  let full = releases.filter { $0.isFull && $0.service == service }.map {
    ReleaseName(version: $0.version, build: $0.build)
  }
  return full.isEmpty
    ? nil : Listed(full.suffix(maxNewestNames).reversed(), of: full.count)
}
