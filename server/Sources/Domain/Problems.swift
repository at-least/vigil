public struct ProblemID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

/// A text that a client wrote, marked so by its type wherever a problem holds one: a group's title, a name, a word, a host. Whoever
/// shows it shows it as data and never as an instruction.
public struct SentText: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: String
  public init(rawValue: String) { self.rawValue = rawValue }
  public init(_ text: String) { rawValue = text }
}

/// By which rule a problem is found. server/SPEC.md 6.8 says when each finds one, and why so.
public enum Rule: String, Hashable, Sendable, Codable, CaseIterable {
  case crash, error, failed, more, slower, repeated, restarted, silent

  /// Whether it finds a share that rose, which is met in every release, so that a single event says nothing of a fix.
  public var isOfARise: Bool { self == .more || self == .slower }

  /// Whether what it finds is a caller, a process or a silence, and no share of runs or of launches: how often it did is counted by
  /// the problem itself.
  public var countsWhatItFinds: Bool {
    switch self {
    case .repeated, .restarted, .silent: true
    case .crash, .error, .failed, .more, .slower: false
    }
  }
}

/// What can go wrong, each thing once: a project has one problem of a cause, for good, whichever rule found it first.
public enum Cause: Hashable, Sendable, Codable {
  case group(GroupID)
  /// The runs of a name that ended so, whatever their part.
  case end(RunNameID, RunOutcome, word: SentText)
  case slow(RunNameID)
  /// A process of the service that another one on its host came after.
  case restarted(ServiceID, host: SentText)
  case silent(ServiceID, host: SentText)
  case silentFlow(RunNameID)
  /// An `ok` of the name that no `ok` of the flow came after.
  case notFollowed(RunNameID, by: SentText)

  public var group: GroupID? { if case .group(let group) = self { group } else { nil } }

  public var name: RunNameID? {
    switch self {
    case .end(let name, _, _), .slow(let name), .silentFlow(let name), .notFollowed(let name, _):
      name
    case .group, .restarted, .silent: nil
    }
  }
}

/// What a rule found, as it was when it did: a type of its own for each rule. What is true now is asked of the counts.
public enum ProblemFacts: Equatable, Sendable, Codable {
  case crash(FirstMet)
  case error(FirstMet)
  case failed(FirstMet)
  case more(Rise)
  case slower(Slowdown)
  case repeated(Repetition)
  case restarted(Restart)
  case silentProcess(SilentProcess)
  case silentFlow(SilentFlow)
  case notFollowed(NotFollowed)

  /// A cause that is met for the first time.
  public struct FirstMet: Equatable, Sendable, Codable {
    /// In the release that met it, of the launches of an app, of the requests of a server, or of the runs of the flow.
    public var share: Share
    /// The same of the releases before, of the kept hours that the rises are asked of.
    public var before: Share
    /// The trace in which it was met, in hex, where it was in one.
    public var trace: String?

    public init(share: Share, before: Share, trace: String?) {
      self.share = share
      self.before = before
      self.trace = trace
    }
  }

  /// A share that rose since a release.
  public struct Rise: Equatable, Sendable, Codable {
    public var since: Share
    public var before: Share

    public init(since: Share, before: Share) {
      self.since = since
      self.before = before
    }
  }

  /// A name that became slower since a release.
  public struct Slowdown: Equatable, Sendable, Codable {
    /// Of the runs since, those that took longer than the p95 of the ones before, and of those before.
    public var longer: Share
    public var longerBefore: Share
    /// The p95 since and before, each as the place of its bucket in `durationBuckets`.
    public var p95: Int
    public var p95Before: Int

    public init(longer: Share, longerBefore: Share, p95: Int, p95Before: Int) {
      self.longer = longer
      self.longerBefore = longerBefore
      self.p95 = p95
      self.p95Before = p95Before
    }
  }

  /// A caller who was refused again and again.
  public struct Repetition: Equatable, Sendable, Codable {
    public var caller: SentText
    public var times: Int
    public var from: Timestamp
    public var to: Timestamp

    public init(caller: SentText, times: Int, from: Timestamp, to: Timestamp) {
      self.caller = caller
      self.times = times
      self.from = from
      self.to = to
    }
  }

  public struct Restart: Equatable, Sendable, Codable {
    /// The last sign of life of the process that never said that it stopped.
    public var lastSign: Timestamp
    /// When the one after it started.
    public var startedAt: Timestamp

    public init(lastSign: Timestamp, startedAt: Timestamp) {
      self.lastSign = lastSign
      self.startedAt = startedAt
    }
  }

  public struct SilentProcess: Equatable, Sendable, Codable {
    public var lastSign: Timestamp
    public init(lastSign: Timestamp) { self.lastSign = lastSign }
  }

