public import Domain
import Findings
import Foundation
import Store
public import Verify

/// What one look at a deploy's verification did.
public struct LookedAt: Equatable, Sendable {
  public var deploy: DeployID
  public var look: Look
  /// The findings it opened.
  public var opened: [FindingID]
  /// How many regressions it found, those it counted alone among them.
  public var found: Int
  /// How many of them no finding names (`maxNamedOfARule`).
  public var leftOut: Int
}

/// What one due deploy's look did.
public enum VerifyOutcome: Equatable, Sendable {
  case looked(LookedAt)
  /// The look threw: its transaction wrote nothing, and the deploy is looked at again an hour later, which is committed.
  case failed(DeployID, String)
}

/// A deploy's look failed, and so did the write of its next look: the deploy is due again at once.
struct LookNotPutOff: Error, CustomStringConvertible {
  var deploy: DeployID
  var look: String
  var write: String

  var description: String {
    "deploy \(deploy.rawValue): its look failed (\(look)), and so did the write of its next look (\(write))"
  }
}

/// What a registration stored.
public struct RegisteredRelease: Equatable, Sendable {
  /// Newest first.
  public var commits: [CommitSHA]
  /// The deploy it made of an app's release that was live already.
  public var deploy: DeployID?
}

/// A registration refused, worded once by HTTP.
public enum RegistrationRefusal: Error, Equatable, Sendable {
  case noProject(slug: String)
  /// A line of the body is no commit's whole SHA; `line` counts from 1.
  case notACommit(line: Int, text: String)
  case noCommits
  case databaseLost(DatabaseLost)
  case storage(String)
}

/// The most deploys one pass looks at, a guess: the tick feeds the watchdog after them, and a look that may decide reads an
/// operation's minutes for each name (server/SPEC.md 6.4), which takes seconds of a service with `maxOperationNames` of them.
/// So many of those end about when a pass is said to run long, and well before `WatchdogSec` (deploy/vigil.service); of
/// looks that take milliseconds the ticks make thousands an hour all the same.
let looksPerPass = 3

extension Service {
  /// Looks at the deploys whose verification is due at `now`, the longest due first and `looksPerPass` at the most (the
  /// next tick's pass looks at the rest). Each look reads its windows on a snapshot, beside the writer, and does what
  /// follows in a write transaction of its own: sets its next look and opens the findings of the new and returned errors
  /// it sees, or decides it, settles each regression of its verdict with the findings of its subject as they are then,
  /// and judges the fixes it brought. A deploy whose look fails is
  /// looked at again an hour later, and the next is looked at. `did` is told each deploy's outcome once it is committed,
  /// a failed look's next one too, so where a later one ends the pass, those before it are said all the same. A failed
  /// look whose next one cannot be written ends the pass with a `LookNotPutOff`.
  public func verifyDue(now: Timestamp, did: (VerifyOutcome) -> Void) async throws {
    for deploy in try await store.read({ tx in try tx.dueDeploys(now: now, limit: looksPerPass) }) {
      let outcome: VerifyOutcome
      do {
        let seen = try await store.read { tx in try seen(of: deploy, now: now, tx: tx) }
        outcome = .looked(try await store.write { tx in try concludeLook(seen, now: now, tx: tx) })
      } catch let stop where stop is CancellationError || stop is DatabaseLost {
        throw stop
      } catch let failure {
        do {
          // looked at again with the next hour's, not each second
          try await store.write { tx in try tx.setNextLook(now.adding(lookEvery), of: deploy) }
        } catch let stop where stop is CancellationError || stop is DatabaseLost {
          throw stop
        } catch {
          throw LookNotPutOff(
            deploy: deploy, look: String(describing: failure), write: String(describing: error))
        }
        outcome = .failed(deploy, String(describing: failure))
      }
      did(outcome)
    }
  }

