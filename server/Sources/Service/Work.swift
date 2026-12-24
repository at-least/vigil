public import AgentAnswers
import Brief
public import Domain
import Findings
public import Foundation
import Setup
import Store

/// A verb refused, worded once by HTTP.
public enum VerbRefusal: Error, Equatable, Sendable {
  /// The id names no finding.
  case noFinding(String)
  /// The id is a project's setup item, which no verb moves: it leaves the list once it has no gap
  /// and no release of its project is full.
  case setupItem(slug: String)
  case refused(Refusal)
  case databaseLost(DatabaseLost)
  case storage(String)
}

extension Service {
  /// What an agent can start now (open findings, and each project's setup item while it has a gap or a full release),
  /// or with `all` every finding beside the setup items: the findings after `after`, at most `limit`, and the setup
  /// items once no finding is left.
  public func workList(all: Bool, after: FindingID?, limit: Int, now: Timestamp)
    async throws(QueryRefusal) -> WorkAnswer
  {
    try await query { tx in
      let found = try tx.findings(all: all, after: after, limit: limit + 1)
      let projects = try tx.projects()
      let isCut = found.count > limit
      let standing = try standingLines(
        tx, of: try projects.map { try withNewestDeploys($0, tx) }, now: now)
      return WorkAnswer(
        isOfAll: all, after: after,
        statusLines: standing.lines.count,
        findings: try found.prefix(limit).map { finding, project in
          guard let service = try tx.serviceName(finding.serviceID) else {
            throw QueryRefusal.storage(
              "finding \(finding.id.rawValue) names no service \(finding.serviceID.rawValue)")
          }
          let title: String? =
            switch finding.subject {
            case .group(let group, _): try tx.groupTitle(group)
            case .operation(_, let name, _): name
            case .crashRate: nil
            }
          return WorkAnswer.Finding(
            id: finding.id, project: project, service: service, evidence: finding.evidence,
            state: finding.state, title: title, openedAt: finding.openedAt)
        }, isCut: isCut,
        setup: isCut ? [] : setupItems(of: standing.lines), releasesUnread: standing.unread)
    }
  }

  /// Declares the finding fixed by `commit`; refused for a commit a deploy already holds.
  public func fix(
    _ id: String, commit: CommitSHA, by token: TokenName, now: Timestamp,
    answering: @escaping @Sendable (FindingID, FindingState) -> Data
  ) async throws(VerbRefusal) -> Data {
    try await verb(id, tool: "fix", by: token, now: now, answering: answering) { finding, tx in
      if let deploy = try tx.read.deployOf(commit: commit, service: finding.serviceID) {
        throw VerbRefusal.refused(.commitAlreadyDeployed(commit, by: deploy))
      }
      return try move(finding, .fix(commit: commit, by: token), by: token, now: now, tx: tx)
    }
  }

  public func dismiss(
    _ id: String, reason: String, by token: TokenName, now: Timestamp,
    answering: @escaping @Sendable (FindingID, FindingState) -> Data
  ) async throws(VerbRefusal) -> Data {
    try await verb(id, tool: "dismiss", by: token, now: now, answering: answering) { finding, tx in
      try move(finding, .dismiss(reason: reason, by: token), by: token, now: now, tx: tx)
    }
  }

  public func reopen(
    _ id: String, reason: String, by token: TokenName, now: Timestamp,
    answering: @escaping @Sendable (FindingID, FindingState) -> Data
  ) async throws(VerbRefusal) -> Data {
    try await verb(id, tool: "reopen", by: token, now: now, answering: answering) { finding, tx in
      try tx.log(.note(reason), on: finding.id, by: token.rawValue, at: now)
      return try move(finding, .reopen, by: token, now: now, tx: tx)
    }
  }

  public func note(
    _ id: String, text: String, by token: TokenName, now: Timestamp,
    answering: @escaping @Sendable (FindingID, FindingState) -> Data
  ) async throws(VerbRefusal) -> Data {
    try await verb(id, tool: "note", by: token, now: now, answering: answering) { finding, tx in
      try tx.log(.note(text), on: finding.id, by: token.rawValue, at: now)
      return finding.state
    }
  }

