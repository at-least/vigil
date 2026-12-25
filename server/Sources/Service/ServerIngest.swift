import Blobs
import Budget
public import Domain
import Foundation
import Grouping
public import Ingest
import Keep
import Reports
import Store

public enum ServerIngestOutcome: Equatable, Sendable {
  case stored(StoredServerBatch)
  /// The batch was stored before: answered as stored, and nothing changes.
  case alreadyStored
}

public struct StoredServerBatch: Equatable, Sendable {
  public var lines: Int
  public var operations: Int
  /// Its logged errors, each a row whether its body is kept or not.
  public var reports: Int
  /// The problems its count records said: counted, with no row.
  public var counted: Int
  /// The trace parts and lines from outside the sample whose every problem is past the keep rule: of each its problems
  /// are counted, and its logged errors' rows alone stored. A part sent again is none of them where each of its problems
  /// was stored before, as nothing of it is counted now.
  public var pastKeep: Int
  /// The trace parts and lines that the project's day has no room for: counted and not stored, but for a part sent again
  /// of which all was stored before.
  public var pastDay: Int
  /// The root operations sampled: its exposure.
  public var roots: Int
  /// The trace parts and lines sampled by a rate or an origin vigil does not hold, taken as outside the sample.
  public var notHeld: Int
  /// The trace parts and lines outside the sample with no problem, which are not stored.
  public var leftOut: Int
  /// The deploy this batch made of its release.
  public var deploy: DeployID?
  /// What the project's day stores from this batch on, for each of its bounds that this batch reached.
  public var dayReached: [DayRoom]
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
  /// while the rate changed, and a 400 would drop the batch's other requests with it. Its errors are read, and the bodies
  /// that the keep rule may keep written, before the writer is held; none of a project whose day stores counts alone.
  public func ingest(_ plan: ServerPlan, project: ProjectID, now: Timestamp) async throws
    -> (ServerIngestOutcome, ServerSettingsAnswer)
  {
    try await lookForTheDatabasesFiles()
    let roomBefore = try await store.read { tx in try tx.projectDay(now.day, of: project).room }
    let errors = try ReadErrors(
      plan, project: project, storesBodies: roomBefore.stores(isOfAProblem: true), now: now)
    try await blobs.write(unnamed: errors.bodies, by: .server)
    let keys = errors.bodies.map(\.key)
    do {
      let (outcome, answer, bodies) = try await write(
        plan, errors: errors, roomBefore: roomBefore, project: project, now: now)
      // lookup: asked of each body that was written
      let named = Set(bodies)
      blobs.discard(unnamed: keys.filter { !named.contains($0) })
      return (outcome, answer)
    } catch {
      blobs.discard(unnamed: keys)
      throw error
    }
  }

  /// `ingest`'s transaction, for which the project's day had `roomBefore` when its errors were read; answers the bodies that a
  /// row names too.
  private func write(
    _ plan: ServerPlan, errors: ReadErrors, roomBefore: DayRoom, project: ProjectID, now: Timestamp
  ) async throws -> (ServerIngestOutcome, ServerSettingsAnswer, named: [BlobKey]) {
    try await store.write { tx in
      let held = try tx.ensureService(project: project, name: plan.process.service)
      let services = try tx.read.services(project: project)
      let answer = settingsAnswer(held.settings, services: services, now: now)
      guard try tx.insertBatch(project: project, service: held.id, batchID: plan.batchID, at: now)
      else {
        return (.alreadyStored, answer, [])
      }
      let (release, deploy) = try tx.recordProcess(plan.process, of: held.id, at: now)
      let day = try tx.read.projectDay(now.day, of: project)
      // lookup: asked for by the name of a part's origin
      let byName = Dictionary(uniqueKeysWithValues: services.map { ($0.name, $0) })
      var write = ServerBatchWrite(
        tx: tx, errors: errors, service: held,
        services: byName,
        release: release,
        process: plan.process,
        // no body was written where there was no room for one: a project's deletion may have taken the day's row since
        room: .stricter(roomBefore, day.room), now: now,
        stored: StoredServerBatch(
          lines: 0, operations: 0, reports: 0, counted: 0, pastKeep: 0, pastDay: 0, roots: 0,
          notHeld: 0, leftOut: 0, deploy: deploy, dayReached: []))
      for part in plan.parts {
        try write.store(part)
      }
      for loose in plan.looseLines {
        try write.store(loose)
      }
      for problems in plan.counted {
        try write.count(problems)
      }
      for line in plan.ownLines {
        try write.store(line)
      }
      write.stored.dayReached = try tx.addToDay(
        write.used.map { (origin: $0.key, use: $0.value) }, of: held.id, project: project, day,
        at: now)
      return (.stored(write.stored), answer, write.named)
    }
  }

