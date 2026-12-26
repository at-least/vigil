/// What a recurrence must match.
public enum FindingSubject: Hashable, Sendable, Codable {
  case group(id: GroupID, rule: GroupRule)
  case operation(service: ServiceID, name: String, rule: OperationRule)
  /// An app service's sessions.
  case crashRate(service: ServiceID)
}

public enum GroupRule: String, Hashable, Sendable, Codable, CaseIterable {
  case newError, errorReturned, errorRate, untracked
}

public enum FindingState: Equatable, Sendable, Codable {
  case open
  case fixed(commit: CommitSHA, declaredAt: Timestamp, by: TokenName)
  case verified(byDeploy: DeployID, at: Timestamp)
  case dismissed(reason: String, by: TokenName, at: Timestamp)

  /// The deploy that verified the fix, nil in every other state.
  public var verifiedBy: DeployID? {
    if case .verified(let deploy, _) = self { deploy } else { nil }
  }
}

/// A fix as a fixed finding's state holds it. It is made of a fixed state alone, so what moves a finding by it (a verdict,
/// which verifies or reopens it) is asked of no other.
public struct DeclaredFix: Equatable, Sendable {
  public let commit: CommitSHA
  public let declaredAt: Timestamp
  public let by: TokenName

  /// Nil of a finding in any other state.
  public init?(_ state: FindingState) {
    guard case .fixed(let commit, let declaredAt, let by) = state else { return nil }
    self.commit = commit
    self.declaredAt = declaredAt
    self.by = by
  }
}

/// What opened a finding.
public enum FindingEvidence: Equatable, Sendable, Codable {
  /// A deploy's look found it.
  case regression(Regression, deploy: DeployID)
  /// The daily pass found a group with events, or an operation with problems, in the last week that no finding named.
  case untracked(Untracked)

  public var subject: FindingSubject {
    switch self {
    case .regression(let regression, _): regression.subject
    case .untracked(let week):
      switch week.subject {
      case .group(let group, _): .group(id: group, rule: .untracked)
      case .operation(let service, let name):
        .operation(service: service, name: name, rule: .untracked)
      }
    }
  }
}

/// A group's or an operation's week as the daily pass saw it.
public struct Untracked: Equatable, Sendable, Codable {
  public var subject: Subject
  /// The group's reports, or the operation's problems, in [from, to].
  public var events: Int
  /// What `events` is a rate over in [from, to]: the group's service's units, or the operation's runs.
  public var exposure: Counted
  public var from: Timestamp
  public var to: Timestamp

  public enum Subject: Equatable, Sendable, Codable {
    /// With its distinct installs in the hours of [from, to], exact up to `installsPerHour` of a release an hour.
    case group(GroupID, installs: GroupInstalls)
    case operation(service: ServiceID, name: String)
  }

  public init(
    subject: Subject, events: Int, exposure: Counted, from: Timestamp, to: Timestamp
  ) {
    self.subject = subject
    self.events = events
    self.exposure = exposure
    self.from = from
    self.to = to
  }
}

/// One entry of a finding's log: who moved it with which words is one read.
public enum FindingLogEntry: Equatable, Sendable, Codable {
  /// `deploy`'s look opened it, with what the look compared and what it found of the subject. A later deploy's rate that
  /// reopens it changes the finding's evidence, and this entry still names the deploy that opened it.
  case opened(Evidence, found: Regression, deploy: DeployID)
  /// The daily pass opened it.
  case openedUntracked(Untracked)
  case note(String)
  case moved(FindingState)
  /// Its subject came back in the window of `deploy`, which logs it once. `found` is what the look found of it, nil where it
  /// saw the subject and found no rise: one event of a crash in a window that judges its fix.
  case recurred(Evidence, found: Regression?, deploy: DeployID)
}

/// A deploy whose release registered a fix's commit, as a stale fix's status line reads it.
public struct FixDeploy: Equatable, Sendable {
  public var deploy: DeployID
  /// When its release was last registered.
  public var registeredAt: Timestamp?
  public var verification: Verification

  public init(deploy: DeployID, registeredAt: Timestamp?, verification: Verification) {
    self.deploy = deploy
    self.registeredAt = registeredAt
    self.verification = verification
  }
}

/// A decided deploy whose release holds a fix's commit, and why its verdict left the fix as it was.
public struct UnsettledFix: Equatable, Sendable, Codable {
  public var deploy: DeployID
  public var why: Why