  /// Runs a verb on the finding `id` names in one write transaction, which also counts the call and the bytes of what
  /// `answering` makes of the finding's id and the state it is left in: the verb's answer.
  private func verb(
    _ id: String, tool: String, by token: TokenName, now: Timestamp,
    answering: @escaping @Sendable (FindingID, FindingState) -> Data,
    _ body: @escaping @Sendable (StoredFinding, WriteTx) throws -> FindingState
  ) async throws(VerbRefusal) -> Data {
    do {
      return try await store.write { tx in
        if id.hasPrefix(setupPrefix) {
          let slug = String(id.dropFirst(setupPrefix.count))
          throw try tx.read.project(slug: slug) == nil
            ? VerbRefusal.noFinding(id) : VerbRefusal.setupItem(slug: slug)
        }
        guard let number = Int64(id), let finding = try tx.read.finding(FindingID(rawValue: number))
        else { throw VerbRefusal.noFinding(id) }
        let answer = answering(finding.id, try body(finding, tx))
        try tx.countToolCall(tool: tool, token: token, day: now.day, bytes: answer.count)
        return answer
      }
    } catch let refusal as VerbRefusal {
      throw refusal
    } catch let lost as DatabaseLost {
      throw .databaseLost(lost)
    } catch {
      throw .storage(String(describing: error))
    }
  }
}

private func move(
  _ finding: StoredFinding, _ event: FindingEvent, by token: TokenName, now: Timestamp, tx: WriteTx
) throws -> FindingState {
  let state: FindingState
  do {
    state = try next(finding.state, event, now: now)
  } catch {
    throw VerbRefusal.refused(error)
  }
  try tx.move(finding.id, to: state, by: token.rawValue, at: now)
  return state
}

/// The projects that have a setup item, by the lines that `status` answers of them, so that the two agree: with the gaps of a
/// `setupGap`, or with none where a release that holds the most of debug ids is all there is.
func setupItems(of lines: [StatusLine]) -> [WorkAnswer.SetupItem] {
  var items: [WorkAnswer.SetupItem] = []
  for line in lines {
    switch line {
    case .setupGap(let place, let gaps, let isAtLeast):
      items.removeAll { $0.project == place.project }
      items.append(.init(project: place.project, gaps: gaps, isAtLeast: isAtLeast))
    case .tooManyDebugIDs(let place, _):
      if items.last?.project != place.project {
        items.append(.init(project: place.project, gaps: 0, isAtLeast: false))
      }
    default:
      continue
    }
  }
  return items
}

/// The newest production releases of the project's `services` that a call named in the kept days, as they are now, by id,
/// and each service that has more with how many: a call reads them once and hands them on.
func newestReleases(
  of project: ProjectID, services: [ServiceID], _ tx: ReadTx, now: Timestamp
) throws -> (read: [ProductionRelease], unread: [(service: ServiceID, count: Int)]) {
  var read: [ProductionRelease] = []
  var unread: [(service: ServiceID, count: Int)] = []
  let keptFrom = now.day - Int64(keptDays)
  for service in services {
    read += try productionReleases(
      .newest(maxReleasesRead, keptFrom: keptFrom), of: service, project: project, tx, now: now)
    let count = try tx.releasesUnread(of: service, newest: maxReleasesRead, keptFrom: keptFrom)
    if count > 0 { unread.append((service, count)) }
  }
  return (read.sorted { $0.id.rawValue < $1.id.rawValue }, unread)
}

/// The `asked` production releases of the service as they are now, each with as many of its missing symbol files as a setup
/// brief shows, and whether it holds as many debug ids as one may and was named in the last `untrackedWeek`.
func productionReleases(
  _ asked: ReleasesAsked, of service: ServiceID, project: ProjectID, _ tx: ReadTx, now: Timestamp
) throws -> [ProductionRelease] {
  try tx.productionReleases(
    asked, of: service, project: project, missing: maxGaps,
    seenFrom: now.adding(-untrackedWeek).day)
}

/// The setup gaps of the releases.
func setupGaps(of releases: [ProductionRelease]) -> Gaps {
  gaps(
    releases.map {
      ReleaseFacts(
        service: $0.service, version: $0.version, build: $0.build, isLive: $0.isLive,
        isRegistered: $0.isRegistered, isReplaced: $0.isReplaced, missing: $0.missing,
        lacksMore: $0.lacksMore)
    })
}