  /// Records a server's process, making the service, its release and its host where they are not there, and the production
  /// release a deploy when no record of it came first, and answers its settings.
  public func recordProcess(
    answeringSettingsFor process: PlannedProcess, project: ProjectID, now: Timestamp
  )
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
    let release = try ensureRelease(
      service: service, version: process.release.version, build: process.release.build,
      at: now)
    guard process.counts, try !read.isDeployed(release) else { return (release, nil) }
    return (release, try makeDeploy(of: release, at: now))
  }
}

/// A server's logged error that vigil could not read or group, which every one is, as its site is in the source: a fault of
/// vigil's own. It fails its batch, which its process holds and sends again until a mended vigil stores it, where a row
/// stored with a reason alone would be counted by nothing and told to nobody. What that costs the process, which sends
/// nothing else meanwhile, server/SPEC.md 4 says at `reports`.
struct ServerErrorNotGrouped: Error, Equatable, CustomStringConvertible {
  /// Its site, and never its message, which is the user's text.
  var site: LoggedError.Site
  /// Nil of one that was read and made no group.
  var unread: Unresolved?

  var description: String {
    let place =
      switch site {
      case .swift(let frame): "\(frame.fileID):\(frame.line)"
      case .jvm(let stack): stack.first.map { "\($0.className).\($0.method)" } ?? "no frame"
      }
    let why = unread.map { "was not read (\($0.rawValue))" } ?? "was read and made no group"
    return
      "a fault of vigil's: a server's logged error at \(place) \(why), so its batch is not stored"
  }
}

/// Reads a server's logged error as the worker reads an app's, with no symbol file, and gives the key of its group.
/// `budget` is what an error of its size may take, but in a test.
func readServerError(_ logged: LoggedError, budget: WorkBudget? = nil) throws(ServerErrorNotGrouped)
  -> (read: Resolved, key: GroupKey)
{
  let body = logged.body
  var budget = budget ?? WorkBudget(reading: body.count)
  let read: Resolved
  do throws(Unresolved) {
    read = try readWithNoSymbolFile(.loggedError, body: body, budget: &budget)
  } catch {
    throw ServerErrorNotGrouped(site: logged.site, unread: error)
  }
  guard case .group(let key) = grouped(read, appBinaries: [], symbolless: []) else {
    throw ServerErrorNotGrouped(site: logged.site, unread: nil)
  }
  return (read, key)
}

/// The logged errors of a server's batch, read before its transaction, with the bodies that the keep rule may keep there.
private struct ReadErrors {
  struct One {
    var read: Resolved
    var key: GroupKey
    /// Nil of one whose body no rule keeps: a debug process's, one past `mostKeptTogether` of its group, and each of a day
    /// that stores none.
    var body: BlobKey?
  }

  // lookup: an error's, found by its dedupe key, which holds its place in the batch
  private var each: [String: One] = [:]
  private(set) var bodies: [(key: BlobKey, bytes: Data)] = []

