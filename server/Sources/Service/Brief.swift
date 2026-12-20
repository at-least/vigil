import Brief
import Domain
import Findings
import Setup
import Store

/// A list is read one row past what the brief shows, so it can say it was cut.
let briefListLimit = maxBriefListRows + 1

extension Service {
  /// The brief of a finding (its number) or of a project's setup item (`setup-<slug>`), as Markdown.
  public func brief(_ id: String) async throws(QueryRefusal) -> String {
    if id.hasPrefix(setupPrefix) {
      let slug = String(id.dropFirst(setupPrefix.count))
      let setup = try await query { tx -> SetupBrief? in
        guard let project = try tx.project(slug: slug) else { return nil }
        let gaps = try setupGaps(of: project.id, tx)
        let kept = try tx.keptUngroupedReports(project: project.id, limit: lackingSearchLimit)
        return SetupBrief(project: slug, gaps: gaps, lacking: lacking(gaps, among: kept))
      }
      guard let setup else { throw .noFinding(id) }
      return render(setup)
    }
    guard let number = Int64(id) else { throw .noFinding(id) }
    guard let facts = try await query({ tx in try briefFacts(FindingID(rawValue: number), tx) })
    else { throw .noFinding(id) }
    var brief = facts.brief
    for (sample, lines) in facts.samples {
      var sample = sample
      sample.lines = lines.map {
        SampleLine(
          atMilliseconds: $0.at.milliseconds, severity: $0.severity.rawValue, message: $0.message)
      }
      brief.samples.append(sample)
    }
    return render(brief)
  }
}

/// A brief's facts read on one snapshot, each sample with its instance's last lines before it.
struct BriefFacts: Sendable {
  var brief: Brief
  var samples: [(Sample, [StoredLine])]
}

