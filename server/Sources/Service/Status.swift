public import AgentAnswers
public import Domain
import Store

extension Service {
  /// What the status tool answers of every project, or of the one `slug` names: the status lines that stand now, and
  /// each service with its newest release.
  public func status(slug: String?, now: Timestamp) async throws(QueryRefusal) -> ServerStatus {
    try await query { tx in
      let projects = try tx.projects().filter { slug == nil || $0.slug == slug }
      if let slug, projects.isEmpty {
        throw QueryRefusal.noProject(slug: slug)
      }
      var lines = try backlogLines(tx, now: now)
      var answered: [ProjectStatus] = []
      for project in projects {
        let services = try tx.services(project: project.id)
        lines += try standingLines(of: project, services: services, tx, now: now)
        answered.append(
          ProjectStatus(
            slug: project.slug,
            services: try services.map {
              ServiceStatus(
                name: $0.name, newestRelease: try tx.newestRelease(of: $0.id),
                lastBatchAt: $0.lastBatchAt)
            }))
      }
      return ServerStatus(lines: lines, projects: answered)
    }
  }
}

/// The lines of the reports that the worker has not read.
private func backlogLines(_ tx: ReadTx, now: Timestamp) throws -> [StatusLine] {
  var lines: [StatusLine] = []
  if let oldest = try tx.oldestWaitingReport(), now >= oldest.adding(backlogStaleAfter) {
    lines.append(.reportsWaiting(try tx.waitingReports(), oldestAt: oldest))
  }
  let failed = try tx.failedReports()
  if failed > 0 { lines.append(.reportsFailed(failed)) }
  return lines
}

/// The lines that stand now of the project, and then of its services, by name.
private func standingLines(
  of project: Project, services: [StoredService], _ tx: ReadTx, now: Timestamp
) throws -> [StatusLine] {
  let whole = StatusPlace(project: project.slug, service: nil)
  var lines: [StatusLine] = services.isEmpty ? [.noSignal(whole)] : []
  // of today or else of yesterday, as a day that is over tells what it left out until the next is
  let days = (now.day - 1)...now.day
  for sender in IngestKeyKind.allCases {
    for day in days.reversed() {
      let stored = try tx.senderDay(day, of: project.id, sender: sender)
      guard let since = stored.problemsAloneSince else { continue }
      lines.append(.dayFull(whole, of: sender, stored, problemsAloneSince: since))
      break
    }
    if let day = try tx.dayFullOfNewGroups(of: project.id, sender: sender, among: days) {
      lines.append(.tooManyNewGroups(whole, of: sender, day: day))
    }
  }
  for service in services {
    lines += try standingLines(
      of: service, at: StatusPlace(project: project.slug, service: service.name), tx, now: now)
  }
  return lines
}

private func standingLines(
  of service: StoredService, at place: StatusPlace, _ tx: ReadTx, now: Timestamp
) throws -> [StatusLine] {
  let dayFullOfReleases = try [now.day, now.day - 1].first {
    try tx.unregisteredReleases(of: service.id, madeOn: $0) >= maxNewReleasesPerDay
  }.map { StatusLine.tooManyNewReleases(place, day: $0) }
  // one that never sent has nothing else to say but why it may be: a day full of new releases refuses its first batch
  guard let last = service.lastBatchAt else {
    return [.noSignal(place)] + (dayFullOfReleases.map { [$0] } ?? [])
  }
  var lines: [StatusLine] = []
  if now >= last.adding(signalStaleAfter) {
    lines.append(.staleSignal(place, lastAt: last))
  }
  if let errors = try tx.errorsLackingAFile(of: service.id, since: now.adding(-lackingAFileFor)) {
    lines.append(.unsymbolicated(place, errors: errors.count, newest: errors.newest))
  }
  let releases = try tx.readReleases(
    of: service.id, project: service.project, keptFrom: now.day - Int64(keptDays),
    limit: maxMissingCounted)
  if !releases.missing.isEmpty { lines.append(.noSymbolFile(place, missing: releases.missing)) }
  if let dayFullOfReleases { lines.append(dayFullOfReleases) }
  if !releases.full.isEmpty { lines.append(.tooManyDebugIDs(place, releases.full)) }
  return lines
}