  init(_ plan: ServerPlan, project: ProjectID, storesBodies: Bool, now: Timestamp) throws {
    // lookup: how many of a group's have a body, by its fingerprint
    var ofGroup: [String: Int] = [:]
    // in the order in which they are stored, which the rule counts them in
    let errors =
      plan.parts.flatMap(\.lines).compactMap(\.error) + plan.looseLines.compactMap(\.line.error)
    for logged in errors {
      let (read, key) = try readServerError(logged.error)
      var one = One(read: read, key: key, body: nil)
      if storesBodies, plan.process.counts, ofGroup[key.fingerprint, default: 0] < mostKeptTogether
      {
        ofGroup[key.fingerprint, default: 0] += 1
        let body = BlobKey.report(project: project, at: now)
        one.body = body
        bodies.append((body, logged.error.body))
      }
      each[logged.dedupeKey] = one
    }
  }

  subscript(_ logged: PlannedLoggedError) -> One {
    guard let one = each[logged.dedupeKey] else {
      fatalError("the logged error \(logged.dedupeKey) is stored and was not read with its batch")
    }
    return one
  }
}

/// One server's batch being written, in its transaction.
private struct ServerBatchWrite {
  let tx: WriteTx
  let errors: ReadErrors
  let service: StoredService
  // lookup: asked for by the name of a part's origin
  let services: [String: StoredService]
  let release: ReleaseID
  let process: PlannedProcess
  /// What the project's day stores of the batch.
  let room: DayRoom
  let now: Timestamp
  var stored: StoredServerBatch
  /// What was stored, by the service whose rate sampled it.
  // lookup: by the origin's id, each one row of service_days
  private(set) var used: [ServiceID: DayUse] = [:]
  /// The bodies that a row names.
  private(set) var named: [BlobKey] = []

  /// Adds a row of `origin`'s, which came as it was sampled, or whatever the rate where not `isSampled`.
  private mutating func addRow(bytes: Int, isSampled: Bool, origin: ServiceID) {
    used[origin, default: .none].add(rows: 1, bytes: bytes, isSampled: isSampled)
  }

  /// A part in the sample is stored whole. One outside it is stored whole while the keep rule keeps one of its problems,
  /// which the rest is the context of, and else its problems are counted alone. Whichever it is, one that the project's day has
  /// no room for is counted alone: each once it stores counts alone, and before that one that holds no problem.
  mutating func store(_ part: PlannedPart) throws {
    // looked up and never made: a server's batch would else make an app's service
    let origin = services[part.origin]
    guard
      let taken = take(part.sampledAt, by: origin?.settings, holdsAProblem: part.holdsAProblem)
    else { return }
    let originID = origin?.id ?? service.id
    let hasRoom = room.stores(isOfAProblem: part.holdsAProblem)
    // a debug process's problems are counted nowhere, so no count could keep them by a rule
    var keeps = hasRoom && (!process.counts || taken.sampledAt != nil)
    for error in part.lines.compactMap(\.error) {
      if !hasRoom {
        try count(error)
      } else if try store(error, trace: part.traceID, origin: originID).keepsBody {
        keeps = true
      }
    }
    // read of every problem before any is written, as each written is one more the rule counts
    for span in part.spans where hasRoom && !keeps && span.isProblem {
      // the name takes its place of the service's here, as each problem is counted below under it, kept or not
      let name = try tx.operationName(span.operation.name, service: service.id)
      keeps = try tx.read.keepsProblem(name, service: service.id, release: release, at: now)
    }
    // a line has no id by which it could be known, so each is one more
    var holdsMore = part.lines.contains { $0.error != nil || taken.sampledAt != nil }
    for span in part.spans where keeps || taken.sampledAt != nil || span.isProblem {
      if try store(span, sampledAt: taken.sampledAt, origin: originID, keeps: keeps) {
        holdsMore = true
      }
    }
    if !hasRoom, holdsMore {
      stored.pastDay += 1
    } else if !keeps, holdsMore {
      stored.pastKeep += 1
    }
    for line in part.lines where keeps {
      try insert(
        line.line, weight: serverWeight(isProblem: line.error != nil, sampledAt: taken.sampledAt),
        contextOf: nil, isSampled: taken.sampledAt != nil, origin: originID)
    }
  }

