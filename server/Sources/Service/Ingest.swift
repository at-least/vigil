import Blobs
public import Domain
import Foundation
public import Ingest
import Keep
import Store
import Verify
import VigilWire

public enum IngestOutcome: Equatable, Sendable {
  case stored(StoredBatch)
  /// The batch was stored before: answered as stored, and nothing changes.
  case alreadyStored
}

public struct StoredBatch: Equatable, Sendable {
  /// The lines stored: a line sent as the context of a problem stored before is not.
  public var lines: Int
  public var operations: Int
  /// Problem operations from outside the sample past the keep rule: counted, and neither they nor their context stored.
  public var pastKeep: Int
  public var reports: Int
  /// Reports stored before under the same dedupe key, from another batch.
  public var duplicateReports: Int
  /// Reports of a new release past the day's `maxNewReleasesPerDay` and the lines sent as their context, left out.
  public var newReleasesLeftOut: Int
  /// The debug ids its launch named that have the form of none, or that its release has no room for.
  public var debugIDsLeftOut: Int
  public var session: Bool
  /// The deploy this batch's install made of its release.
  public var deploy: DeployID?
}

extension Service {
  /// The project the key is of, and the key's kind.
  public func project(ingestKey: String) async throws -> (Project, kind: IngestKeyKind)? {
    try await store.read { tx in try tx.project(ingestKey: ingestKey) }
  }

  /// The token a secret is, if any.
  public func token(secret: String) async throws -> APIToken? {
    let hash = tokenHash(secret)
    return try await store.read { tx in try tx.apiToken(hash: hash) }
  }

