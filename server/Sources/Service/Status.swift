public import AgentAnswers
public import Domain
import Findings
import Foundation
import Store
import Verify

extension Service {
  /// What the status tool answers of every project, or of the one `slug` names: the status lines that stand now, and
  /// each service's newest deploy beside the time before it.
  public func status(slug: String?, now: Timestamp) async throws(QueryRefusal) -> ServerStatus {
    try await query { tx in
      let projects = try tx.projects().filter { slug == nil || $0.slug == slug }
      if let slug, projects.isEmpty {
        throw QueryRefusal.noProject(slug: slug)
      }
      var namesLeft = maxComparedNames
      return ServerStatus(
        lines: try standingLines(tx, of: projects, now: now),
        projects: try projects.map { project in
          let open = try tx.openFindings(project: project.id)
          return ProjectStatus(
            slug: project.slug,
            services: try tx.services(project: project.id).map { service in
              ServiceStatus(
                name: service.name, kind: service.kind,
                newest: try tx.newestDeploy(of: service.id).map {
                  try compared($0, of: service.id, namesLeft: &namesLeft, tx, now: now)
                },
                open: open.filter { $0.service == service.id }.map { ($0.rule, $0.count) })
            })
        })
    }
  }
}

/// The operation names one status reads the windows of: past them a service's operations are not compared, and the
/// answer says so, where one of many services would else run past `queryTimeLimit` and answer nothing. A guess: a name
/// with a run each minute of both days takes some milliseconds.
let maxComparedNames = 4 * maxOperationNames

/// The deploy beside the time before it, its operations read only while their names are within `namesLeft`, which they
/// are taken from.
private func compared(
  _ deploy: NewestDeploy, of service: ServiceID, namesLeft: inout Int, _ tx: ReadTx, now: Timestamp
) throws -> ComparedDeploy {
  let names = try tx.operationNameCount(of: service)
  let areOperationsRead = names <= namesLeft
  if areOperationsRead {
    namesLeft -= names
  }
  let minutes = deploy.watched.comparedMinutes(at: now)
  let exposures = try tx.exposures(
    service: service, release: deploy.release, before: minutes.before, after: minutes.after)
  let errors = try tx.errorEvents(
    service: service, release: deploy.release, before: minutes.before, after: minutes.after)
  let operations =
    areOperationsRead
    ? try tx.operationWindows(
      service: service, release: deploy.release, before: minutes.before, after: minutes.after) : []
  return ComparedDeploy(
    id: deploy.id, version: deploy.version, build: deploy.build, at: deploy.watched.at,
    verification: deploy.verification,
    before: .init(
      exposure: exposures.before, errors: errors.before,
      failed: failureShare(of: operations.flatMap { $0.origins.map(\.before) })),
    after: .init(
      exposure: exposures.after, errors: errors.after,
      failed: failureShare(of: operations.flatMap { $0.origins.map(\.after.runs) })),
    moved: movedMost(operations, limit: maxMovedOperations), areOperationsRead: areOperationsRead)
}

/// The status lines of the server and of `projects` that stand now, read in `tx`.
func standingLines(_ tx: ReadTx, of projects: [Project], now: Timestamp) throws -> [StatusLine] {
  let fixed = try tx.fixedFindings()
  let week = now.adding(-untrackedWeek).minute...now.minute
  let facts = try projects.map { project in
    ProjectFacts(
      slug: project.slug,
      services: try tx.services(project: project.id).map { service in
        ServiceFacts(
          name: service.name, lastBatchAt: service.lastBatchAt,
          hasDeploy: try tx.newestDeploy(of: service.id) != nil,
          unsymbolicatedWeek: try tx.unsymbolicated(service: service.id, minutes: week),
          newestPastTheNames: try tx.newestPastTheOperationNames(
            of: service.id, minutes: week, limit: maxNewestNames),
          rowsByDay: try tx.rowsByDay(of: service.id, from: now.day - 1))
      },
      fixes: fixed.filter { $0.projectID == project.id }.map {
        FixFacts(
          finding: $0.id, rule: fixRule(of: $0.evidence, outcome: $0.groupOutcome),
          commit: $0.commit, declaredAt: $0.declaredAt, deploys: $0.deploys)
      },
      setupGaps: try setupGaps(of: project.id, tx).count)
  }
  return standingStatus(
    backlog: Backlog(
      waiting: try tx.waitingReports(), oldestWaitingAt: try tx.oldestWaitingReport(),
      failed: try tx.failedReports()), projects: facts, now: now)
}