  public enum Why: Equatable, Sendable, Codable {
    /// Its window held errors that made no group, some for want of a symbol file, any of which may be the error the fix was
    /// for.
    case unsymbolicated(errors: Int)
    /// So it did, and none of them lacked a file: their day had made its groups (`maxNewGroupsPerDay`).
    case pastTheDaysGroups(errors: Int)
    /// Its window held reports still to be read when it was decided, any of which may be of the error the fix was for.
    case pendingReports(Int)
    /// Its window held `have` of its service's units, an app's sessions or a server's root operations, of the `need` this
    /// fix's rule judges it on: sampled or estimated, as the rule's rate is (6.3).
    case tooFewUnits(of: ServiceKind, have: Int, need: Int)
    /// Its window held too few runs of the fix's operation to judge it on, or a count that told neither: a verdict's
    /// evidence keeps no count of an operation, so which is not known.
    case tooFewOperations
    /// Of a server's volume: its release served no whole day, which a volume's fix is judged on alone.
    case noWholeDay
    /// Of a server's volume: the day held too few of the operation's runs to tell its return, or a count that told
    /// neither: a verdict's evidence keeps no count of an operation, so which is not known.
    case tooFewRunsInItsDay
    /// Its window held enough, and a count or a p95 between what a fix leaves and what reopens it.
    case tooCloseToTell
    /// Its verdict came before the fix was declared or its release registered the commit, so it judged no fix.
    case decidedBefore

    /// A reason without its numbers, which every deploy it is said of together shares, in the order in which
    /// `unsettledFixWords` says them.
    enum Kind: CaseIterable {
      case unsymbolicated, pastTheDaysGroups, pendingReports, tooFewUnits, tooFewOperations
      case noWholeDay, tooFewRunsInItsDay, tooCloseToTell, decidedBefore
    }

    var kind: Kind {
      switch self {
      case .unsymbolicated: .unsymbolicated
      case .pastTheDaysGroups: .pastTheDaysGroups
      case .pendingReports: .pendingReports
      case .tooFewUnits: .tooFewUnits
      case .tooFewOperations: .tooFewOperations
      case .noWholeDay: .noWholeDay
      case .tooFewRunsInItsDay: .tooFewRunsInItsDay
      case .tooCloseToTell: .tooCloseToTell
      case .decidedBefore: .decidedBefore
      }
    }
  }

  public init(deploy: DeployID, why: Why) {
    self.deploy = deploy
    self.why = why
  }
}

public enum Verdict: Equatable, Sendable, Codable {
  case pass
  case regressed
  case inconclusive(reason: InconclusiveReason)
}

public enum InconclusiveReason: String, Sendable, Codable, CaseIterable {
  /// A service's first deploy: on an empty database every error would read as new.
  case baseline
  /// The window held no session sampled, or of a server no root operation.
  case noData
  /// Its window ended (an app's at `adoptionDeadline`, a server's at `serverWindow` or its next deploy) before the
  /// release had the sessions, or the root operations, to decide.
  case deadline
  /// The release had enough, but the window before had fewer than `minSessions`, or of a server `minRoots`: its rates
  /// were compared with nothing, so no pass can be claimed.
  case tooFewBefore
  /// Every other rule would pass it, but its window holds unsymbolicated errors: what they are is unknown.
  case unsymbolicated
}

/// A move of a finding that is refused, worded once at the API.
public enum Refusal: Error, Equatable, Sendable {
  case commitAlreadyDeployed(CommitSHA, by: DeployID)
  case reopenOfAFindingNotDismissed
  case fixOfAVerifiedFinding
  case dismissalOfADismissedFinding
}

/// What settles a fix, as the brief says it: what its subject's count is, and the most a fixed one shows.
public enum FixTerms: Equatable, Sendable {
  /// What a rate counts over what.
  public enum Counted: Equatable, Sendable {
    case eventsOverExposure, crashesOverSessionsSampled, problemsOverRuns, problemsOverRunsSampled
    /// Of runs of several origins, each held to its own share: the bound is their sum over the mix it was opened at.
    case problemsOverRunsSampledByOrigin
  }

  /// A crash or a hang: no event at all.
  case gone
  /// None over `over`, or at most `perThousand` over more.
  case rate(Counted, perThousand: Double, over: Int)
  /// A p95 of at most `atMost` over at least `over` runs sampled, and none past `past`, in microseconds.
  case duration(atMost: Int64, past: Int64, over: Int)
  /// About the runs sampled a thousand sessions sampled held before, over at least `over`.
  case volume(perThousand: Double, over: Int)
  /// A server's: about the runs sampled a whole day held before, of the origins that had fallen (`fallenOrigins`).
  case dailyVolume(runs: Double)
}

extension FindingSubject {
  /// Whether both are one thing to fix: a group or a service's crash rate, whatever the rule, or one fault of an
  /// operation.
  public func isOfTheSameFault(as other: FindingSubject) -> Bool {
    switch (self, other) {
    case (.group(let one, _), .group(let another, _)): one == another
    case (
      .operation(let service, let name, let rule), .operation(let service2, let name2, let rule2)
    ):
      service == service2 && name == name2 && rule.ofTheSameFault.contains(rule2)
    case (.crashRate(let one), .crashRate(let another)): one == another
    case (.group, _), (.operation, _), (.crashRate, _): false
    }
  }
}