  /// Stores a batch in one write transaction, answering with its service's settings, which every answer carries. Its
  /// reports' bodies are written before it, as every other batch waits while it holds the writer; what a kill leaves
  /// before the commit is files that no row names, which go with their day. A sampled batch at a rate its service has not held in `rateHeldFor` is
  /// refused, and nothing of it stored.
  public func ingest(_ plan: IngestPlan, project: ProjectID, now: Timestamp)
    async throws(IngestFailure) -> (IngestOutcome, settings: ServiceSettings)
  {
    let bodies = plan.reports.map { report in
      (key: BlobKey.report(project: project, at: now), bytes: report.body)
    }
    let keys = bodies.map(\.key)
    do {
      try await blobs.write(unnamed: bodies, by: .app)
    } catch {
      throw .unexpected(error)
    }
    do {
      let (outcome, settings, unnamed) = try await store.write {
        tx -> (IngestOutcome, ServiceSettings, [BlobKey]) in
        let held = try tx.ensureService(project: project, name: plan.service.rawValue)
        let service = held.id
        let settings = held.settings
        guard try tx.insertBatch(project: project, service: service, batchID: plan.batchID, at: now)
        else {
          return (.alreadyStored, settings, keys)
        }
        // an install outside the sample sends no record its rate weighs, so its rate is not checked
        if plan.sampled, !settings.holds(plan.rate, at: now) {
          throw IngestRefusal.rateNotHeld(parameter: "launch.rate", value: plan.rate.rawValue)
        }
        guard let release = try tx.appRelease(plan.release, of: service, at: now) else {
          throw TooManyNewReleases()
        }
        if plan.counts, !plan.launch.appBinaries.isEmpty {
          try tx.setAppBinaries(plan.launch.appBinaries, of: release)
        }
        var stored = StoredBatch(
          lines: 0, operations: 0, pastKeep: 0, reports: 0, duplicateReports: 0,
          newReleasesLeftOut: 0,
          debugIDsLeftOut: plan.mapIDLeftOut ? 1 : 0, session: plan.startsSession,
          deploy: nil)
        // a debug build of the same version has binaries of its own no release step uploads
        if plan.counts {
          stored.debugIDsLeftOut += try tx.addDebugIDs(
            plan.debugIDs.map { NamedDebugID($0, binary: nil) }, to: release)
        }
        if plan.startsSession {
          try tx.countUnit(
            service: service, release: release, at: now, weight: Estimated(sampledAt: plan.rate))
        }
        if plan.counts {
          stored.deploy = try tx.countInstall(plan.instance, of: release, at: now)
        }
        var insertions: [ReportInsertion] = []
        if !plan.reports.isEmpty {
          let launch = try tx.insertLaunch(plan.launch, service: service, release: release, at: now)
          for (report, key) in zip(plan.reports, keys) {
            insertions.append(
              try insertReport(
                report, body: key, of: plan, launch: launch, service: service, release: release,
                now: now, tx: tx))
          }
        }
        stored.reports = insertions.count { $0.id != nil }
        stored.duplicateReports = insertions.count { $0 == .storedBefore }
        stored.newReleasesLeftOut = insertions.count { $0 == .ofANewReleasePastTheMost }
        // a report comes whatever the rate, and the lines beside it; the rest of a launch in the sample would be left out
        // with it, past the keep rule, though it is a problem
        var written = RowsWritten.none
        written.add(stored.reports, sampledAt: nil)
        let sampledAt = plan.sampled ? plan.rate : nil
        var operationIDs: [OperationID?] = []
        for operation in plan.operations {
          let budget = settings.budget(of: operation.name)
          // a debug build's names take no place of the service's
          let name =
            plan.counts
            ? try tx.operationName(operation.name, service: service) : operation.name
          let own =
            name == operation.name
            ? [] : [Attribute(key: ownNameAttribute, value: operation.name)]
          // a debug build's problems are counted nowhere, so no count could keep them by a rule
          let keeps =
            try plan.sampled || !plan.counts
            || tx.read.keepsProblem(name, service: service, release: release, at: now)
          let isStored = try !keeps && tx.read.isStored(operation.span, of: held.id)
          let problem = isProblem(operation, sampled: plan.sampled, budget: budget)
          let id =
            !keeps
            ? nil
            : try tx.insertOperation(
              StoredOperationInput(
                name: name, span: operation.span, parentSpanID: operation.parentSpanID,
                startedAt: operation.startedAt,
                durationMicroseconds: operation.durationMicroseconds, outcome: operation.outcome,
                reason: operation.reason, attributes: own + operation.attributes,
                count: operation.count,
                weight: weight(
                  of: operation, sampled: plan.sampled, rate: plan.rate,
                  budget: budget),
                sampled: plan.sampled, origin: service, isRoot: true, counts: plan.counts,
                isProblem: problem),
              service: service, release: release, instance: plan.instance, receivedAt: now)
          operationIDs.append(id)
          if id != nil {
            written.add(1, sampledAt: sampledAt)
          }
          if !keeps, !isStored {
            stored.pastKeep += 1
          }
          // one stored before was counted then
          if plan.counts, id != nil || (!keeps && !isStored) {
            try tx.countOperation(
              CountedOperation(
                name: name, durationMicroseconds: operation.durationMicroseconds,
                failed: operation.outcome == .failed, overBudget: isPastBudget(operation, budget),
                weight: plan.sampled ? Estimated(sampledAt: plan.rate) : nil, origin: service),
              service: service, release: release, at: now)
          }
        }
        stored.operations = operationIDs.count { $0 != nil }
        for planned in plan.lines {
          let context: StoredContext?
          switch planned.contextOf {
          case nil:
            context = nil
          case .report(let place):
            switch insertions[place] {
            case .stored(let id):
              context = .report(id)
            case .storedBefore:
              // it keeps the context it came with
              continue
            case .ofANewReleasePastTheMost:
              stored.newReleasesLeftOut += 1
              continue
            }
          case .operation(let place):
            // an operation stored before does too
            guard let id = operationIDs[place] else { continue }
            context = .operation(id)
          }
          try tx.insertLine(
            planned.line, weight: planned.weight, contextOf: context, service: service,
            release: release, instance: plan.instance, counts: plan.counts,
            receivedAt: now)
          stored.lines += 1
          let isOfReport = if case .report = context { true } else { false }
          written.add(1, sampledAt: isOfReport ? nil : sampledAt)
        }
        try tx.countRows(written, of: service, origin: service, at: now)
        return (
          .stored(stored), settings, zip(keys, insertions).filter { $0.1.id == nil }.map(\.0)
        )
      }
      blobs.discard(unnamed: unnamed)
      return (outcome, settings)
    } catch {
      blobs.discard(unnamed: keys)
      if error is TooManyNewReleases { throw .tooManyNewReleases }
      guard let refusal = error as? IngestRefusal else { throw .unexpected(error) }
      throw .refused(refusal)
    }
  }

  /// Records that an install runs a release, making the service and the release where they are not there and counting the
  /// install among the release's when production, and answers its settings: every install, sampled or not, names each
  /// release it runs here once, which the deploy rule reads.
  public func recordInstall(
    answeringSettingsFor plan: SettingsPlan, project: ProjectID, now: Timestamp
  )
    async throws(IngestFailure) -> (ServiceSettings, deploy: DeployID?)
  {
    do {
      return try await store.write { tx in
        let held = try tx.ensureService(project: project, name: plan.service.rawValue)
        guard let release = try tx.appRelease(plan.release, of: held.id, at: now) else {
          throw TooManyNewReleases()
        }
        let deploy = plan.counts ? try tx.countInstall(plan.instance, of: release, at: now) : nil
        return (held.settings, deploy)
      }
    } catch {
      throw error is TooManyNewReleases ? .tooManyNewReleases : .unexpected(error)
    }
  }
}

