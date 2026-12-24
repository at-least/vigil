import Blobs
import Budget
public import Domain
import Foundation
import Grouping
public import Ingest
import Keep
import Store
import Symbolicate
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
  /// The lines, operations and reports that the project's day has no room for: not stored, and counted but for a line and
  /// all that a debug build sends, of which nothing is.
  public var pastDay: Int
  /// Why each report that came past the day could not be read: it is counted nowhere, and nothing of it stored.
  public var pastDayUnread: [Unresolved]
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
  /// What the project's day stores from this batch on, for each of its bounds that this batch reached.
  public var dayReached: [DayRoom]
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
  /// refused, and nothing of it stored. Of a project whose day stores counts alone no body is written, and each report is read
  /// here, before the writer is held, to be counted.
  public func ingest(_ plan: IngestPlan, project: ProjectID, now: Timestamp)
    async throws(IngestFailure) -> (IngestOutcome, settings: ServiceSettings)
  {
    var bodies: [(key: BlobKey, bytes: Data)] = []
    var counted: [ReportToCount] = []
    let roomBefore: DayRoom
    do {
      try await lookForTheDatabasesFiles()
      roomBefore = try await store.read { tx in try tx.projectDay(now.day, of: project).room }
      if roomBefore.stores(isOfAProblem: true) {
        bodies = plan.reports.map { (key: .report(project: project, at: now), bytes: $0.body) }
      } else {
        for report in plan.reports {
          counted.append(
            await ReportToCount(report, isOfADebugBuild: !plan.counts, decodingBy: payloads))
        }
      }
      try await blobs.write(unnamed: bodies, by: .app)
    } catch {
      throw .unexpected(error)
    }
    let (keys, toCount) = (bodies.map(\.key), counted)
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
        let day = try tx.read.projectDay(now.day, of: project)
        // the reports go by the day as it was before their bodies were written, and all else by the day as the writer finds it
        // too: a project's deletion may have taken the day's row since
        let room = DayRoom.stricter(roomBefore, day.room)
        var stored = StoredBatch(
          lines: 0, operations: 0, pastKeep: 0, pastDay: 0, pastDayUnread: [], reports: 0,
          duplicateReports: 0,
          newReleasesLeftOut: 0,
          debugIDsLeftOut: plan.mapIDLeftOut ? 1 : 0, session: plan.startsSession,
          deploy: nil, dayReached: [])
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
        var used = DayUse.none
        // a report comes whatever the rate, and the lines beside it; the rest of a launch in the sample would be left out
        // with it, past the keep rule, though it is a problem
        var insertions: [ReportInsertion] = []
        if !keys.isEmpty {
          let (launch, bytes) = try tx.insertLaunch(
            plan.launch, service: service, release: release, at: now)
          used.add(rows: 1, bytes: bytes, isSampled: false)
          for (report, key) in zip(plan.reports, keys) {
            let insertion = try insertReport(
              report, body: key, of: plan, launch: launch, service: service, release: release,
              now: now, tx: tx)
            if insertion.id != nil {
              used.add(rows: 1, bytes: report.body.count, isSampled: false)
            }
            insertions.append(insertion)
          }
        }
        if !toCount.isEmpty {
          let symbolless = try tx.read.symbollessBinaries(project: project).map(\.name)
          for report in toCount {
            insertions.append(
              try count(
                report, of: plan, symbolless: symbolless, service: service, release: release,
                now: now, debugIDsLeftOut: &stored.debugIDsLeftOut, tx: tx))
          }
        }
        stored.reports = insertions.count { $0.id != nil }
        stored.duplicateReports = insertions.count { $0 == .storedBefore }
        stored.newReleasesLeftOut = insertions.count { $0 == .ofANewReleasePastTheMost }
        stored.pastDay = insertions.count { $0 == .pastTheDay(nil) }
        stored.pastDayUnread = insertions.compactMap {
          if case .pastTheDay(let unread) = $0 { unread } else { nil }
        }
        // the traces of the operations stored that are problems, whose lines come with them
        // lookup: asked for by the trace of each line
        var problemTraces: Set<String> = []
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
          let problem = isProblem(operation, sampled: plan.sampled, budget: budget)
          let hasRoom = room.stores(isOfAProblem: problem)
          // a debug build's problems are counted nowhere, so no count could keep them by a rule
          let keeps =
            try hasRoom
            && (plan.sampled || !plan.counts
              || tx.read.keepsProblem(name, service: service, release: release, at: now))
          let isStored = try !keeps && tx.read.isStored(operation.span, of: held.id)
          let inserted =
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
          operationIDs.append(inserted?.id)
          if let inserted {
            used.add(rows: 1, bytes: inserted.bytes, isSampled: plan.sampled)
            if problem {
              problemTraces.insert(operation.span.traceID)
            }
          }
          if !hasRoom, !isStored {
            stored.pastDay += 1
          } else if !keeps, !isStored {
            stored.pastKeep += 1
          }
          // one stored before was counted then
          if plan.counts, inserted != nil || (!keeps && !isStored) {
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
            // a line of a launch in the sample names no problem: those in the trace of one come with it
            let isOfAProblem =
              planned.line.span.map { problemTraces.contains($0.traceID) } ?? false
            guard room.stores(isOfAProblem: isOfAProblem) else {
              stored.pastDay += 1
              continue
            }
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
            case .pastTheDay:
              stored.pastDay += 1
              continue
            }
          case .operation(let place):
            // an operation stored before does too
            guard let id = operationIDs[place] else {
              stored.pastDay += room == .countsAlone ? 1 : 0
              continue
            }
            context = .operation(id)
          }
          let bytes = try tx.insertLine(
            planned.line, weight: planned.weight, contextOf: context, service: service,
            release: release, instance: plan.instance, counts: plan.counts,
            receivedAt: now)
          stored.lines += 1
          let isOfReport = if case .report = context { true } else { false }
          used.add(rows: 1, bytes: bytes, isSampled: plan.sampled && !isOfReport)
        }
        stored.dayReached = try tx.addToDay(
          [(origin: service, use: used)], of: service, project: project, day, at: now)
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
  /// The project's day stores counts alone: it was counted, but one of a debug build and one that could not be read, for
  /// the reason given.
  case pastTheDay(Unresolved?)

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

