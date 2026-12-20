public import Domain

/// The days the daily pass reads a group's events over, and the brief shows them for.
public let untrackedWeek: Int64 = 7 * 86_400_000_000
/// A backlog opens a few; the next wait until those are fixed or dismissed.
public let untrackedPerProject = 3

/// A group or an operation no finding named, as the daily pass reads it.
public struct UntrackedCandidate: Equatable, Sendable {
  /// Which wait behind which, in order: an app that logs many errors, or whose operations fail often, holds no crash
  /// back.
  public enum Kind: Int, Equatable, Sendable {
    case crashOrHang, loggedError, operation
  }

  public var week: Untracked
  public var kind: Kind
  /// It has events in a release whose deploy, no baseline, is yet to judge it: that verdict's finding names suspects.
  public var isJudgedByAWatchingDeploy: Bool

  public init(week: Untracked, kind: Kind, isJudgedByAWatchingDeploy: Bool) {
    self.week = week
    self.kind = kind
    self.isJudgedByAWatchingDeploy = isJudgedByAWatchingDeploy
  }
}

/// The groups and operations no finding named to open findings of, by kind and the most events of the week first within
/// each, then in the order given, so the project holds at most `untrackedPerProject` open: any with an event in the week
/// that no watching deploy's verdict will judge. An existing crash is an agent's work as much as a new one; the cap
/// bounds the backlog, not a threshold of age or count.
public func untrackedToOpen(_ candidates: [UntrackedCandidate], openUntracked: Int) -> [Untracked] {
  let open = candidates.enumerated()
    .filter { !$0.element.isJudgedByAWatchingDeploy && $0.element.week.events > 0 }
    .sorted {
      ($0.element.kind.rawValue, -$0.element.week.events, $0.offset)
        < ($1.element.kind.rawValue, -$1.element.week.events, $1.offset)
    }.map(\.element.week)
  return Array(open.prefix(max(0, untrackedPerProject - openUntracked)))
}
