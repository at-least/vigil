public import Domain
public import Ingest
import Store

public enum ServerIngestOutcome: Equatable, Sendable {
  case stored(StoredServerBatch)
  /// The batch was stored before: answered as stored, and nothing changes.
  case alreadyStored
}

public struct StoredServerBatch: Equatable, Sendable {
  public var lines: Int
  public var operations: Int
  /// The root operations sampled: its exposure.
  public var roots: Int
  /// The trace parts and lines sampled by a rate or an origin vigil does not hold, taken as outside the sample.
  public var notHeld: Int
  /// The trace parts and lines outside the sample with no problem, which are not stored.
  public var leftOut: Int
  /// The deploy this batch made of its release.
  public var deploy: DeployID?
}

/// What a server's process is answered with: its service's settings, and the rates vigil takes of every service of the
/// project, by which it follows a carried rate.
public struct ServerSettingsAnswer: Equatable, Sendable {
  public var settings: ServiceSettings
  public var origins: [OriginRates]
}

public struct OriginRates: Equatable, Sendable {
  public var service: String
  /// The current one first.
  public var rates: [SamplingRate]
}

extension Service {
  /// Stores a server's batch in one write transaction. A part sampled by a rate its origin does not hold, or by an
  /// origin the project does not have, is taken as outside the sample: its process may have been cut off from vigil
  /// while the rate changed, and a 400 would drop the batch's other requests with it.
  public func ingest(_ plan: ServerPlan, project: ProjectID, now: Timestamp) async throws
    -> (ServerIngestOutcome, ServerSettingsAnswer)
  {
    try await store.write { tx in
      let held = try tx.ensureService(project: project, name: plan.process.service)
      let services = try tx.read.services(project: project)
      let answer = settingsAnswer(held.settings, services: services, now: now)
      guard try tx.insertBatch(project: project, batchID: plan.batchID, at: now) else {
        return (.alreadyStored, answer)
      }
      let (release, deploy) = try tx.recordProcess(plan.process, of: held.id, at: now)
      var stored = StoredServerBatch(
        lines: 0, operations: 0, roots: 0, notHeld: 0, leftOut: 0, deploy: deploy)
      func insert(_ line: Line, weight: Estimated) throws {
        try tx.insertLine(
          line, weight: weight, contextOf: nil, service: held.id, release: release,
          instance: plan.process.instance, receivedAt: now)
        stored.lines += 1
      }
      /// Nil for what is not stored.
      func take(_ sent: SamplingRate?, by origin: ServiceSettings?, holdsAProblem: Bool) -> Taken? {
        let taken = taken(sampledAt: sent, by: origin, holdsAProblem: holdsAProblem, at: now)
        if sent != nil, taken.sampledAt == nil {
          stored.notHeld += 1
        }
        guard taken != .leftOut else {
          stored.leftOut += 1
          return nil
        }
        return taken
      }
      for part in plan.parts {
        // looked up and never made: a server's batch would else make an app's service
        let origin = services.first { $0.name == part.origin }
        guard
          let taken = take(
            part.sampledAt, by: origin?.settings, holdsAProblem: part.holdsAProblem)
        else { continue }
        for span in part.spans {
          let isNew = try insertSpan(
            span, sampledAt: taken.sampledAt, origin: origin?.id ?? held.id,
            process: plan.process, service: held.id, release: release, now: now, tx: tx)
          guard isNew else { continue }
          stored.operations += 1
          if plan.process.counts, span.isRoot, let rate = taken.sampledAt {
            try tx.countUnit(
              service: held.id, release: release, at: now, weight: Estimated(sampledAt: rate))
            stored.roots += 1
          }
        }
        for line in part.lines {
          try insert(
            line.line,
            weight: serverWeight(isProblem: line.error != nil, sampledAt: taken.sampledAt))
        }
      }
      for loose in plan.looseLines {
        guard
          let taken = take(
            loose.sampledAt, by: held.settings, holdsAProblem: loose.line.error != nil)
        else { continue }
        for line in loose.before {
          try insert(line, weight: Estimated(weight: 0))
        }
        try insert(
          loose.line.line,
          weight: serverWeight(isProblem: loose.line.error != nil, sampledAt: taken.sampledAt)
        )
      }
      for line in plan.ownLines {
        try insert(line, weight: Estimated(weight: 1))
      }
      return (.stored(stored), answer)
    }
  }

  /// Answers a server's process its settings, its production release a deploy when no record of it came first.
  public func settings(for process: PlannedProcess, project: ProjectID, now: Timestamp)
    async throws -> (ServerSettingsAnswer, deploy: DeployID?)
  {
    try await store.write { tx in
      let held = try tx.ensureService(project: project, name: process.service)
      let (_, deploy) = try tx.recordProcess(process, of: held.id, at: now)
      let services = try tx.read.services(project: project)
      return (settingsAnswer(held.settings, services: services, now: now), deploy)
    }
  }
}

private func settingsAnswer(
  _ settings: ServiceSettings, services: [StoredService], now: Timestamp
) -> ServerSettingsAnswer {
  ServerSettingsAnswer(
    settings: settings,
    origins: services.map {
      OriginRates(service: $0.name, rates: $0.settings.heldRates(at: now))
    })
}

extension WriteTx {
  /// Keeps the process's host and its release, and makes its production release a deploy the first time it is seen: a deploy step
  /// replaces the release on every instance within minutes, and no tester runs it first.
  func recordProcess(_ process: PlannedProcess, of service: ServiceID, at now: Timestamp) throws
    -> (ReleaseID, deploy: DeployID?)
  {
    try addInstance(process.instance, host: process.host, of: service, at: now)
    let release = try release(
      service: service, version: process.release.version, build: process.release.build,
      debugIDs: [])
    guard process.counts, try !read.isDeployed(release) else { return (release, nil) }
    return (release, try makeDeploy(of: release, at: now))
  }
}

/// Stores a span and counts it, answering whether it was new. One that is a problem's context counts nothing, and its
/// name takes no place of the service's.
private func insertSpan(
  _ span: PlannedSpan, sampledAt rate: SamplingRate?, origin: ServiceID, process: PlannedProcess,
  service: ServiceID, release: ReleaseID, now: Timestamp, tx: WriteTx
) throws -> Bool {
  let operation = span.operation
  let isCounted = process.counts && (rate != nil || span.isProblem)
  let name =
    isCounted ? try tx.operationName(operation.name, service: service) : operation.name
  let own =
    name == operation.name ? [] : [Attribute(key: ownNameAttribute, value: operation.name)]
  let id = try tx.insertOperation(
    StoredOperationInput(
      name: name, span: operation.span, parentSpanID: operation.parentSpanID,
      startedAt: operation.startedAt, durationMicroseconds: operation.durationMicroseconds,
      outcome: operation.outcome, reason: operation.reason,
      attributes: own + operation.attributes, count: operation.count,
      weight: serverWeight(isProblem: span.isProblem, sampledAt: rate), sampled: rate != nil,
      origin: origin, isRoot: span.isRoot, counts: process.counts, isProblem: span.isProblem),
    service: service, release: release, instance: process.instance, receivedAt: now)
  guard id != nil else { return false }
  if isCounted {
    try tx.countOperation(
      CountedOperation(
        name: name, durationMicroseconds: operation.durationMicroseconds,
        failed: operation.outcome == .failed, overBudget: span.isPastBudget,
        weight: rate.map(Estimated.init(sampledAt:)), origin: origin),
      service: service, release: release, at: now)
  }
  return true
}