  /// Registers a release's commits, newest first, fills the ranges of its deploy and the one after it, and makes an app's
  /// release that was live already a deploy.
  public func register(
    slug: String, service name: String, version: String, build: String, commits text: String,
    now: Timestamp
  ) async throws(RegistrationRefusal) -> RegisteredRelease {
    let commits = try parseCommits(text)
    do {
      let deploy = try await store.write { tx in
        guard let project = try tx.read.project(slug: slug) else {
          throw RegistrationRefusal.noProject(slug: slug)
        }
        let service = try tx.ensureService(project: project.id, name: name).id
        let release = try tx.register(
          service: service, version: version, build: build, commits: commits, at: now)
        for deploy in try tx.read.deploysRangedBy(release: release) {
          try tx.setRange(range(try tx.read.rangeInputs(of: deploy)), of: deploy)
        }
        return try tx.deployWhereReady(release, at: now)
      }
      return RegisteredRelease(commits: commits, deploy: deploy)
    } catch let refusal as RegistrationRefusal {
      throw refusal
    } catch let lost as DatabaseLost {
      throw .databaseLost(lost)
    } catch {
      throw .storage(String(describing: error))
    }
  }
}

/// What a look read of a deploy's windows.
struct LookSeen: Sendable {
  var deploy: DueDeploy
  var after: ClosedRange<Int64>
  var groups: WindowGroups
  var windows: Windows
  var mayDecide: Bool
}

/// The reads of a look that grow with what the deploy's windows hold: none of them needs the writer.
func seen(of id: DeployID, now: Timestamp, tx: ReadTx) throws -> LookSeen {
  let deploy = try tx.dueDeploy(id)
  let minutes = deploy.watched.windowMinutes(at: now)
  let exposures = try tx.exposures(
    service: deploy.serviceID, release: deploy.releaseID, before: minutes.before,
    after: minutes.after)
  let groups = try tx.windowGroups(
    deploy: deploy.id, release: deploy.releaseID, before: minutes.before,
    after: minutes.after, newOfAKind: maxNamedOfAGroupKind)
  let holdsAWholeDay =
    deploy.watched.kind == .server && deploy.watched.isWholeDay(at: now)
    ? servedTheDay(
      exposures.after.units.estimated,
      of: try tx.exposedUnits(service: deploy.serviceID, minutes: minutes.after).estimated)
    : false
  var windows = Windows(
    service: deploy.serviceID, before: exposures.before, after: exposures.after,
    groups: groups.read.map {
      GroupCount(
        group: $0.group, isNew: $0.isNew, wasVerified: $0.wasVerified,
        before: WholeCount(problems: $0.before), after: WholeCount(problems: $0.after))
    },
    pendingReports: try tx.pendingReports(release: deploy.releaseID, minutes: minutes.after),
    unsymbolicated: try tx.unsymbolicated(release: deploy.releaseID, minutes: minutes.after),
    aFixNeedsMore: false, holdsAWholeDay: holdsAWholeDay)
  let mayDecide = mayDecide(deploy.watched, now: now, windows: windows)
  // the one read of a look that grows with the minutes of every operation, for the looks that may judge them
  if !deploy.watched.isBaseline, mayDecide {
    windows.operations = try tx.operationWindows(
      service: deploy.serviceID, release: deploy.releaseID, before: minutes.before,
      after: minutes.after)
  }
  return LookSeen(
    deploy: deploy, after: minutes.after, groups: groups, windows: windows, mayDecide: mayDecide)
}

/// What a look does with what it read: the findings and the fixes it settles are read here, in the write that moves them.
func concludeLook(_ read: LookSeen, now: Timestamp, tx: WriteTx) throws -> LookedAt {
  // a next deploy made since the read ends a server's window, and has it looked at again at once
  let isAsRead = try tx.read.dueDeploy(read.deploy.id) == read.deploy
  let seen = isAsRead ? read : try seen(of: read.deploy.id, now: now, tx: tx.read)
  let deploy = seen.deploy
  var windows = seen.windows
  let fixes = try broughtFixes(
    by: deploy, groups: seen.groups.read, after: seen.after, holdsAWholeDay: windows.holdsAWholeDay,
    tx: tx)
  let waitsFor = fixes.filter {
    isWorthWaitingFor(
      fixOf: $0.finding.evidence, outcome: $0.finding.groupOutcome, by: deploy.id,
      after: windows.after, held: $0.seen, unsymbolicated: windows.unsymbolicated,
      elapsed: deploy.watched.elapsed(at: now))
  }.map(\.finding.id)
  windows.aFixNeedsMore = !waitsFor.isEmpty
  let look = look(deploy.watched, now: now, windows: windows)
  let (evidence, found) =
    switch look {
    case .wait(_, let evidence, let found), .decide(_, let evidence, let found): (evidence, found)
    }
  let settling = try settling(
    found, of: deploy, groups: seen.groups, tx: tx)
  switch look {
  case .wait(let next, _, _):
    // it finds new and returned errors alone, and a returned one has the finding it was verified by
    try tx.setVerification(
      .watching(
        nextLookAt: next, waitsFor: seen.mayDecide ? waitsFor : [],
        newErrorsLeftOut: settling.newErrorsLeftOut, lastLook: evidence), of: deploy.id)
  case .decide(let verdict, _, _):
    try tx.setVerification(
      .decided(verdict: verdict, evidence: evidence, found: settling.asFound), of: deploy.id)
  }
  // before the regressions: one of a fault whose fix this verdict verifies is a finding of its own, where logged on the
  // fixed one it would go with it
  if case .decide = look {
    for fix in fixes {
      try judge(fix, of: deploy, evidence: evidence, found: found, now: now, tx: tx)
    }
  }
  var opened: [FindingID] = []
  for regression in settling.named {
    if let finding = try settle(
      regression, of: deploy, evidence: evidence, after: seen.after, now: now, tx: tx)
    {
      opened.append(finding)
    }
  }
  return LookedAt(
    deploy: deploy.id, look: look, opened: opened,
    found: settling.counts.reduce(0) { $0 + $1.found },
    leftOut: settling.counts.reduce(0) { $0 + $1.leftOut })
}

