public import Domain
import Store

/// When the door refused a server's call for a reason of vigil's own (its rate limit, no room, a failure), since the last look took it:
/// an actor, as the routes tell it and the minute's look asks. It holds one time for each project at the most, and one for the calls of
/// which the door did not know whose they were.
actor DoorRefusals {
  // lookup: the time of a project's refusals, found by its slug, and by nil that of the calls of which nobody knows the project
  private var refused: [String?: Absence] = [:]

  func refusedAServer(of project: String?, at now: Timestamp) {
    add(Absence(from: now, to: now), of: project)
  }

  func take() -> [ServersNotHeard] {
    defer { refused = [:] }
    return refused.map { ServersNotHeard(project: $0.key, time: $0.value) }
      .sorted { ($0.project ?? "") < ($1.project ?? "") }
  }

  /// Gives back what a look took that could not be stored.
  func giveBack(_ taken: [ServersNotHeard]) {
    for one in taken { add(one.time, of: one.project) }
  }

  private func add(_ time: Absence, of project: String?) {
    let held = refused[project] ?? time
    refused[project] = Absence(from: min(held.from, time.from), to: max(held.to, time.to))
  }
}

/// What a look came to, for the journal.
public struct Look: Equatable, Sendable {
  /// The runs of flows that the minute's looked at, or the shares and silences that the hour's asked of.
  public var asked = 0
  public var transactions = 0
  public var problems: [ProblemNews] = []
  /// The times in which vigil could not hear a server that this look was the first to know of.
  public var absences: [ServersNotHeard] = []
  /// The suspects that the hour's found and did not judge, as it held `maxSuspectsOfAService` that chance explains less.
  public var suspectsLeftOut = 0
  public var duration = Duration.zero
  /// The longest that one of its writes held the writer, its wait for it among it.
  public var longestTransaction = Duration.zero
}

/// A look that did not come to its end, by `error`. What it had written stands, and `came` tells of it.
public struct StoppedLook: Error {
  public var came: Look
  public var error: any Error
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

  /// Makes the look, and answers what it came to; one that is stopped throws that too.
  mutating func make(_ look: (inout LookUnderWay) async throws -> Void) async throws -> Look {
    do {
      try await look(&self)
    } catch {
      throw StoppedLook(came: timed(), error: error)
    }
    return timed()
  }

  private func timed() -> Look {
    var came = came
    came.duration = clock.now - began
    return came
  }

  /// Makes the pages of a look at the processes of `service`: each is judged beside the writer, and answers after which the next one goes on.
  mutating func processes(
    of service: StoredService, at now: Timestamp,
    _ page:
      @Sendable (ReadTx, _ passed: String?) throws -> (last: String?, lost: [LostProcess])
  ) async throws {
    var passed: String?
    repeat {
      try Task.checkCancellation()
      let (last, lost) = try await store.read { [passed] tx in try page(tx, passed) }
      if lost.isEmpty {
        wentOn()
      } else {
        came.problems += try await write { tx in
          try lost.compactMap { try tx.carryOut($0, of: service, at: now) }
        }
      }
      passed = last
    } while passed != nil
  }
}

/// The groups of a page of the hour's look, and the processes, the awaited runs, the marked problems and the rises of one.
private let groupsAPage = 200
private let judgedAPage = 100

extension Service {
  /// Takes that the door refused a call of a server of the project with the slug `project`, nil where it failed before it knew whose the
  /// call was: until the server's SDK has sent again, vigil could not hear that it lives or stopped.
  public func refusedAServer(of project: String?, at now: Timestamp) async {
    await refusals.refusedAServer(of: project, at: now)
  }

  /// Once a minute, and as vigil starts (`isTheFirst`): looks at the runs that came since the last look and at the processes
  /// that were replaced. `wentOn` is called after each transaction, as a look after a long stop may be long.
  public func lookEachMinute(now: Timestamp, isTheFirst: Bool, wentOn: @escaping () -> Void)
    async throws -> Look
  {
    var look = LookUnderWay(store: store, wentOn: wentOn)
    return try await look.make { look in
      try await makeTheMinutes(&look, now: now, isTheFirst: isTheFirst)
    }
  }

  private func makeTheMinutes(_ look: inout LookUnderWay, now: Timestamp, isTheFirst: Bool)
    async throws
  {
    let refused = await refusals.take()
    do {
      look.came.absences = try await look.write { tx in
        try tx.beginMinute(at: now, isTheFirst: isTheFirst, refused: refused)
      }
    } catch {
      await refusals.giveBack(refused)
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
      try await look.processes(of: service, at: now) { tx, passed in
        try tx.killedProcesses(of: service, after: passed, limit: judgedAPage, at: now)
      }
    }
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
    return try await look.make { look in try await makeTheHours(&look, now: now) }
  }