  mutating func store(_ loose: PlannedLooseLine) throws {
    guard
      let taken = take(
        loose.sampledAt, by: service.settings, holdsAProblem: loose.line.error != nil)
    else { return }
    guard room.stores(isOfAProblem: loose.line.error != nil) else {
      if let error = loose.line.error {
        try count(error)
      }
      stored.pastDay += 1
      return
    }
    let error = try loose.line.error.map { try store($0, trace: nil, origin: service.id) }
    // a debug process's error keeps no body, and its lines are stored whatever the rule, as no count could keep them by one.
    // The lines before an error come whatever the rate, as it does
    if let error, error.keepsBody || !process.counts {
      for line in loose.before {
        try insert(
          line, weight: Estimated(weight: 0), contextOf: .report(error.id), isSampled: false,
          origin: service.id)
      }
    }
    guard !process.counts || taken.sampledAt != nil || error?.keepsBody == true else {
      stored.pastKeep += 1
      return
    }
    try insert(
      loose.line.line, weight: serverWeight(isProblem: error != nil, sampledAt: taken.sampledAt),
      contextOf: nil, isSampled: taken.sampledAt != nil, origin: service.id)
  }

  /// Stores a line of the SDK's own.
  mutating func store(_ line: Line) throws {
    guard room.stores(isOfAProblem: false) else {
      stored.pastDay += 1
      return
    }
    try insert(
      line, weight: Estimated(weight: 1), contextOf: nil, isSampled: false, origin: service.id)
  }

  /// Counts the problems past those its process sent whole. A debug process's count toward nothing.
  mutating func count(_ problems: PlannedCount) throws {
    guard process.counts else { return }
    stored.counted += problems.count
    switch problems.subject {
    case .loggedError(let error):
      _ = try count(problems.count, by: readServerError(error).key)
    case .operation(let name, let origin):
      try tx.countProblems(
        problems.count, of: try tx.operationName(name, service: service.id),
        origin: services[origin]?.id ?? service.id, service: service.id,
        release: release, at: now)
    }
  }

  private mutating func insert(
    _ line: Line, weight: Estimated, contextOf: StoredContext?, isSampled: Bool, origin: ServiceID
  ) throws {
    let bytes = try tx.insertLine(
      line, weight: weight, contextOf: contextOf, service: service.id, release: release,
      instance: process.instance, counts: process.counts, receivedAt: now)
    stored.lines += 1
    addRow(bytes: bytes, isSampled: isSampled, origin: origin)
  }