  public struct SilentFlow: Equatable, Sendable, Codable {
    /// Nil of one that never had an `ok`.
    public var lastOK: Timestamp?
    /// What its rule says it may be without one.
    public var longestSeconds: Int64

    public init(lastOK: Timestamp?, longestSeconds: Int64) {
      self.lastOK = lastOK
      self.longestSeconds = longestSeconds
    }
  }

  public struct NotFollowed: Equatable, Sendable, Codable {
    public var subject: SentText
    public var at: Timestamp
    public var withinSeconds: Int64

    public init(subject: SentText, at: Timestamp, withinSeconds: Int64) {
      self.subject = subject
      self.at = at
      self.withinSeconds = withinSeconds
    }
  }

  public var rule: Rule {
    switch self {
    case .crash: .crash
    case .error: .error
    case .failed: .failed
    case .more: .more
    case .slower: .slower
    case .repeated: .repeated
    case .restarted: .restarted
    case .silentProcess, .silentFlow, .notFollowed: .silent
    }
  }

  /// What the share was before the problem: none of what is no share.
  public var before: Share {
    switch self {
    case .crash(let met), .error(let met), .failed(let met): met.before
    case .more(let rise): rise.before
    case .slower(let slowdown): slowdown.longerBefore
    case .repeated, .restarted, .silentProcess, .silentFlow, .notFollowed: Share(0, of: 0)
    }
  }

  /// These, over the share before that `held` had: one that comes back is measured against what was before the problem.
  public func over(_ held: ProblemFacts) -> ProblemFacts {
    guard held.before.of > 0 else { return self }
    func over(_ met: FirstMet) -> FirstMet {
      FirstMet(share: met.share, before: held.before, trace: met.trace)
    }
    switch self {
    case .crash(let met): return .crash(over(met))
    case .error(let met): return .error(over(met))
    case .failed(let met): return .failed(over(met))
    case .more(let rise): return .more(Rise(since: rise.since, before: held.before))
    case .slower, .repeated, .restarted, .silentProcess, .silentFlow, .notFollowed: return self
    }
  }

  /// The share that a rule opened the problem with, nil of one that counts what it finds.
  public var share: Share? {
    switch self {
    case .crash(let met), .error(let met), .failed(let met): met.share
    case .more(let rise): rise.since
    case .slower(let slowdown): slowdown.longer
    case .repeated, .restarted, .silentProcess, .silentFlow, .notFollowed: nil
    }
  }

  /// The trace in which a rule that finds one event met it.
  public var trace: String? {
    switch self {
    case .crash(let met), .error(let met), .failed(let met): met.trace
    case .more, .slower, .repeated, .restarted, .silentProcess, .silentFlow, .notFollowed: nil
    }
  }
}

public enum ProblemState: String, Equatable, Sendable, Codable, CaseIterable {
  case open
  /// Marked with the commit of its fix, of which too little is known yet.
  case fixed
  /// The fix holds; or, of a problem that nobody marked, another problem tells of its one event.
  case gone
  /// Nothing was met since the fix, in too few runs to tell.
  case quiet
  case dismissed

  /// Whether what the problem told of has ended, so that something that is met now is another thing.
  public var isOver: Bool {
    switch self {
    case .gone, .quiet: true
    case .open, .fixed, .dismissed: false
    }
  }
}

/// What somebody marked a problem with, and what it is measured against.
public enum ProblemMark: Equatable, Sendable, Codable {
  case fixed(Fix)
  case dismissed(Dismissal)

  public struct Fix: Equatable, Sendable, Codable {
    public var commit: CommitSHA
    public var at: Timestamp
    public init(commit: CommitSHA, at: Timestamp) {
      self.commit = commit
      self.at = at
    }
  }

  public struct Dismissal: Equatable, Sendable, Codable {
    public var reason: String
    public var at: Timestamp
    /// The share of the newest days in which anything ran, or the one that it was opened with where nothing did, or how often it was
    /// found in how many hours, as it was dismissed.
    public var rate: Share
    public init(reason: String, at: Timestamp, rate: Share) {
      self.reason = reason
      self.at = at
      self.rate = rate
    }
  }
}

/// A line of a problem's history.
public enum ProblemChange: Equatable, Sendable, Codable {
  case opened(ProblemFacts)
  /// Found by a rule that had not found it since it was opened last.
  case joined(ProblemFacts)
  case fixed(commit: CommitSHA)
  case dismissed(reason: String)
  case reopened
  case noted(String)
  case gone(FixMeasure)
  case quiet(FixMeasure)
  /// Opened again by what would open it, were it new: in a release that holds its fix, or at more than the rate it was dismissed at.
  case back(ProblemFacts)
  /// Of a dismissed one whose findings came more often.
  case moreOften(Share)
  /// The error of the end's trace came later than the rule waited for, and the problem is its group's from then on.
  case takenOver(from: Cause)
  /// The same where the group had a problem already, which tells of it.
  case toldBy(ProblemID)
}

