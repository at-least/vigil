public import Domain
import Store

/// When the door refused a server's call for a reason of vigil's own (its rate limit, no room, a failure), since the last look took it:
/// an actor, as the routes tell it and the minute's look asks.
actor DoorRefusals {
  private var refused: Absence?

  func refusedAServer(at now: Timestamp) {
    refused = Absence(from: min(refused?.from ?? now, now), to: max(refused?.to ?? now, now))
  }

  func take() -> Absence? {
    defer { refused = nil }
    return refused
  }

  /// Gives back what a look took that could not be stored.
  func giveBack(_ absence: Absence) {
    refused = Absence(
      from: min(refused?.from ?? absence.from, absence.from),
      to: max(refused?.to ?? absence.to, absence.to))
  }
}

/// What a look came to, for the journal.
public struct Look: Equatable, Sendable {
  /// The runs of flows that the minute's looked at, or the shares and silences that the hour's asked of.
  public var asked = 0
  public var transactions = 0
  public var problems: [ProblemNews] = []
  /// The times in which vigil could not hear a server that this look was the first to know of.
  public var absences: [Absence] = []
  public var duration = Duration.zero
  /// The longest that one of its writes held the writer, its wait for it among it.
  public var longestTransaction = Duration.zero
}

/// A look under way: the store that it asks, and what it came to so far.
private struct LookUnderWay {
  let store: Store
  /// Called after each step, so that whoever waits can tell a long look from a stuck one.
  let wentOn: () -> Void
  var came = Look()
  private let clock = ContinuousClock()
  private let began = ContinuousClock.now

  init(store: Store, wentOn: @escaping () -> Void) {
    self.store = store
    self.wentOn = wentOn
  }

  mutating func write<T: Sendable>(_ body: @Sendable (WriteTx) throws -> T) async throws -> T {
    let begun = clock.now
    let answer = try await store.write(body)
    came.transactions += 1
    came.longestTransaction = max(came.longestTransaction, clock.now - begun)
    wentOn()
    return answer
  }

  mutating func ended() -> Look {
    came.duration = clock.now - began
    return came
  }
}

/// The groups of a page of the hour's look, and the marked problems and awaited runs of a transaction of it.
private let groupsAPage = 200
private let judgedAPage = 100

extension Service {
  /// Takes that the door refused a server's call: until its SDK has sent again, vigil could not hear that it lives or stopped.
  public func refusedAServer(at now: Timestamp) async {
    await refusals.refusedAServer(at: now)
  }

  /// Once a minute, and as vigil starts (`isTheFirst`): looks at the runs that came since the last look and at the processes
  /// that were replaced. `wentOn` is called after each transaction, as a look after a long stop may be long.
  public func lookEachMinute(now: Timestamp, isTheFirst: Bool, wentOn: @escaping () -> Void) async throws -> Look
  {
    var look = LookUnderWay(store: store, wentOn: wentOn)
    let refused = await refusals.take()
    do {
      look.came.absences = try await look.write { tx in
        try tx.beginMinute(at: now, isTheFirst: isTheFirst, refused: refused)
      }
    } catch {
      if let refused { await refusals.giveBack(refused) }
      throw error
    }
    var isLast = false
    while !isLast {
      try Task.checkCancellation()
      let page = try await look.write { tx in try tx.lookAtRuns(at: now) }
      look.came.asked += page.flows
      look.came.problems += page.problems
      isLast = page.isLast
    }
    for service in try await store.read({ tx in try tx.servers() }) {
      guard try await store.read({ tx in try tx.hasUnheard(of: service.id, at: now) }) else {
        continue
      }
      let news = try await look.write { tx in try tx.lookForRestarts(of: service, at: now) }
      look.came.problems += news
    }
    return look.ended()
  }

  /// Whether the hour's look is due: an hour after the last one, which the database knows, so one that a stop left out is made as
  /// vigil starts.
  public func isTheHoursLookDue(at now: Timestamp) async throws -> Bool {
    let last = try await store.read { tx in try tx.looks()?.hourAt }
    return last.map { $0.adding(3_600_000_000) <= now || now < $0 } ?? true
  }