  /// How a record is taken, nil for what is not stored.
  private mutating func take(
    _ sent: SamplingRate?, by origin: ServiceSettings?, holdsAProblem: Bool
  ) -> Taken? {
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

  /// Counts a logged error of which nothing is stored: never of a debug process.
  private func count(_ logged: PlannedLoggedError) throws {
    guard process.counts else { return }
    _ = try count(1, by: errors[logged].key)
  }

  /// Stores a logged error's report, grouped and counted, with its body when the keep rule keeps it: never of a debug
  /// process, whose errors join no group. It comes whatever the rate, so no rate is said of its row.
  private mutating func store(
    _ logged: PlannedLoggedError, trace: String?, origin: ServiceID
  ) throws -> (id: ReportID, keepsBody: Bool) {
    let error = errors[logged]
    var keeps = false
    var group: GroupID?
    if process.counts {
      let counted = try count(1, by: error.key)
      group = counted.group
      keeps = keepsBody(
        reportsInRelease: counted.inRelease,
        keptThisHour: try group.map {
          try tx.read.keptBodies(of: $0, inHourOf: now, besides: nil, enough: keepPerHour)
        }
          ?? tx.read.keptUnsymbolicatedBodies(
            of: release, inHourOf: now, besides: nil, enough: keepPerHour))
    }
    if keeps {
      guard let body = error.body else {
        fatalError(
          "the keep rule keeps the body of \(logged.dedupeKey), past the \(mostKeptTogether) of its group in its batch"
        )
      }
      named.append(body)
    }
    let (id, bytes) = try tx.insertReadError(
      error.read, group: group, service: service.id, release: release, instance: process.instance,
      at: now, dedupeKey: logged.dedupeKey,
      loggedAt: Timestamp(clampingMilliseconds: logged.error.atMilliseconds),
      traceID: trace, blobKey: keeps ? error.body?.rawValue : nil, counts: process.counts)
    stored.reports += 1
    addRow(
      bytes: bytes + (keeps ? logged.error.body.count : 0), isSampled: false, origin: origin)
    return (id, keeps)
  }

  /// Counts logged errors of the key's group, or for the release alone where the day has no room for their group: answers the
  /// group, and how many it, or the errors of the release in none, has in the release.
  private func count(_ errors: Int, by key: GroupKey) throws -> (group: GroupID?, inRelease: Int) {
    let group = try tx.group(
      service: service.id, fingerprint: key.fingerprint, title: key.title, outcome: key.outcome,
      release: release, at: now)
    guard let group else {
      return (
        nil,
        try tx.countUnsymbolicated(
          errors, of: release, at: now, missing: [], enough: keepFirstPerRelease + 1)
      )
    }
    return (
      group,
      try tx.countErrors(
        errors, in: group, release: release, instance: process.instance, launch: nil, at: now)
    )
  }

  /// Stores a span when its part is kept, and counts it unless it was stored before. One that is a problem's context
  /// counts nothing, and its name takes no place of the service's. Answers false of one stored before.
  private mutating func store(
    _ span: PlannedSpan, sampledAt rate: SamplingRate?, origin: ServiceID, keeps: Bool
  ) throws -> Bool {
    let operation = span.operation
    let isCounted = process.counts && (rate != nil || span.isProblem)
    let name =
      isCounted ? try tx.operationName(operation.name, service: service.id) : operation.name
    if keeps {
      let own =
        name == operation.name ? [] : [Attribute(key: ownNameAttribute, value: operation.name)]
      let inserted = try tx.insertOperation(
        StoredOperationInput(
          name: name, span: operation.span, parentSpanID: operation.parentSpanID,
          startedAt: operation.startedAt, durationMicroseconds: operation.durationMicroseconds,
          outcome: operation.outcome, reason: operation.reason,
          attributes: own + operation.attributes, count: operation.count,
          weight: serverWeight(isProblem: span.isProblem, sampledAt: rate), sampled: rate != nil,
          origin: origin, isRoot: span.isRoot, counts: process.counts, isProblem: span.isProblem),
        service: service.id, release: release, instance: process.instance, receivedAt: now)
      guard let inserted else { return false }
      stored.operations += 1
      addRow(bytes: inserted.bytes, isSampled: rate != nil, origin: origin)
    } else if try tx.read.isStored(operation.span, of: service.id) {
      return false
    }
    guard isCounted else { return true }
    try tx.countOperation(
      CountedOperation(
        name: name, durationMicroseconds: operation.durationMicroseconds,
        failed: operation.outcome == .failed, overBudget: span.isPastBudget,
        weight: rate.map(Estimated.init(sampledAt:)), origin: origin),
      service: service.id, release: release, at: now)
    if span.isRoot, let rate {
      try tx.countUnit(
        service: service.id, release: release, at: now, weight: Estimated(sampledAt: rate))
      stored.roots += 1
    }
    return true
  }
}
