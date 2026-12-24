import AgentAnswers
import Brief
public import Domain
import Findings
import Setup
import Store

extension Service {
  /// The brief of a finding (its number) or of a project's setup item (`setup-<slug>`), as Markdown.
  public func brief(_ id: String, now: Timestamp) async throws(QueryRefusal) -> String {
    if id.hasPrefix(setupPrefix) {
      let slug = String(id.dropFirst(setupPrefix.count))
      let setup = try await query { tx -> SetupBrief? in
        guard let project = try tx.project(slug: slug) else { return nil }
        let (releases, unread) = try newestReleases(
          of: project.id, services: try tx.services(project: project.id).map(\.id), tx, now: now)
        let gaps = setupGaps(of: releases)
        let kept = try tx.keptUngroupedReports(project: project.id, limit: lackingSearchLimit)
        return SetupBrief(
          project: slug, gaps: gaps, lacking: lacking(gaps.rows.prefix(maxGaps), among: kept),
          full: releases.filter(\.isFull).map {
            FullRelease(
              service: $0.service, release: ReleaseName(version: $0.version, build: $0.build))
          }, unread: unread.reduce(0) { $0 + $1.count })
      }
      guard let setup else { throw .noFinding(id) }
      return render(setup)
    }
    guard let number = Int64(id) else { throw .noFinding(id) }
    guard
      let brief = try await query({ tx in
        try finding(FindingID(rawValue: number), tx, now: now)
      })
    else { throw .noFinding(id) }
    return render(brief)
  }
}