  /// Once an hour: asks of every name and group whether its share rose, of every process, flow and awaited run whether it is
  /// silent, and of what is marked whether that holds. It reads beside the writer, a name or a page of groups at a time, and holds the
  /// writer for what it found alone.
  public func lookEachHour(now: Timestamp, wentOn: @escaping () -> Void) async throws -> Look {
    var look = LookUnderWay(store: store, wentOn: wentOn)
    // a silence comes first, as it tells of what an app failed by
    for service in try await store.read({ tx in try tx.servers() }) {
      try Task.checkCancellation()
      look.came.problems += try await look.write { tx in
        try tx.lookForSilentProcesses(of: service, at: now) + tx.lookForSilentFlows(of: service, at: now)
      }
    }
    var judged = 0
    repeat {
      try Task.checkCancellation()
      let page = try await look.write { tx in try tx.lookForWhatDidNotFollow(at: now, limit: judgedAPage) }
      judged = page.judged
      look.came.asked += judged
      look.came.problems += page.problems
    } while judged == judgedAPage

    let (ofGroups, sharesOfGroups) = try await lookAtGroups(now: now, in: &look)
    for project in try await store.read({ tx in try tx.projects() }) {
      var suspects = ofGroups.filter { $0.service.project == project.id }
      // lookup: how many shares were asked of a service, found by the service
      var asking: [ServiceID: Int] = [:]
      let services = try await store.read { tx in try tx.services(project: project.id) }
      for service in services {
        var shares = sharesOfGroups[service.id] ?? 0
        let names = try await store.read { tx in try tx.namesAsked(of: service.id) }
        for name in names {
          try Task.checkCancellation()
          let asked = try await store.read { tx in
            let (releases, counted) = try tx.countedLately(of: service, at: now)
            // with one release there is none before
            guard releases.count > 1 else { return Asked() }
            return try tx.askOf(name, of: service, releases: releases, in: counted)
          }
          shares += asked.shares
          suspects += asked.suspects
          wentOn()
        }
        asking[service.id] = shares
        look.came.asked += shares
      }
      let rose = suspects.filter { isARise($0.chance, asking: asking[$0.service.id] ?? 1) }
      if !rose.isEmpty {
        look.came.problems += try await look.write { tx in
          try ofTheirOwn(rose) { cause in try tx.read.problem(of: cause, in: project.id) != nil }
            .compactMap { suspect in
              try tx.found(
                suspect.cause, by: suspect.facts.rule, title: suspect.title, of: suspect.service,
                in: suspect.release, at: now
              ) { suspect.facts }
            }
        }
      }
      for service in services {
        var passed: ProblemID?
        while true {
          let page = try await store.read { [passed] tx in
            try tx.markedProblems(of: service.id, after: passed, limit: judgedAPage)
          }
          guard let last = page.last else { break }
          for problem in page {
            try Task.checkCancellation()
            let asking = asking[service.id] ?? 1
            look.came.problems += try await look.write { tx in
              try [tx.judge(problem, asking: asking, at: now)].compactMap(\.self)
            }
          }
          look.came.asked += page.count
          passed = last
        }
      }
    }
    try await look.write { tx in try tx.endHour(at: now) }
    return look.ended()
  }

  /// Opens the problems of the groups that have none yet, and answers the groups of a `warn` whose share rose.
  // lookup: how many shares of groups were asked of a service, found by the service
  private func lookAtGroups(
    now: Timestamp, in look: inout LookUnderWay
  ) async throws -> (
    suspects: [Suspect],
    shares: [ServiceID: Int]
  ) {
    var suspects: [Suspect] = []
    // lookup: as of the answer
    var shares: [ServiceID: Int] = [:]
    var passed = GroupID(rawValue: 0)
    while true {
      try Task.checkCancellation()
      let page = try await store.read { [passed] tx in
        try tx.askOfGroups(after: passed, limit: groupsAPage, at: now)
      }
      look.wentOn()
      guard let last = page.last else { return (suspects, shares) }
      passed = last
      suspects += page.suspects
      shares.merge(page.shares, uniquingKeysWith: +)
      if !page.unopened.isEmpty {
        let unopened = page.unopened
        look.came.problems += try await look.write { tx in
          try unopened.flatMap { try tx.met($0.group, in: $0.release, trace: nil, at: now) }
        }
      }
    }
  }
}