/// Why `ingest` stored nothing: the batch refused, or the store failed.
public enum IngestFailure: Error {
  case refused(IngestRefusal)
  /// The call's own release is a new one past the day's `maxNewReleasesPerDay`: to be sent again, as nothing is wrong with it.
  case tooManyNewReleases
  case unexpected(any Error)
}

/// A call's own release is new past the day's `maxNewReleasesPerDay`, which ends the call's transaction.
private struct TooManyNewReleases: Error {}

extension WriteTx {
  /// The release that an app's call or a report of it names, made where the service has none of the name and the day has room
  /// for one more, nil where it has none: one that is held, as each that was registered is, is taken whatever the day made.
  func appRelease(_ name: ReleaseName, of service: ServiceID, at now: Timestamp) throws
    -> ReleaseID?
  {
    guard
      try read.hasRelease(service: service, name)
        || read.unregisteredReleases(of: service, madeOn: now.day) < maxNewReleasesPerDay
    else { return nil }
    return try ensureRelease(service: service, version: name.version, build: name.build, at: now)
  }

  /// Counts a production install among its app's release's, and makes the release a deploy where it was the last that one
  /// lacked: answers the deploy made.
  func countInstall(_ instance: String, of release: ReleaseID, at now: Timestamp) throws
    -> DeployID?
  {
    guard try addInstall(installDigest(instance, of: release), to: release, at: now) else {
      return nil
    }
    return try deployWhereReady(release, at: now)
  }

  /// Makes an app's release a deploy where it is live and registered and none yet, whichever came last: answers the deploy
  /// made.
  func deployWhereReady(_ release: ReleaseID, at now: Timestamp) throws -> DeployID? {
    try read.isReadyToDeploy(release) ? makeDeploy(of: release, at: now) : nil
  }

  /// Makes the release a deploy, its range read off what is registered.
  func makeDeploy(of release: ReleaseID, at now: Timestamp) throws -> DeployID {
    let deploy = try insertDeploy(
      of: release, at: now, range: .unknown(reason: .notRegistered),
      verification: .made(firstLookAt: firstLook(deployedAt: now)))
    try setRange(range(try read.rangeInputs(of: deploy)), of: deploy)
    return deploy
  }
}

extension ReadTx {
  /// Whether a problem operation from outside the sample keeps its row.
  func keepsProblem(_ name: String, service: ServiceID, release: ReleaseID, at now: Timestamp)
    throws
    -> Bool
  {
    // one read counts the release's and the hour's, so it goes on to the larger of the two the rule asks about
    let kept = try keptProblems(
      service: service, name: name, release: release, at: now,
      enough: max(keepFirstPerRelease, keepPerHour))
    return keepsBody(reportsInRelease: kept.inRelease + 1, keptThisHour: kept.thisHour)
  }
}

/// What became of a report of a batch.
private enum ReportInsertion: Equatable {
  case stored(ReportID)
  /// Its dedupe key was stored before.
  case storedBefore
  /// It names a new release and the day has no room for one more (`maxNewReleasesPerDay`). The batch is stored without it, as
  /// an SDK sends an install's batches in order and each behind a refused one would wait, for a name that a stranger can
  /// keep out day after day.
  case ofANewReleasePastTheMost

  var id: ReportID? { if case .stored(let id) = self { id } else { nil } }
}

/// Stores the report whose body is under `body`.
private func insertReport(
  _ report: PlannedReport, body: BlobKey, of plan: IngestPlan, launch: BatchLaunchID,
  service: ServiceID, release: ReleaseID, now: Timestamp, tx: WriteTx
) throws -> ReportInsertion {
  guard
    let reportRelease = report.release == plan.release
      ? release : try tx.appRelease(report.release, of: service, at: now)
  else { return .ofANewReleasePastTheMost }
  let id = try tx.insertReport(
    service: service, release: reportRelease, instance: plan.instance, at: now,
    kind: report.kind, dedupeKey: report.dedupeKey, loggedAt: report.loggedAt,
    blobKey: body.rawValue, counts: plan.counts, launch: launch)
  return id.map(ReportInsertion.stored) ?? .storedBefore
}

extension BlobKey {
  /// A key of its own for a report's body.
  static func report(project: ProjectID, at now: Timestamp) -> BlobKey {
    .dated(.reports, project: project, at: now, name: UUID().uuidString.lowercased())
  }
}