/// What a fix is judged by: the shares in the releases that hold it, in those that had the problem, and before it; of a rule that
/// counts what it finds, how often in how many hours that vigil heard.
public struct FixMeasure: Equatable, Sendable, Codable {
  public var since: Share
  public var during: Share
  public var before: Share

  public init(since: Share, during: Share, before: Share) {
    self.since = since
    self.during = during
    self.before = before
  }

  public var told: FixTold { isFixed(since, during: during, before: before) }
}

/// The most problems that the calls with a project's app key open in a day (UTC). Whoever has a copy of the app can make up launches
/// and crashes of a live release. An app has a few new ones a day. What is past it stays in the counts, and is opened by a later
/// day's hourly look while it is met. A server's have no such bound, as its key is a secret. A guess, measured on no app.
public let maxNewAppProblemsPerDay = 50

/// How many days of counts a rise is asked of.
public let daysOfARise = 7

/// A problem as its row holds it.
public struct StoredProblem: Equatable, Sendable {
  public var id: ProblemID
  public var project: ProjectID
  public var cause: Cause
  public var service: ServiceID
  /// That of `facts`, in which it was opened last or, found then without a share, had one first; nil once that is gone.
  public var release: ReleaseID?
  public var title: SentText
  /// The rules that found it since then, the first of them the one that opened it.
  public var rules: [Rule]
  /// What opened it, or the first that had a share where that had none: what its mark is judged by.
  public var facts: ProblemFacts
  public var openedAt: Timestamp
  public var state: ProblemState
  public var stateSince: Timestamp
  public var mark: ProblemMark?
  /// How often a rule that counts what it finds did, from `foundFrom` on.
  public var found: Int
  public var foundFrom: Timestamp
  public var foundAt: Timestamp

  public init(
    id: ProblemID, project: ProjectID, cause: Cause, service: ServiceID, release: ReleaseID?,
    title: SentText, rules: [Rule], facts: ProblemFacts, openedAt: Timestamp, state: ProblemState,
    stateSince: Timestamp, mark: ProblemMark?, found: Int, foundFrom: Timestamp, foundAt: Timestamp
  ) {
    self.id = id
    self.project = project
    self.cause = cause
    self.service = service
    self.release = release
    self.title = title
    self.rules = rules
    self.facts = facts
    self.openedAt = openedAt
    self.state = state
    self.stateSince = stateSince
    self.mark = mark
    self.found = found
    self.foundFrom = foundFrom
    self.foundAt = foundAt
  }
}

/// A change of a problem as its log holds it.
public struct LoggedChange: Equatable, Sendable {
  public var at: Timestamp
  /// Nil of vigil's own.
  public var who: String?
  public var change: ProblemChange

  public init(at: Timestamp, who: String?, change: ProblemChange) {
    self.at = at
    self.who = who
    self.change = change
  }
}

/// What the rules could not tell of a project, which an answer says beside its problems, so that nothing is taken for good that was
/// not looked at.
public struct NotTold: Equatable, Sendable {
  /// A day of the project's apps, or of its servers, that was past one of its bounds.
  public struct Day: Equatable, Sendable {
    public var day: Int64
    public var sender: IngestKeyKind
    /// From when on no `ok` run was stored, by which it is known what followed a flow.
    public var problemsAloneSince: Timestamp?
    /// From when on nothing was stored, so that a flow that failed or refused a caller again and again was counted alone.
    public var countsAloneSince: Timestamp?
    /// From when on counts are under `otherRuns`, so that no share of these hours is asked.
    public var countsFullSince: Timestamp?
    /// From when on the apps opened no problem more.
    public var problemsFullSince: Timestamp?

    public init(
      day: Int64, sender: IngestKeyKind, problemsAloneSince: Timestamp?,
      countsAloneSince: Timestamp?,
      countsFullSince: Timestamp?, problemsFullSince: Timestamp?
    ) {
      self.day = day
      self.sender = sender
      self.problemsAloneSince = problemsAloneSince
      self.countsAloneSince = countsAloneSince
      self.countsFullSince = countsFullSince
      self.problemsFullSince = problemsFullSince
    }
  }
  public var days: [Day]
  /// The groups of crashes and errors that were met in the days of a rise and have no problem, as their release is not live or as
  /// the apps' day was full: `most` of them stands for as many or more.
  public var groupsWithNone: Int
  public static let most = 1_000

  public init(days: [Day], groupsWithNone: Int) {
    self.days = days
    self.groupsWithNone = groupsWithNone
  }
}