/// A finding's brief, read on one snapshot.
private func finding(_ id: FindingID, _ tx: ReadTx, now: Timestamp) throws -> Brief? {
  guard let (finding, project) = try tx.findingOfProject(id) else { return nil }
  let log = try tx.findingLog(id, newest: maxLogEntries)
  func existing(_ deploy: DeployID) throws -> DeployFacts {
    guard let facts = try tx.briefDeploy(deploy) else {
      throw QueryRefusal.storage("finding \(id.rawValue) has no deploy \(deploy.rawValue)")
    }
    return DeployFacts(
      id: facts.id, release: ReleaseName(version: facts.version, build: facts.build),
      at: facts.at, range: facts.range)
  }
  /// The newest logged look that found the subject risen, with what it found as it counted it: the finding's own counts
  /// are of its deploy's whole window so far. A look that saw the subject again and found no rise is logged too (one event
  /// of a crash in a window that judges its fix, or in one compared with nothing), and brought no suspect.
  func newestLook(of deploy: DeployID? = nil, finding isSought: (FindingSubject) -> Bool) throws
    -> Look?
  {
    try tx.newestLook(inLogOf: id, of: deploy, finding: isSought).map {
      Look(deploy: try existing($0.deploy), evidence: $0.evidence, found: $0.found)
    }
  }
  let opening: Opening
  var seenAgain: SeenAgain?
  switch finding.evidence {
  case .regression(let stands, let deployID):
    // the look of the deploy the evidence names: the one that opened the finding, or the last that reopened it
    guard let look = try newestLook(of: deployID, finding: { $0 == stands.subject }) else {
      throw QueryRefusal.storage(
        "the log of finding \(id.rawValue) has no look of deploy \(deployID.rawValue) that found its subject"
      )
    }
    opening = .look(look)
  case .untracked(let week):
    let since = try newestLook(finding: finding.subject.isOfTheSameFault(as:))
    opening = .untracked(week, since: since)
    if since == nil, let seen = try tx.newestRecurrence(inLogOf: id) {
      seenAgain = SeenAgain(
        deploy: seen.deploy, release: try existing(seen.deploy).release, at: seen.lookedAt,
        otherDeploys: seen.otherDeploys)
    }
  }
  var group: GroupFacts?
  var ranOn: Listed<Share> = []
  var operation: OperationFacts?
  var samples: [Sample] = []
  let services = try tx.services(project: finding.projectID).map(\.id)
  guard let service = try tx.serviceName(finding.serviceID) else {
    throw QueryRefusal.storage(
      "finding \(id.rawValue) names no service \(finding.serviceID.rawValue)")
  }
  let kind = ServiceKind(named: service)
  /// The sample with its trace's operations and the lines beside it. The lines of what came `sampled` come by themselves, so
  /// a full day stored none of them; any other's come with it.
  func read(_ sample: Sample, traceID: String?, span: String?, sampled: Bool) throws -> Sample {
    var sample = sample
    if let traceID {
      let trace = try tx.trace(traceID, services: services)
      sample.trace = SampleTrace(
        id: traceID, span: span, operations: trace.operations, hasMore: trace.hasMore)
      if kind == .server {
        sample.lines = .ofItsTrace(inTimeOrder(trace.lines))
        return sample
      }
    }
    // one more than is shown says that more stand before them
    let lines = try tx.lastLines(
      project: finding.projectID, instance: sample.instance,
      from: sample.linesUntil.adding(-sampleLinesWindow), to: sample.linesUntil,
      limit: sampleLines + 1
    ).map { SampleLine(at: $0.at, severity: $0.severity.rawValue, message: $0.message) }
    let fullSince =
      try sampled
      ? tx.projectDay(sample.receivedAt.day, of: finding.projectID).problemsAloneSince : nil
    sample.lines = .ofItsInstance(
      lines, dayFullSince: fullSince.flatMap { $0 <= sample.receivedAt ? $0 : nil })
    return sample
  }
  var named: [ReleaseName] = opening.look.map { [$0.deploy.release] } ?? []
  if case .group(let groupID, _) = finding.subject, let facts = try tx.briefGroup(groupID) {
    let first = ReleaseName(version: facts.firstVersion, build: facts.firstBuild)
    named.append(first)
    ranOn = try tx.shares(of: groupID, limit: maxBriefListRows).map {
      Share(dimension: $0.dimension, value: $0.value, count: $0.count)
    }
    let reports = try tx.sampleReports(of: groupID, newest: maxSamples - 1)
    for report in reports {
      let release = ReleaseName(version: report.version, build: report.build)
      named.append(release)
      samples.append(
        try read(
          Sample(
            of: .report(
              ReadReport(
                id: report.id, loggedAt: report.loggedAt, isBodyKept: report.isBodyKept,
                appBinaries: AppBinaries(report.appBinaries), resolved: report.resolved)),
            receivedAt: report.receivedAt, release: release, instance: report.instance, trace: nil,
            lines: .ofItsInstance([], dayFullSince: nil)), traceID: report.traceID, span: nil,
          sampled: report.isSampled))
    }
    var unreadBefore: Listed<UnreadBefore> = []
    var pastTheDaysGroupsBefore: Listed<PastTheDaysGroups> = []
    // a group that a deploy's look or the daily pass met first may be made of an error that came before; the other rules' is
    // known to be older
    if case .group(_, let rule) = finding.subject, [.newError, .untracked].contains(rule) {
      let namedBy = reports.flatMap { $0.resolved.exceptions }.flatMap(\.frames).compactMap {
        frame -> DebugID? in
        // a frame read without its file in a grouped report is a declared symbol-less binary's, or past the deciding
        // five: errors that lacked that file before may be this group as well
        switch frame.naming {
        case .named(let file), .noSymbolFile(let file): file
        case .asSent, .unnamed, .unreadable: nil
        }
      }
      unreadBefore = try tx.unsymbolicatedBefore(
        facts.firstRelease, thatMayHaveHiddenAGroupNamedBy: namedBy,
        limit: maxBriefListRows
      ).map {
        UnreadBefore(
          release: ReleaseName(version: $0.version, build: $0.build), errors: $0.errors,
          lacked: $0.lacked)
      }
      pastTheDaysGroupsBefore = try tx.errorsPastTheDaysGroups(
        before: facts.firstRelease, madeAt: facts.madeAt, limit: maxBriefListRows
      ).map {
        PastTheDaysGroups(
          release: ReleaseName(version: $0.version, build: $0.build), errors: $0.errors)
      }
    }
    group = GroupFacts(
      id: groupID, title: facts.title, firstRelease: first,
      isFirstReleaseSwept: facts.isFirstReleaseSwept,
      byRelease: facts.byRelease.map {
        (ReleaseName(version: $0.version, build: $0.build), $0.events)
      },
      unreadBefore: unreadBefore, pastTheDaysGroupsBefore: pastTheDaysGroupsBefore)
  }
  if case .operation(let service, let name, let rule) = finding.subject {
    func nameOf(_ service: ServiceID) throws -> String {
      guard let name = try tx.serviceName(service) else {
        throw QueryRefusal.storage("finding \(id.rawValue) names no service \(service.rawValue)")
      }
      return name
    }
    let origins = opening.look?.found.origins ?? []
    operation = OperationFacts(
      service: try nameOf(service), name: name,
      byRelease: try tx.operationByRelease(service: service, name: name, limit: maxBriefListRows)
        .map {
          OperationFacts.OfRelease(
            release: ReleaseName(version: $0.version, build: $0.build), counts: $0.counts)
        },
      reasons: try tx.failureReasons(service: service, name: name, limit: maxBriefListRows).map {
        OperationFacts.Reason(words: $0.reason, count: $0.count)
      },
      origins: try origins.map {
        OriginFacts(
          service: try nameOf($0.after.origin), before: $0.before, after: $0.after.runs)
      })
    for run in try tx.sampleOperations(
      service: service, name: name, problemsAlone: rule.isOfProblems,
      newest: maxSamples - 1)
    {
      let release = ReleaseName(version: run.version, build: run.build)
      named.append(release)
      samples.append(
        try read(
          Sample(
            of: .operation(
              OperationRun(
                id: run.id, startedAt: run.startedAt,
                durationMicroseconds: run.durationMicroseconds, outcome: run.outcome,
                reason: run.reason, attributes: run.attributes, isProblem: run.isProblem)),
            receivedAt: run.receivedAt, release: release, instance: run.instance, trace: nil,
            lines: .ofItsInstance([], dayFullSince: nil)), traceID: run.traceID, span: run.spanID,
          sampled: run.isSampled))
    }
  }
  var crashesByGroup: Listed<GroupLine> = []
  if case .crashRate = finding.subject, let deploy = opening.look?.deploy {
    crashesByGroup = try tx.crashGroups(ofReleaseOf: deploy.id, limit: maxBriefListRows).map {
      GroupLine(id: $0.id, title: $0.title, events: $0.events)
    }
  }
  let earlier = try tx.earlierFindings(
    project: finding.projectID, subject: finding.subject, before: id, limit: maxBriefListRows
  ).map {
    EarlierFinding(
      id: $0.id, subject: $0.subject, state: $0.state,
      release: try $0.state.verifiedBy.map { try existing($0).release })
  }
  let gaps = setupGaps(
    of: try productionReleases(
      .named(named), of: finding.serviceID, project: finding.projectID, tx, now: now))
  let rule = fixRule(of: finding.evidence, outcome: finding.groupOutcome)
  var unsettled: [UnsettledFix] = []
  if case .fixed(let commit, let declaredAt, _) = finding.state {
    unsettled = unsettledFix(
      try tx.deploys(holding: commit, service: finding.serviceID),
      rule: rule, declaredAt: declaredAt)
  }
  return Brief(
    id: id, project: project, service: service, kind: kind, readAt: now,
    subject: finding.subject, state: finding.state, openedAt: finding.openedAt, opening: opening,
    seenAgain: seenAgain, group: group, operation: operation, earlier: earlier,
    crashesByGroup: crashesByGroup,
    ranOn: ranOn, samples: samples,
    unsampled: try unsampledDay(of: finding, tx, now: now),
    gaps: gaps,
    log: try log.map { line in
      LoggedEntry(
        at: line.at, author: line.author, entry: line.entry,
        release: try deployNamed(by: line.entry).map { try existing($0).release })
    },
    fixTerms: terms(of: rule), unsettledFix: unsettled,
    unsettledReleases: try deploysNamed(unsettled, naming: maxBriefListRows).map {
      DeployRelease(deploy: $0, release: try existing($0).release)
    })
}