  private func makeTheHours(_ look: inout LookUnderWay, now: Timestamp) async throws {
    // a silence comes first, as it tells of what an app failed by
    for service in try await store.read({ tx in try tx.servers() }) {
      try Task.checkCancellation()
      try await look.processes(of: service, at: now) { tx, passed in
        try tx.silentProcesses(of: service, after: passed, limit: judgedAPage, at: now)
      }
      for flow in try await store.read({ tx in try tx.flowsWithALongestSilence(of: service.id) }) {
        try Task.checkCancellation()
        let silent = try await store.read { tx in try tx.silence(of: flow, of: service, at: now) }
        look.wentOn()
        guard let silent else { continue }
        look.came.problems += try await look.write { tx in
          try [tx.tell(of: silent, of: service, at: now)].compactMap(\.self)
        }
      }
    }
    try await lookForWhatDidNotFollow(&look, now: now)

    let (ofGroups, sharesOfGroups) = try await lookAtGroups(now: now, in: &look)
    for project in try await store.read({ tx in try tx.projects() }) {
      var suspects: [Suspect] = []
      // lookup: how many shares were asked of a service, found by the service
      var asking: [ServiceID: Int] = [:]
      let services = try await store.read { tx in try tx.services(project: project.id) }
      for service in services {
        var shares = sharesOfGroups[service.id] ?? 0
        var held = ofGroups[service.id] ?? HeldSuspects()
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
          held.add(asked.suspects)
          look.wentOn()
        }
        suspects += held.suspects
        look.came.suspectsLeftOut += held.leftOut
        asking[service.id] = shares
        look.came.asked += shares
      }
      let rose = suspects.filter { isARise($0.chance, asking: asking[$0.service.id] ?? 1) }
      let ofThemselves =
        rose.isEmpty
        ? []
        : try await store.read { tx in
          try ofTheirOwn(rose) { cause in
            try tx.problem(of: cause, in: project.id).map { !$0.state.isOver } ?? false
          }
        }
      var own: ArraySlice<Suspect> = []
      for suspect in ofThemselves {
        let asking = asking[suspect.service.id] ?? 1
        if let joins = try await store.read({ tx in
          try tx.asItJoins(suspect, asking: asking, at: now)
        }) {
          own.append(joins)
        }
        look.wentOn()
      }
      while !own.isEmpty {
        let page = own.prefix(judgedAPage)
        own = own.dropFirst(judgedAPage)
        look.came.problems += try await look.write { tx in
          try page.compactMap { suspect in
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
            let judgement = try await store.read { tx in
              try tx.judge(problem, asking: asking, at: now)
            }
            look.wentOn()
            guard let judgement else { continue }
            look.came.problems += try await look.write { tx in
              try [tx.carryOut(judgement, at: now)].compactMap(\.self)
            }
          }
          look.came.asked += page.count
          passed = last
        }
      }
    }
    try await look.write { tx in try tx.endHour(at: now) }
  }

  /// Judges the runs that another flow was to follow by now, beside the writer, and holds it a page at a time for what that came to: each
  /// is away then, or due later.
  private func lookForWhatDidNotFollow(_ look: inout LookUnderWay, now: Timestamp) async throws {
    while true {
      let due = try await store.read { tx in try tx.awaitedRuns(dueAt: now, limit: judgedAPage) }
      guard !due.isEmpty else { return }
      var judged: [(run: AwaitedRun, is: AwaitedRunIs)] = []
      for run in due {
        try Task.checkCancellation()
        judged.append((run, try await store.read { tx in try tx.judge(run, at: now) }))
        look.wentOn()
      }
      look.came.asked += judged.count
      look.came.problems += try await look.write { [judged] tx in
        try judged.compactMap { try tx.carryOut($0.is, of: $0.run, at: now) }
      }
    }
  }

  /// Opens the problems of the groups that have none yet or whose fix did not hold before its release was live, and answers the groups of a `warn` whose share rose.
  // lookup: those suspects, and how many shares of groups were asked, of a service, found by the service
  private func lookAtGroups(
    now: Timestamp, in look: inout LookUnderWay
  ) async throws -> (
    suspects: [ServiceID: HeldSuspects], shares: [ServiceID: Int]
  ) {
    // lookup: as of the answer
    var suspects: [ServiceID: HeldSuspects] = [:]
    // lookup: as of the answer
    var shares: [ServiceID: Int] = [:]
    var passed: GroupPlace?
    while true {
      try Task.checkCancellation()
      let page = try await store.read { [passed] tx in
        try tx.askOfGroups(after: passed, limit: groupsAPage, at: now)
      }
      look.wentOn()
      guard let last = page.last else { return (suspects, shares) }
      passed = last
      for suspect in page.suspects { suspects[suspect.service.id, default: .init()].add([suspect]) }
      shares.merge(page.shares, uniquingKeysWith: +)
      if !page.toOpen.isEmpty {
        let toOpen = page.toOpen
        look.came.problems += try await look.write { tx in
          var wholes = WholesReadOnce(at: now)
          return try toOpen.flatMap {
            try tx.met($0.group, in: $0.release, trace: nil, reading: &wholes)
          }
        }
      }
    }
  }
}