/// Which of a look's regressions meet a finding or open one, by what the findings name.
private func settling(
  _ found: [Regression], of deploy: DueDeploy, groups: WindowGroups, tx: WriteTx
) throws -> Settling {
  let namedOperations =
    found.contains { if case .operation = $0.subject { true } else { false } }
    ? try tx.read.namedOperations(of: deploy.serviceID) : []
  // lookup: asked of each regression alone
  let read = Dictionary(uniqueKeysWithValues: groups.read.map { ($0.group, $0) })
  // a baseline finds nothing, whatever new errors were counted
  let unread = deploy.watched.isBaseline ? .none : groups.unread
  return Settling(found, unread: unread) { regression in
    switch regression.subject {
    case .group(let id, _):
      guard let group = read[id] else {
        fatalError("a look found \(regression) of a group it did not read")
      }
      return KnownSubject(kind: group.kind, isNamed: group.isNamed)
    case .operation:
      return KnownSubject(
        kind: .operation,
        isNamed: namedOperations.contains { $0.isOfTheSameFault(as: regression.subject) })
    // a service has one, so its rule always has room for it
    case .crashRate: return KnownSubject(kind: .crashOrHang, isNamed: false)
    }
  }
}

/// What a look's regression does to the findings of its subject: an open or fixed one notes it, a verified one is
/// followed by a finding of its own, a dismissed one holds, reopens or is followed by one as `afterDismissal` says.
/// `after` are the minutes of its window after. Answers the finding it opened, if it opened one.
private func settle(
  _ regression: Regression, of deploy: DueDeploy, evidence: Evidence, after: ClosedRange<Int64>,
  now: Timestamp, tx: WriteTx
) throws -> FindingID? {
  let found = FindingEvidence.regression(regression, deploy: deploy.id)
  func open() throws -> FindingID {
    try tx.openFinding(
      project: deploy.projectID, regression: regression, deploy: deploy.id, look: evidence,
      by: vigil, at: now)
  }
  guard
    let newest = try tx.read.latestFinding(project: deploy.projectID, subject: regression.subject)
  else { return try open() }
  // each look of a watching deploy sees its new and returned errors again, and its verdict sees them once more
  if try tx.read.hasSettled(newest.id, by: deploy.id) {
    // its own finding takes the window's counts so far: a rate read off the first event of a few sessions would be
    // many times the true one, and verify a fix that changed nothing
    // one of another rule, as of a release registered since without the fix's commit, is not what it was opened for
    if case .regression(let stands, deploy.id) = newest.evidence,
      stands.subject == regression.subject, stands != regression
    {
      try tx.standFor(found, finding: newest.id)
    }
    return nil
  }
  var levelsDay: [OriginSeen] = []
  if case .dismissed = newest.state,
    case .regression(.dailyVolume(let operation, _, _, _, let days), _) = newest.evidence
  {
    levelsDay = try tx.read.operationOrigins(
      service: operation.service, name: operation.name, release: deploy.releaseID, minutes: after,
      origins: days.map(\.after.origin))
  }
  switch settlement(
    of: regression, newest: (newest.state, newest.evidence), levelsDay: levelsDay)
  {
  case .openFinding:
    return try open()
  case .logRecurrence:
    try tx.log(
      .recurred(evidence, found: regression, deploy: deploy.id), on: newest.id, by: vigil, at: now)
  case .reopen:
    try tx.log(
      .recurred(evidence, found: regression, deploy: deploy.id), on: newest.id, by: vigil, at: now)
    // a later dismissal holds at the rate it reopened at
    try tx.standFor(found, finding: newest.id)
    try tx.move(newest.id, to: .open, by: vigil, at: now)
  }
  return nil
}