/// An app's report that is counted and not stored, as its project's day has no room for it: with its key, and what was read of
/// it. Its group would be known once its symbol files had been read, which takes a second of one and the worker reads one report
/// at a time: until then its body would wait on the disk, and any number of bodies with it. So it is read with no symbol file.
/// One whose frames need none, as a logged error of Swift's or a build's that R8 did not process, is counted in its group, and
/// any other as an unsymbolicated error is: for its release, with the files it lacked, its session crashed. So no crash's
/// count is lost, and a deploy whose window holds one neither passes nor verifies a fix by it.
private struct ReportToCount {
  var release: ReleaseName
  var dedupeKey: String
  /// Nil of a debug build's, which is counted nowhere and so not read. The worker counts none that it could not read either.
  var read: Result<Resolved, Unresolved>?

  init(_ report: PlannedReport, isOfADebugBuild: Bool, decodingBy payloads: PayloadDecoder) async {
    release = report.release
    dedupeKey = report.dedupeKey
    guard !isOfADebugBuild else { return }
    let (kind, body) = (report.kind, report.body)
    @Sendable func reading() throws(Unresolved) -> Resolved {
      var budget = WorkBudget(decodingJSON: body.count)
      return try readWithNoSymbolFile(kind, body: body, budget: &budget)
    }
    do throws(Unresolved) {
      read = .success(
        kind == .metricKitDiagnostic ? try await payloads.alone(reading) : try reading())
    } catch {
      read = .failure(error)
    }
  }
}

/// Counts a report that is not stored, as the worker counts one that it read.
private func count(
  _ report: ReportToCount, of plan: IngestPlan, symbolless: [String], service: ServiceID,
  release: ReleaseID, now: Timestamp, debugIDsLeftOut: inout Int, tx: WriteTx
) throws -> ReportInsertion {
  guard try !tx.read.hasReport(report.dedupeKey, of: service) else { return .storedBefore }
  guard
    let reportRelease = report.release == plan.release
      ? release : try tx.appRelease(report.release, of: service, at: now)
  else { return .ofANewReleasePastTheMost }
  let read: Resolved
  switch report.read {
  case nil: return .pastTheDay(nil)
  case .failure(let unread): return .pastTheDay(unread)
  case .success(let resolved): read = resolved
  }
  var launch = plan.launch
  if reportRelease != release, let own = try tx.read.appBinaries(of: reportRelease) {
    launch.appBinaries = own
  }
  debugIDsLeftOut += try tx.addDebugIDs(
    appDebugIDs(of: read, appBinaries: AppBinaries(launch.appBinaries), symbolless: symbolless)
      .map(\.withItsNameBounded), to: reportRelease)
  _ = try tx.count(
    read,
    of: ReportSender(
      service: service, release: reportRelease, instance: plan.instance, receivedAt: now,
      launch: launch), symbolless: symbolless)
  return .pastTheDay(nil)
}

extension BlobKey {
  /// A key of its own for a report's body.
  static func report(project: ProjectID, at now: Timestamp) -> BlobKey {
    .dated(.reports, project: project, at: now, name: UUID().uuidString.lowercased())
  }
}