/// The newest kept day that brought more of the subject than it stored, and where there is none, of a group, the newest that
/// brought errors in no group, which may be of it. A crash rate's brief has no sample.
private func unsampledDay(
  of finding: StoredFinding, _ tx: ReadTx, now: Timestamp
) throws -> UnsampledDay? {
  var ofErrorsInNoGroup: UnsampledDay?
  for day in try tx.fullDays(of: finding.projectID, from: now.day - Int64(keptDays)) {
    func minutes(since: Timestamp?) -> ClosedRange<Int64>? {
      let last = (day.day + 1) * 1_440 - 1
      return since.flatMap { $0.minute < last ? $0.minute + 1...last : nil }
    }
    switch finding.subject {
    case .crashRate: return nil
    case .group(let group, _):
      guard let since = day.countsAloneSince, let minutes = minutes(since: since) else { continue }
      let found = UnsampledDay(
        since: since, count: try tx.events(of: group, minutes: minutes),
        unsymbolicated: try tx.errorsLackingAFile(of: finding.serviceID, minutes: minutes))
      if found.count > 0 { return found }
      if ofErrorsInNoGroup == nil, found.unsymbolicated > 0 { ofErrorsInNoGroup = found }
    case .operation(let service, let name, let rule):
      let since = rule.isOfProblems ? day.countsAloneSince : day.problemsAloneSince
      guard let since, let minutes = minutes(since: since) else { continue }
      let count = try tx.runs(
        service: service, name: name, areProblems: rule.isOfProblems, minutes: minutes)
      if count > 0 { return UnsampledDay(since: since, count: count, unsymbolicated: 0) }
    }
  }
  return ofErrorsInNoGroup
}

private func deployNamed(by entry: FindingLogEntry) -> DeployID? {
  switch entry {
  case .opened(_, _, let deploy), .recurred(_, _, let deploy): deploy
  case .moved(let state): state.verifiedBy
  case .openedUntracked, .note: nil
  }
}

/// The newest kept unsymbolicated reports a setup brief searches for those that lacked each missing file: at
/// `maxReadReportBytes` each 100 MiB of a service's, and as much again of each other service of the project.
let lackingSearchLimit = 200

/// For each missing symbol file of `gaps`, the newest `maxLackingReports` of `kept` (newest first) one of whose
/// frames lacked it.
func lacking(
  _ gaps: some Sequence<Gap>, among kept: [(id: ReportID, symbolication: Symbolication)]
) -> [Lacking] {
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