/// A fixed finding whose commit a deploy's release holds, with what the window after held of its subject.
private struct BroughtFix {
  var finding: StoredFinding
  var fix: DeclaredFix
  var seen: SubjectSeen
}

/// The fixed findings whose commit this deploy's release holds, with their counts in its window `after`.
private func broughtFixes(
  by deploy: DueDeploy, groups: [GroupWindowCount], after: ClosedRange<Int64>, holdsAWholeDay: Bool,
  tx: WriteTx
) throws -> [BroughtFix] {
  // the build holds the fix only when its own registered commits do: a range says what changed since the previous
  // deploy, and an old build deployed after a newer one holds none of the newer one's commits
  try tx.read.fixedFindings(service: deploy.serviceID, heldBy: deploy.releaseID).map {
    finding, fix in
    var seen = SubjectSeen()
    switch finding.subject {
    case .group(let group, _):
      seen.groupEvents = WholeCount(problems: groups.first { $0.group == group }?.after ?? 0)
    case .operation(let service, let name, _):
      seen.operation = try tx.read.operationCounts(
        service: service, name: name, release: deploy.releaseID, minutes: after)
      seen.holdsAWholeDay = holdsAWholeDay
      if case .regression(let found, _) = finding.evidence, !found.origins.isEmpty {
        seen.origins = try tx.read.operationOrigins(
          service: service, name: name, release: deploy.releaseID, minutes: after,
          origins: found.origins.map(\.after.origin))
      }
    case .crashRate: break
    }
    return BroughtFix(finding: finding, fix: fix, seen: seen)
  }
}

/// Judges a fix this deploy brought on its decided window after.
private func judge(
  _ fix: BroughtFix, of deploy: DueDeploy, evidence: Evidence, found: [Regression],
  now: Timestamp, tx: WriteTx
) throws {
  let finding = fix.finding
  let state: FindingState
  let judgment = judgeFix(
    of: finding.subject, evidence: finding.evidence, outcome: finding.groupOutcome, by: deploy.id,
    seen: evidence, found: found, held: fix.seen)
  switch judgment {
  case .waiting: return
  case .verified: state = fix.fix.verified(byDeploy: deploy.id, at: now)
  case .recurred:
    state = fix.fix.recurred()
    // an earlier look may have logged it with a new or returned error
    if try !tx.read.hasSettled(finding.id, by: deploy.id) {
      let ofItsFault = found.first { $0.subject.isOfTheSameFault(as: finding.subject) }
      try tx.log(
        .recurred(evidence, found: ofItsFault, deploy: deploy.id), on: finding.id, by: vigil,
        at: now)
    }
  }
  try tx.move(finding.id, to: state, by: vigil, at: now)
}

/// The author of what vigil itself writes in a finding's log, where an agent's entry has its token's name: no token is
/// named so.
let vigil = "vigil"

/// A deploy's range from what its release and the previous deploy's registered.
func range(_ inputs: RangeInputs) -> CommitRange {
  commitRange(
    commits: inputs.commits,
    previous: inputs.hasPrevious ? .deployed(commits: inputs.previousCommits) : .none)
}

/// One SHA a line, newest first, as `git log --format=%H` prints them; blank lines are left out.
func parseCommits(_ text: String) throws(RegistrationRefusal) -> [CommitSHA] {
  var commits: [CommitSHA] = []
  // by bytes: "\r\n" is one Character, so a CRLF body would not split by Character
  let lines = text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
  for (index, line) in lines.enumerated() {
    let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { continue }
    guard let commit = CommitSHA(sha: text) else {
      throw .notACommit(line: index + 1, text: String(text.prefix(80)))
    }
    commits.append(commit)
  }
  guard !commits.isEmpty else { throw .noCommits }
  return commits
}