private func briefFacts(_ id: FindingID, _ tx: ReadTx) throws -> BriefFacts? {
  guard let (finding, project) = try tx.findingOfProject(id) else { return nil }
  let log = try tx.findingLog(id)
  var opening: Opening
  var deploy: BriefDeploy?
  switch finding.evidence {
  case .regression(let stands, let deployID):
    // the look of the deploy the evidence names: the one that opened the finding, or the last that reopened it
    guard let found = try tx.briefDeploy(deployID),
      let look = log.reversed().lazy.compactMap({ entry -> Evidence? in
        switch entry.entry {
        case .opened(let evidence, let deploy) where deploy == deployID: evidence
        case .recurred(let evidence, let deploy) where deploy == deployID: evidence
        default: nil
        }
      }).first
    else {
      throw QueryRefusal.storage(
        "finding \(id.rawValue) has no deploy \(deployID.rawValue) or no look of it in its log")
    }
    deploy = found
    // as that look counted it: the finding's own counts are of its deploy's whole window so far
    guard let seen = look.regressions.first(where: { $0.subject == stands.subject }) else {
      throw QueryRefusal.storage(
        "finding \(id.rawValue) stands for a regression deploy \(deployID.rawValue)'s logged look has not"
      )
    }
    opening = .look(
      DeployFacts(
        id: found.id, release: ReleaseName(version: found.version, build: found.build),
        at: found.at,
        range: found.range), look, seen)
  case .untracked(let week):
    opening = .untracked(week)
  }
  var group: GroupFacts?
  var related: [GroupLine] = []
  var ranOn: [Share] = []
  var operation: OperationFacts?
  var samples: [(Sample, [StoredLine])] = []
  func lastLines(of instance: String, until end: Timestamp) throws -> [StoredLine] {
    try tx.lastLines(
      project: finding.projectID, instance: instance, from: end.adding(-sampleLinesWindow), to: end,
      limit: sampleLines)
  }
  var named: [ReleaseName] =
    deploy.map { [ReleaseName(version: $0.version, build: $0.build)] } ?? []
  if case .group(let groupID, _) = finding.subject, let facts = try tx.briefGroup(groupID) {
    let first = ReleaseName(version: facts.firstVersion, build: facts.firstBuild)
    named.append(first)
    related = try tx.groupsFirstSeen(
      in: facts.firstRelease, besides: groupID, limit: briefListLimit
    )
    .map { GroupLine(id: $0.id, title: $0.title, events: $0.events) }
    ranOn = try tx.shares(of: groupID, limit: briefListLimit).map {
      Share(dimension: $0.dimension, value: $0.value, count: $0.count)
    }
    let reports = try tx.sampleReports(of: groupID, newest: maxSamples - 1)
    for report in reports {
      let release = ReleaseName(version: report.version, build: report.build)
      named.append(release)
      samples.append(
        (
          Sample(
            of: .report(report.id, loggedAt: report.loggedAt, report.resolved),
            receivedAt: report.receivedAt, release: release, instance: report.instance, lines: []),
          try lastLines(of: report.instance, until: report.linesUntil)
        ))
    }
    let namedBy = reports.flatMap { $0.resolved.exceptions }.flatMap(\.frames).compactMap {
      frame -> DebugID? in
      // a frame read without its file in a grouped report is a declared symbol-less binary's, or past the deciding
      // five: errors that lacked that file before may be this group as well
      switch frame.naming {
      case .named(let file), .noSymbolFile(let file): file
      case .asSent, .unnamed, .unreadable: nil
      }
    }
    group = GroupFacts(
      id: groupID, title: facts.title, firstRelease: first,
      byRelease: facts.byRelease.map {
        (ReleaseName(version: $0.version, build: $0.build), $0.events)
      },
      unreadBefore: try tx.unsymbolicatedBefore(facts.firstRelease)
        .compactMap { unread in
          let hid = mayHaveHidden(groupNamedBy: namedBy, lacked: unread.lacked)
          return hid.isEmpty
            ? nil
            : UnreadBefore(
              release: ReleaseName(version: unread.version, build: unread.build),
              errors: unread.errors, lacked: hid)
        })
  }
  if case .operation(let service, let name, let rule) = finding.subject {
    func nameOf(_ service: ServiceID) throws -> String {
      guard let name = try tx.serviceName(service) else {
        throw QueryRefusal.storage("finding \(id.rawValue) names no service \(service.rawValue)")
      }
      return name
    }
    let origins: [OriginWindow] =
      if case .look(_, _, let seen) = opening { seen.basis.origins } else { [] }
    operation = OperationFacts(
      service: try nameOf(service), name: name,
      byRelease: try tx.operationByRelease(service: service, name: name, limit: briefListLimit)
        .map {
          OperationFacts.OfRelease(
            release: ReleaseName(version: $0.version, build: $0.build), counts: $0.counts)
        },
      reasons: try tx.failureReasons(service: service, name: name, limit: briefListLimit).map {
        OperationFacts.Reason(words: $0.reason, count: $0.count)
      },
      origins: try origins.map {
        OriginFacts(
          service: try nameOf($0.after.origin), before: $0.before, after: $0.after.runs)
      })
    for run in try tx.sampleOperations(
      service: service, name: name, problemsAlone: rule == .failureRate || rule == .untracked,
      newest: maxSamples - 1)
    {
      let release = ReleaseName(version: run.version, build: run.build)
      named.append(release)
      samples.append(
        (
          Sample(
            of: .operation(
              OperationRun(
                id: run.id, traceID: run.traceID, startedAt: run.startedAt,
                durationMicroseconds: run.durationMicroseconds, outcome: run.outcome,
                reason: run.reason, attributes: run.attributes)),
            receivedAt: run.receivedAt, release: release, instance: run.instance, lines: []),
          try lastLines(
            of: run.instance, until: run.startedAt.adding(run.durationMicroseconds))
        ))
    }
  }
  let crashesByGroup =
    try deploy.map {
      try tx.crashGroupsOfRelease($0.release, limit: briefListLimit).map {
        GroupLine(id: $0.id, title: $0.title, events: $0.events)
      }
    } ?? []
  let earlier = try tx.earlierFindings(
    project: finding.projectID, subject: finding.subject, before: id, limit: briefListLimit
  ).map { EarlierFinding(id: $0.id, subject: $0.subject, state: $0.state) }
  guard let service = try tx.serviceName(finding.serviceID) else {
    throw QueryRefusal.storage(
      "finding \(id.rawValue) names no service \(finding.serviceID.rawValue)")
  }
  let gaps = try setupGaps(of: finding.projectID, tx).filter { gap in
    switch gap {
    case .notRegistered(let gapService, let version, let build),
      .noSymbolFile(let gapService, let version, let build, _, _):
      gapService == service && named.contains(ReleaseName(version: version, build: build))
    }
  }
  let rule = fixRule(of: finding.evidence, outcome: finding.groupOutcome)
  var unsettled: [UnsettledFix] = []
  if case .fixed(let commit, let declaredAt, _) = finding.state {
    unsettled = unsettledFix(
      try tx.deploys(holding: commit, service: finding.serviceID),
      rule: rule, declaredAt: declaredAt)
  }
  return BriefFacts(
    brief: Brief(
      id: id, project: project, kind: ServiceKind(named: service), subject: finding.subject,
      state: finding.state,
      openedAt: finding.openedAt, opening: opening, group: group,
      operation: operation,
      related: related, earlier: earlier, crashesByGroup: crashesByGroup, ranOn: ranOn,
      samples: [], gaps: gaps,
      log: log.map { LoggedEntry(at: $0.at, author: $0.author, entry: $0.entry) },
      fixTerms: terms(of: rule), unsettledFix: unsettled),
    samples: samples)
}

/// The newest kept unsymbolicated reports a setup brief searches for those that lacked each missing file.
let lackingSearchLimit = 200

/// For each missing symbol file of `gaps`, the newest `maxLackingReports` of `kept` (newest first) one of whose
/// frames lacked it.
func lacking(_ gaps: [Gap], among kept: [(id: ReportID, symbolication: Symbolication)]) -> [Lacking]
{
  var files: [DebugID] = []
  for gap in gaps {
    if case .noSymbolFile(_, _, _, let file, _) = gap, !files.contains(file) {
      files.append(file)
    }
  }
  return files.map { file in
    let reports = kept.filter { report in
      guard case .done(let resolved) = report.symbolication else { return false }
      return resolved.exceptions.contains { thrown in
        thrown.frames.contains { $0.naming == .noSymbolFile(file) }
      }
    }
    return Lacking(file: file, reports: reports.prefix(maxLackingReports).map(\.id))
  }
}

extension BriefReport {
  /// Where a sample's lines end: a logged error's own time, on the clock its install's lines were written by, as it may
  /// arrive long after (sent from offline, or from a clock ahead of the server's); a platform's report's arrival, as a
  /// later launch sends it.
  var linesUntil: Timestamp { loggedAt ?? receivedAt }
}
