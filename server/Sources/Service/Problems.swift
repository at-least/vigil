public import Domain
import Store

/// A mark that is not taken, worded once by whoever shows it.
public enum MarkRefusal: Error, Equatable, Sendable {
  case noProblem(ProblemID)
  /// The text is no commit's hash, nor its beginning of `leastOfAHash` digits or more.
  case notACommit(String)
  /// Commits of the service's releases begin with the text, and these are two of them.
  case twoCommits(String, CommitSHA, CommitSHA)
  /// No release of the service holds a commit that begins so: only a whole hash is taken before one does.
  case noSuchCommit(String)
  /// A dismissal says no reason, or a note no word.
  case noWords
  case isOpen(ProblemID)
  /// The problem changed while it was read how often it comes, and nothing was written: look at it as it is now, and dismiss it again.
  case changedMeanwhile(ProblemID)
}

/// The fewest digits of a commit's hash that are taken for one: git prints as many at the least.
public let leastOfAHash = 7

/// The most bytes of a reason or a note, which its writer is told of: some paragraphs. A guess.
public let maxNoteBytes = 4_000

extension Service {
  /// Marks a problem as fixed by a commit, whole or abbreviated: of a whole one no release may hold it yet, and it waits for one that
  /// does. Answers the commit.
  @discardableResult
  public func markFixed(_ id: ProblemID, by commit: String, who: String, now: Timestamp)
    async throws
    -> CommitSHA
  {
    try await store.write { tx in
      let problem = try held(id, in: tx)
      let whole = try whole(commit, of: problem.service, in: tx.read)
      try tx.markFixed(problem, by: whole, who: who, at: now)
      return whole
    }
  }

  private func whole(_ commit: String, of service: ServiceID, in tx: ReadTx) throws -> CommitSHA {
    if let whole = CommitSHA(sha: commit) { return whole }
    let prefix = commit.lowercased()
    guard prefix.utf8.count >= leastOfAHash,
      prefix.utf8.allSatisfy({ "0123456789abcdef".utf8.contains($0) })
    else { throw MarkRefusal.notACommit(beginning(of: commit, atMost: 80)) }
    let found = try tx.commits(beginningWith: prefix, of: service)
    guard let first = found.first else { throw MarkRefusal.noSuchCommit(prefix) }
    guard found.count == 1 else { throw MarkRefusal.twoCommits(prefix, first, found[1]) }
    return first
  }

  /// Says that a problem is none to mend, and why. It is opened again once it comes at `returnsAt` times the rate of now.
  public func dismiss(_ id: ProblemID, reason: String, who: String, now: Timestamp) async throws {
    let reason = try words(reason)
    let dismissal = try await store.read { tx in
      try tx.dismissal(of: id, reason: reason, who: who, at: now)
    }
    guard let dismissal else { throw MarkRefusal.noProblem(id) }
    let written = try await store.write { tx in try tx.carryOut([dismissal], at: now) }
    guard written.moved == 0 else { throw MarkRefusal.changedMeanwhile(id) }
  }

  /// Takes a mark back.
  public func reopen(_ id: ProblemID, who: String, now: Timestamp) async throws {
    try await store.write { tx in
      let problem = try held(id, in: tx)
      guard problem.state != .open else { throw MarkRefusal.isOpen(id) }
      try tx.reopen(problem, who: who, at: now)
    }
  }

  public func note(_ text: String, on id: ProblemID, who: String, now: Timestamp) async throws {
    let text = try words(text)
    try await store.write { tx in
      try tx.note(text, on: held(id, in: tx).id, who: who, at: now)
    }
  }

  private func words(_ text: String) throws -> String {
    guard text.contains(where: { !$0.isWhitespace }) else { throw MarkRefusal.noWords }
    return bounded(text, to: maxNoteBytes)
  }

  private func held(_ id: ProblemID, in tx: WriteTx) throws -> StoredProblem {
    guard let problem = try tx.read.problem(id) else { throw MarkRefusal.noProblem(id) }
    return problem
  }

  /// A problem with its newest changes, and what its fix is judged by: nil where there is no such one.
  public func problem(_ id: ProblemID, changes: Int, now: Timestamp) async throws -> (
    problem: StoredProblem, changes: [LoggedChange], fix: FixMeasure?
  )? {
    try await store.read { tx in
      guard let problem = try tx.problem(id) else { return nil }
      return (
        problem, try tx.changes(of: id, limit: changes),
        try tx.fixMeasure(of: problem, at: now)?.measure
      )
    }
  }

  /// The project's problems past `passed`, a page of them.
  public func problems(of project: ProjectID, after passed: ProblemID? = nil, limit: Int)
    async throws
    -> [StoredProblem]
  {
    try await store.read { tx in try tx.problems(of: project, after: passed, limit: limit) }
  }

  /// What no rule could tell of the project's last days, and how many groups wait for a problem.
  public func whatIsNotTold(of project: ProjectID, now: Timestamp) async throws -> NotTold {
    try await store.read { tx in try tx.whatIsNotTold(of: project, at: now) }
  }
}
