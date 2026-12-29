import Domain
import Foundation
import Testing

@testable import Ingest
@testable import Service
@testable import Store

private let noon = morning.adding(12 * anHour)

/// So many runs of a request that hold a flow each, of which some were refused with the word, by a caller each unless one is named,
/// or took so long.
private func orders(
  _ count: Int, refused: Int = 0, word: String = "soldOut", ms: Int64 = 20, slow: Int = 0,
  by caller: String? = nil, from trace: Int, at time: Timestamp
) -> [PlannedRun] {
  (0..<count).flatMap { number in
    let (outcome, word): (RunOutcome, String) = number < refused ? (.refused, word) : (.ok, "")
    let took = number >= count - slow ? ms * 4 : ms
    let who = caller ?? "browser:\(trace + number)"
    return [
      ran(
        "POST /orders", outcome, word, kind: .request, at: time, trace: trace + number,
        ms: took + 2, caller: who),
      ran(
        "order", outcome, word, at: time, trace: trace + number, span: 2, inside: 1, ms: took,
        caller: who),
    ]
  }
}

/// The problems after a first release with `before`, and then one with `since`.
private func problems(
  before: (Service) async throws -> Void, since: (Service) async throws -> Void
) async throws -> [StoredProblem] {
  try await withService { service, _, _ in
    try await before(service)
    try await service.lookFor(minutes: 1, after: noon)
    try await since(service)
    let now = try await service.lookFor(after: noon.adding(anHour))
    try await service.lookHourly(at: now)
    // the next look asks the same again
    try await service.lookHourly(at: now.adding(aMinute))
    return try await service.allProblems()
  }
}

private let second = ShopProcess(release: "c2", instance: "i2")

/// A share that rose since a release opens a problem of the end that ran innermost, with both shares; of a usual day's difference, and
/// of one caller who tried again and again, none.
@Test func aRefusalThatRoseSinceAReleaseOpensAProblem() async throws {
  func after(_ refused: Int, by caller: String? = nil) async throws -> [StoredProblem] {
    try await problems {
      try await $0.take(
        ShopProcess().sent(orders(700, refused: 35, from: 0, at: noon), stoppedAt: noon), at: noon)
    } since: {
      try await $0.take(
        second.sent(
          orders(200, refused: refused, by: caller, from: 1_000, at: noon.adding(anHour)),
          stoppedAt: noon.adding(anHour)),
        at: noon.adding(anHour))
    }
  }
  let rose = try await after(40)
  #expect(rose.map(Told.init) == [Told(.more, of: "order")])
  #expect(rose.first?.facts == .more(.init(since: Share(40, of: 200), before: Share(35, of: 700))))
  #expect(rose.first?.release == ReleaseID(rawValue: 2))
  #expect(try await after(14).map(Told.init) == [])
  #expect(try await after(40, by: "browser:a").map(Told.init) == [])
}

/// What became of the shop's servers around the last sign of the process on web-1, at noon.
private enum Served: CaseIterable {
  /// None sent any more, on whichever host.
  case none
  /// Another host's process started half an hour later.
  case anotherLater
  /// Another host's process started before noon, and went on.
  case anotherAllAlong
  /// The process that came in its place started ten seconds before its last sign, as in a deploy.
  case itsReplacement
  /// It sent again half an hour later itself.
  case itself
}

/// So many sends of the app's, by a caller each unless one is named, some of which failed, by each of the words as often as by the others.
private func sends(
  _ version: String, _ count: Int, failed: Int, by words: [String] = ["offline"],
  of caller: String? = nil, from trace: Int, at time: Timestamp
) -> PlannedBatch {
  phone(
    (0..<count).map {
      ran(
        "send", $0 < failed ? .failed : .ok, $0 < failed ? words[$0 % words.count] : "",
        kind: .work,
        at: time, trace: trace + $0, caller: caller ?? "device:\(trace + $0)")
    }, version: version)
}

/// What an app's work failed by while no process of the server sent is told of by that silence. Past its end, or where another process
/// served on, the app's own failures open a problem.
@Test(arguments: Served.allCases)
private func whatAnAppFailedByWhileTheServerWasSilentOpensNone(served: Served) async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    try await service.goLive("2", at: noon.adding(aMinute))
    try await service.lookFor(minutes: 1, after: noon.adding(-aMinute))
    try await service.take(sends("1", 700, failed: 35, from: 0, at: noon), at: noon)
    let other = ShopProcess(instance: "i2", host: "web-2")
    if served == .anotherAllAlong { try await service.take(other.sent(), at: noon) }
    try await service.take(ShopProcess().sent(), at: noon)
    let next = ShopProcess(
      release: "c2", instance: "i2", startedAt: noon.adding(-10 * aSecond))
    var now = noon
    for minute in 1...30 {
      now = noon.adding(Int64(minute) * aMinute)
      if minute % 5 == 1 {
        if served == .anotherAllAlong { try await service.take(other.sent(), at: now) }
        if served == .itsReplacement { try await service.take(next.sent(), at: now) }
      }
      try await service.lookFor(minutes: 1, after: now.adding(-aMinute))
    }
    // the hour's look finds the silence while it lasts
    try await service.lookHourly(at: now)
    if served == .anotherLater {
      let late = ShopProcess(instance: "i2", host: "web-2", startedAt: now)
      try await service.take(late.sent(), at: now)
    }
    if served == .itself { try await service.take(ShopProcess().sent(), at: now) }
    now = now.adding(aMinute)
    try await service.take(sends("2", 200, failed: 60, from: 1_000, at: now), at: now)
    now = try await service.lookFor(after: now)
    try await service.lookHourly(at: now)
    let ofTheServer = Told(served == .itsReplacement ? .restarted : .silent, of: "web-1")
    #expect(
      try await service.told() == [ofTheServer] + (served == .none ? [] : [Told(.more, of: "send")])
    )
  }
}

/// A process that started just before its last sign and sends again after hours ended its silence then, however much longer that batch was on
/// its way than the first: by the start that the batch gives, the process would have started after that sign, and the silence ended as it began.
@Test func aSilenceEndsAsTheProcessSendsAgainHoweverLateThatBatchPutsItsStart() async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    try await service.goLive("2", at: noon.adding(aMinute))
    try await service.lookFor(minutes: 1, after: noon.adding(-aMinute))
    try await service.take(sends("1", 700, failed: 35, from: 0, at: noon), at: noon)
    var process = ShopProcess(startedAt: noon.adding(-10_000))
    try await service.take(process.sent(), at: noon)
    var now = try await service.lookFor(minutes: 60, after: noon)
    try await service.lookHourly(at: now)
    try await service.take(sends("2", 200, failed: 60, from: 1_000, at: now), at: now)
    now = try await service.lookFor(minutes: 60, after: now)
    process.startedAt = process.startedAt.adding(18_000)
    try await service.take(process.sent(), at: now)
    try await service.lookHourly(at: now)
    #expect(try await service.told() == [Told(.silent, of: "web-1")])
  }
}

/// A host that falls silent again while its problem is open, or is dismissed, tells of what the app failed by meanwhile too, and of
/// the first time still.
@Test(arguments: [false, true])
func aSecondSilenceOfAHostTellsOfWhatAnAppFailedBy(isDismissed: Bool) async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    try await service.goLive("2", at: noon.adding(aMinute))
    try await service.lookFor(minutes: 1, after: noon.adding(-aMinute))
    try await service.take(sends("1", 700, failed: 35, from: 0, at: noon), at: noon)
    var now = noon
    for silence in 1...2 {
      try await service.take(
        ShopProcess(instance: "i\(silence)", startedAt: now).sent(), at: now)
      now = try await service.lookFor(minutes: 20, after: now)
      try await service.take(
        sends("2", 100, failed: 30, from: silence * 1_000, at: now), at: now)
      now = try await service.lookFor(after: now)
      try await service.lookHourly(at: now)
      let problems = try await service.allProblems()
      #expect(problems.map(\.title.rawValue) == ["web-1"])
      #expect(problems.first?.found == (isDismissed ? 1 : silence))
      if isDismissed, silence == 1 {
        try await service.dismiss(
          problems[0].id, reason: "it is moved by hand", who: "claude", now: now)
      }
      now = now.adding(aMinute)
    }
  }
}

/// Has the server on web-1 fall silent from noon on, with two versions of the app live, and the looks tell of it.
private func theServerFallsSilent(in service: Service) async throws {
  try await service.goLive("1", at: noon)
  try await service.goLive("2", at: noon.adding(aMinute))
  try await service.lookFor(minutes: 1, after: noon.adding(-aMinute))
  try await service.take(sends("1", 700, failed: 35, from: 0, at: noon), at: noon)
  try await service.take(ShopProcess().sent(), at: noon)
  try await service.lookHourly(at: try await service.lookFor(minutes: 20, after: noon))
  let told = try await service.told()
  try #require(told == [Told(.silent, of: "web-1")])
}

/// A silence tells of what an app failed by in its first day, however late the look is that asks: of a run a second before the day is over, and
/// not of one a second after it.
@Test(arguments: [-aSecond, aSecond], [aMinute, 5 * aDay])
func aSilenceTellsOfItsFirstDayAlone(pastTheDay: Int64, untilTheLook: Int64) async throws {
  try await withService { service, _, _ in
    try await theServerFallsSilent(in: service)
    let failed = noon.adding(aDay + pastTheDay)
    try await service.take(sends("2", 200, failed: 60, from: 1_000, at: failed), at: failed)
    try await service.lookHourly(
      at: try await service.lookFor(after: failed.adding(untilTheLook)))
    #expect(
      try await service.told() == [Told(.silent, of: "web-1")]
        + (pastTheDay < 0 ? [] : [Told(.more, of: "send")]))
  }
}

/// A server that never comes back hides no fault of the app's that began days later, whether its problem is open or dismissed.
@Test(arguments: [false, true])
func aServerThatNeverCameBackHidesNoLaterFaultOfTheApp(isDismissed: Bool) async throws {
  try await withService { service, _, _ in
    try await theServerFallsSilent(in: service)
    if isDismissed {
      let problems = try await service.allProblems()
      try await service.dismiss(
        problems[0].id, reason: "it was retired", who: "claude", now: noon.adding(anHour))
    }
    let now = noon.adding(3 * aDay)
    try await service.goLive("3", at: now)
    try await service.take(sends("3", 200, failed: 60, from: 1_000, at: now), at: now)
    try await service.lookHourly(at: try await service.lookFor(after: now))
    #expect(
      try await service.told() == [
        Told(.silent, state: isDismissed ? .dismissed : .open, of: "web-1"),
        Told(.more, of: "send"),
      ])
  }
}

/// A silence of two days that ended tells of its first day alone: what the app went on failing by on the second opens a problem for each of its
/// ends.
@Test(arguments: [["offline"], ["offline", "timeout", "noAnswer"]])
func aSilenceOfTwoDaysTellsOfTheFirst(words: [String]) async throws {
  try await withService { service, _, _ in
    try await theServerFallsSilent(in: service)
    let first = noon.adding(12 * anHour)
    try await service.take(
      sends("2", 100, failed: 30, by: words, from: 1_000, at: first), at: first)
    try await service.lookHourly(at: try await service.lookFor(after: first))
    #expect(try await service.told() == [Told(.silent, of: "web-1")])
    let second = noon.adding(36 * anHour)
    try await service.take(
      sends("2", 200, failed: 90, by: words, from: 2_000, at: second), at: second)
    let end = noon.adding(2 * aDay)
    try await service.take(ShopProcess().sent(), at: end)
    try await service.lookHourly(at: try await service.lookFor(after: end))
    let ofTheApp = words.map { _ in Told(.more, of: "send") }
    #expect(try await service.told() == [Told(.silent, of: "web-1")] + ofTheApp)
  }
}

/// Beside a server that never comes back a rise that goes on is told once half of it lies after the silence's first day.
@Test func aRiseThatGoesOnPastTheFirstDayOfASilenceIsTold() async throws {
  try await withService { service, _, _ in
    try await theServerFallsSilent(in: service)
    let ofTheServer = Told(.silent, of: "web-1")
    for (hours, failed, count, told) in [
      (Int64(12), 18, 50, [ofTheServer]), (36, 17, 50, [ofTheServer]),
      (37, 1, 1, [ofTheServer, Told(.more, of: "send")]),
    ] {
      let now = noon.adding(hours * anHour)
      try await service.take(
        sends("2", count, failed: failed, from: Int(hours) * 1_000, at: now), at: now)
      try await service.lookHourly(at: try await service.lookFor(after: now))
      #expect(try await service.told() == told)
    }
  }
}

/// What the app's sends failed by around the server's last sign, at noon.
private enum FailedMost: CaseIterable {
  /// While the server was silent; as ever once it was back.
  case inTheSilence
  /// Before it was silent, by a fault of the release's own.
  case before
  /// Before it was silent too, though one caller tried far more often while it was.
  case beforeByEachButOne
  /// Before it was silent too, though each of them tried again while it was.
  case beforeAndByTheSameAgain
}

/// A rise is told of by what made the most of it, and not by what its newest runs are of: a silence that most of its callers failed in tells of
/// it, and one that few did hides no fault.
@Test(arguments: FailedMost.allCases)
private func aRiseIsToldOfByWhatMadeTheMostOfIt(failed: FailedMost) async throws {
  try await withService { service, _, _ in
    try await theServerFallsSilent(in: service)
    let (before, silent) = (noon.adding(-10 * aMinute), noon.adding(10 * aMinute))
    var now = noon.adding(30 * aMinute)
    switch failed {
    case .inTheSilence:
      try await service.take(sends("2", 400, failed: 300, from: 1_000, at: silent), at: now)
      try await service.take(ShopProcess().sent(), at: now)
      now = noon.adding(2 * anHour)
      try await service.take(sends("2", 900, failed: 45, from: 2_000, at: now), at: now)
    case .before:
      try await service.take(sends("2", 400, failed: 300, from: 1_000, at: before), at: now)
      try await service.take(sends("2", 50, failed: 50, from: 2_000, at: silent), at: now)
    case .beforeByEachButOne:
      try await service.take(sends("2", 200, failed: 60, from: 1_000, at: before), at: now)
      try await service.take(
        sends("2", 100, failed: 100, of: "device:a", from: 2_000, at: silent), at: now)
    case .beforeAndByTheSameAgain:
      try await service.take(sends("2", 200, failed: 60, from: 1_000, at: before), at: now)
      try await service.take(sends("2", 60, failed: 60, from: 1_000, at: silent), at: now)
    }
    try await service.lookHourly(at: try await service.lookFor(after: now))
    #expect(
      try await service.told() == [Told(.silent, of: "web-1")]
        + (failed == .inTheSilence ? [] : [Told(.more, of: "send")]))
  }
}

/// A `warn`, which opens none by itself, does once more of the requests have it.
@Test func aWarnOpensAProblemOnceItRose() async throws {
  func warnings(_ count: Int, at time: Timestamp) -> [PlannedReport] {
    (0..<count).map { _ in logged("stock()", .warn, at: time) }
  }
  let rose = try await problems {
    try await $0.take(
      ShopProcess().sent(
        orders(700, from: 0, at: noon), errors: warnings(7, at: noon), stoppedAt: noon), at: noon)
  } since: {
    let now = noon.adding(anHour)
    try await $0.take(
      second.sent(orders(200, from: 1_000, at: now), errors: warnings(20, at: now), stoppedAt: now),
      at: now)
  }
  #expect(rose.map(Told.init) == [Told(.more, of: "Shop/Orders.swift stock(): stock()")])
}

/// A name that became slower opens a problem, and what held it none; one with few runs a day too, once it is slow in all of them.
@Test func aNameThatBecameSlowerOpensAProblem() async throws {
  func after(_ count: Int, slow: Int, before: Int = 700) async throws -> [StoredProblem] {
    try await problems {
      try await $0.take(
        ShopProcess().sent(orders(before, from: 0, at: noon), stoppedAt: noon), at: noon)
    } since: {
      let now = noon.adding(anHour)
      try await $0.take(
        second.sent(orders(count, slow: slow, from: 1_000, at: now), stoppedAt: now), at: now)
    }
  }
  let slower = try await after(200, slow: 100)
  #expect(slower.map(Told.init) == [Told(.slower, of: "order")])
  guard case .slower(let facts)? = slower.first?.facts else {
    Issue.record("wanted the first problem to be of a name that became slower: \(slower)")
    return
  }
  #expect(facts.longer == Share(100, of: 200))
  #expect(facts.longerBefore == Share(0, of: 700))
  #expect(durationBuckets[facts.p95Before] == 22_390)
  #expect(durationBuckets[facts.p95] == 89_130)
  #expect(try await after(200, slow: 4).map(Told.init) == [])
  #expect(try await after(10, slow: 10, before: 70).map(Told.init) == [Told(.slower, of: "order")])
}

/// The runs that took longer are said with each caller counted once a day, as the test of chance asked them: 100 of 200 by 50 callers, and 20
/// of 700 before by one.
@Test func aSlowerNameSaysItsLongerRunsWithEachCallerOnceADay() async throws {
  func runs(
    _ count: Int, slow: Int, by caller: (Int) -> String, from trace: Int, at time: Timestamp
  ) -> [PlannedRun] {
    (0..<count).map {
      ran("order", at: time, trace: trace + $0, ms: $0 < slow ? 80 : 20, caller: caller($0))
    }
  }
  let slower = try await problems {
    try await $0.take(
      ShopProcess().sent(
        runs(700, slow: 20, by: { $0 < 20 ? "browser:a" : "browser:\($0)" }, from: 0, at: noon),
        stoppedAt: noon), at: noon)
  } since: {
    let now = noon.adding(anHour)
    try await $0.take(
      second.sent(
        runs(200, slow: 100, by: { "browser:\($0 / 2)" }, from: 1_000, at: now), stoppedAt: now),
      at: now)
  }
  guard case .slower(let facts)? = slower.first?.facts else {
    Issue.record("wanted the first problem to be of a name that became slower: \(slower)")
    return
  }
  #expect(facts.longer == Share(50, of: 200))
  #expect(facts.longerBefore == Share(1, of: 700))
}

/// More fast runs than a look reads rows of a side of a rise.
private let moreThanASideReads = maxRowsOfASuspect / 2 + 100

/// So many runs of `order` that took four times as long as the fast ones beside them, a microsecond apart, the slow ones first or last.
private func timed(
  slow: Int, by caller: (Int) -> String, fast: Int, isTheSlowLast: Bool, from trace: Int,
  at time: Timestamp
) -> [PlannedRun] {
  (0..<slow + fast).map { number in
    let isSlow = isTheSlowLast ? number >= fast : number < slow
    let place = isTheSlowLast ? number - fast : number
    return ran(
      "order", at: time.adding(Int64(number)), trace: trace + number, ms: isSlow ? 80 : 20,
      caller: isSlow ? caller(place) : "browser:\(trace + number)")
  }
}

/// The slow runs of a name say whose they are, however many fast ones came before them or after: the 100 of one caller before are one
/// person's, beside which 25 by 15 callers since are more.
@Test(arguments: [false, true])
func theSlowRunsBeforeASlownessAreOfTheirCallersInEitherOrder(isTheSlowLast: Bool) async throws {
  let slower = try await problems {
    try await $0.take(
      ShopProcess().sent(
        timed(
          slow: 100, by: { _ in "browser:a" }, fast: moreThanASideReads,
          isTheSlowLast: isTheSlowLast, from: 0, at: noon), stoppedAt: noon), at: noon)
  } since: {
    let now = noon.adding(anHour)
    try await $0.take(
      second.sent(
        timed(
          slow: 25, by: { "browser:\($0 % 15)" }, fast: 175, isTheSlowLast: isTheSlowLast,
          from: 10_000, at: now), stoppedAt: now), at: now)
  }
  #expect(slower.map(Told.init) == [Told(.slower, of: "order")])
  guard case .slower(let facts)? = slower.first?.facts else { return }
  #expect(facts.longer == Share(15, of: 200))
  #expect(facts.longerBefore == Share(1, of: 100 + moreThanASideReads))
}

/// So are those since a release: 300 of one caller are no slowness of the name.
@Test(arguments: [false, true])
func theSlowRunsSinceAReleaseAreOfTheirCallersInEitherOrder(isTheSlowLast: Bool) async throws {
  let told = try await problems {
    try await $0.take(
      ShopProcess().sent(orders(700, from: 0, at: noon), stoppedAt: noon), at: noon)
  } since: {
    let now = noon.adding(anHour)
    try await $0.take(
      second.sent(
        timed(
          slow: 300, by: { _ in "browser:a" }, fast: moreThanASideReads,
          isTheSlowLast: isTheSlowLast, from: 10_000, at: now), stoppedAt: now), at: now)
  }.map(Told.init)
  #expect(told == [])
}

/// A side of a rise whose runs were counted and have no row, as the `ok` ones of a day that stores problems alone, says no caller of them. The other side is
/// then held against it by its runs too, and not by its callers.
@Test(arguments: [
  // 100 of 200 that no row is of, over one person's 34 of 700
  (isOfTheSideSince: true, slowSince: 100),
  // 40 of 200 by 20 callers, over 34 of 700 that no row is of
  (isOfTheSideSince: false, slowSince: 40),
])
func bothSidesOfARiseAreCountedAlike(isOfTheSideSince: Bool, slowSince: Int) async throws {
  try await withService { service, _, _ in
    let now = noon.adding(aDay)
    func withoutRows(at time: Timestamp) async throws {
      try await service.store.write { tx in try tx.storeProblemsAlone(of: theShop, at: time) }
    }
    if !isOfTheSideSince { try await withoutRows(at: noon) }
    let before = try await service.take(
      ShopProcess().sent(
        timed(
          slow: 34, by: { _ in "browser:a" }, fast: 666, isTheSlowLast: false,
          from: 0, at: noon), stoppedAt: noon), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    if isOfTheSideSince { try await withoutRows(at: now) }
    let since = try await service.take(
      second.sent(
        timed(
          slow: slowSince, by: { "browser:\($0 % 20)" }, fast: 200 - slowSince,
          isTheSlowLast: false, from: 10_000, at: now), stoppedAt: now), at: now)
    #expect((isOfTheSideSince ? since : before).runs == 0)
    #expect((isOfTheSideSince ? before : since).runs > 0)
    try await service.lookHourly(at: now)
    let shares = try await service.allProblems().map { problem -> [Share] in
      guard case .slower(let facts) = problem.facts else { return [] }
      return [facts.longer, facts.longerBefore]
    }
    #expect(shares == [[Share(slowSince, of: 200), Share(34, of: 700)]])
  }
}

/// So it is of refusals on a day that stores counts alone: 60 of 200 that no row is of, over one person's 35 of 700.
@Test func bothSidesOfARiseOfRefusalsAreCountedAlike() async throws {
  func orders(_ count: Int, refused: Int, from trace: Int, at time: Timestamp) -> [PlannedRun] {
    (0..<count).map {
      ran(
        "order", $0 < refused ? .refused : .ok, $0 < refused ? "soldOut" : "", at: time,
        trace: trace + $0, caller: "browser:a")
    }
  }
  try await withService { service, _, _ in
    let now = noon.adding(aDay)
    try await service.take(
      ShopProcess().sent(orders(700, refused: 35, from: 0, at: noon), stoppedAt: noon), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    try await service.store.write { tx in try tx.storeCountsAlone(of: theShop, at: now) }
    let since = try await service.take(
      second.sent(orders(200, refused: 60, from: 10_000, at: now), stoppedAt: now), at: now)
    #expect(since.runs == 0)
    try await service.lookHourly(at: now)
    #expect(
      try await service.allProblems().map(\.facts)
        == [.more(.init(since: Share(60, of: 200), before: Share(35, of: 700)))])
  }
}

/// A problem of what ran inside tells of what held it while it is open, marked fixed or dismissed; one that is over tells of nothing,
/// as what became slower now is another thing.
@Test(arguments: ProblemState.allCases)
func aProblemThatIsOverTellsNothingOfWhatHeldIt(state: ProblemState) async throws {
  let told = try await problems {
    try await $0.take(
      ShopProcess().sent(orders(700, from: 0, at: noon), stoppedAt: noon), at: noon)
    try await $0.store.write { tx in
      let server = try tx.ensureService(project: theShop, name: "shop-api").id
      let order = try tx.read.namesAsked(of: server).first { $0.name == "order" }
      try tx.rose(.slow(try #require(order).id), titled: "order", in: state)
    }
  } since: {
    let now = noon.adding(anHour)
    let slower = orders(200, from: 1_000, at: now).map {
      var run = $0
      if run.kind == .request { run.durationMicroseconds *= 5 }
      return run
    }
    try await $0.take(second.sent(slower, stoppedAt: now), at: now)
  }.map(Told.init)
  let tells = [.open, .fixed, .dismissed].contains(state)
  #expect(
    told == [Told(.more, state: state, of: "order")]
      + (tells ? [] : [Told(.slower, of: "POST /orders")]))
}

/// An error of an app in each trace of a server's refusals tells nothing of their rise.
@Test func anAppsErrorsTellNothingOfAServersRise() async throws {
  let told = try await problems {
    try await $0.goLive("1", at: noon)
    try await $0.take(
      ShopProcess().sent(orders(700, refused: 35, from: 0, at: noon), stoppedAt: noon), at: noon)
  } since: { service in
    let now = noon.adding(anHour)
    try await service.take(
      phone(crashes: (0..<40).map { logged("cart()", at: now, trace: 1_000 + $0) }), at: now)
    try await service.readAll(now: now)
    try await service.take(
      second.sent(orders(200, refused: 40, from: 1_000, at: now), stoppedAt: now), at: now)
  }.map(Told.init)
  #expect(
    told == [Told(.error, of: "Shop/Orders.swift cart(): cart()"), Told(.more, of: "order")])
}

/// So many runs of `order`, the first of them refused, each by the caller of its number.
private func asked(
  _ count: Int, refused: Int, by caller: (Int) -> String, from trace: Int, at time: Timestamp
) -> [PlannedRun] {
  (0..<count).map {
    ran(
      "order", $0 < refused ? .refused : .ok, $0 < refused ? "soldOut" : "",
      at: time.adding(Int64($0)), trace: trace + $0, caller: caller($0))
  }
}

/// How many refusals of one caller are more than a rule looks at.
private let ofOneCaller = maxRowsOfASuspect + 100

/// Whoever has a copy of the app makes up a version, whose refusals say nothing of how many callers those of a live one are of.
@Test func aMadeUpVersionHidesNoRiseOfALiveOne() async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let now = noon.adding(anHour)
    try await service.goLive("2", at: now)
    func sent(_ version: String, _ runs: [PlannedRun]) async throws {
      try await service.take(phone(runs, version: version), at: now)
    }
    try await sent(
      "1", asked(700, refused: 35, by: { "device:\($0)" }, from: 0, at: noon))
    try await sent("2", asked(200, refused: 60, by: { "device:\($0)" }, from: 1_000, at: now))
    try await sent(
      "made up",
      asked(
        ofOneCaller, refused: ofOneCaller, by: { _ in "device:a" }, from: 10_000,
        at: now.adding(aMinute)))
    try await service.lookHourly(at: now.adding(2 * aMinute))
    #expect(try await service.told() == [Told(.more, of: "order")])
  }
}

/// The hours that a share leaves out say nothing of its callers either.
@Test func theRowsOfAnHourThatIsNotWholeHideNoRise() async throws {
  try await withService { service, _, _ in
    try await service.take(
      ShopProcess().sent(
        asked(700, refused: 35, by: { "browser:\($0)" }, from: 0, at: noon), stoppedAt: noon),
      at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let now = noon.adding(anHour)
    try await service.take(
      second.sent(
        asked(200, refused: 60, by: { "browser:\($0)" }, from: 1_000, at: now), stoppedAt: now),
      at: now)
    let full = now.adding(anHour)
    try await service.store.write { tx in try tx.fillTheCounts(of: theShop, at: full) }
    try await service.take(
      second.sent(
        asked(
          ofOneCaller, refused: ofOneCaller, by: { _ in "browser:a" }, from: 10_000, at: full),
        stoppedAt: full), at: full)
    try await service.lookHourly(at: full.adding(aMinute))
    #expect(try await service.told() == [Told(.more, of: "order")])
  }
}

/// The callers of before are counted however many rows came since: 140 refusals of one caller among 700 are one person's, so the share
/// of now, whose callers were refused twice each, is far more.
@Test func theCallersOfBeforeAreCountedBesideManyRowsSince() async throws {
  let told = try await problems {
    try await $0.take(
      ShopProcess().sent(
        asked(
          700, refused: 140, by: { $0 < 140 ? "browser:a" : "browser:\($0)" }, from: 0, at: noon),
        stoppedAt: noon), at: noon)
  } since: {
    let now = noon.adding(anHour)
    try await $0.take(
      second.sent(
        asked(
          2 * ofOneCaller, refused: ofOneCaller, by: { "browser:\($0 / 2)" }, from: 1_000,
          at: now), stoppedAt: now), at: now)
  }.map(Told.init)
  #expect(told == [Told(.more, of: "order")])
}

/// The rises that a full day's counts and the names past their bounds make up are none: of such hours no share is asked, and it is
/// said which they are.
@Test func whatIsCountedUnderOtherNamesOpensNoProblem() async throws {
  func after(isFull: Bool, word: String, name: String? = nil) async throws -> (
    problems: [Told], notTold: NotTold
  ) {
    func made(_ count: Int, refused: Int, from trace: Int, at time: Timestamp) -> [PlannedRun] {
      orders(count, refused: refused, word: word, from: trace, at: time).map {
        var run = $0
        run.name = name ?? run.name
        return run
      }
    }
    return try await withService { service, _, _ in
      try await service.take(
        ShopProcess().sent(made(700, refused: 1, from: 0, at: noon), stoppedAt: noon), at: noon)
      try await service.lookFor(minutes: 1, after: noon)
      let now = noon.adding(anHour)
      try await service.take(
        second.sent(made(200, refused: 60, from: 1_000, at: now), stoppedAt: now), at: now)
      if isFull {
        try await service.store.write { tx in try tx.fillTheCounts(of: theShop, at: now) }
      }
      try await service.lookHourly(at: now)
      return (try await service.told(), try await service.whatIsNotTold(of: theShop, now: now))
    }
  }
  #expect(try await after(isFull: false, word: "soldOut").problems == [Told(.more, of: "order")])
  #expect(try await after(isFull: false, word: otherRuns).problems == [])
  #expect(try await after(isFull: false, word: "soldOut", name: otherRuns).problems == [])
  let full = try await after(isFull: true, word: "soldOut")
  #expect(full.problems == [])
  #expect(full.notTold.days.map(\.countsFullSince) == [noon.adding(anHour)])
}

/// A process that sent nothing for a quarter of an hour and never said that it stopped is told once, by a look that is made late too;
/// one that sends again and falls silent again is told again.
@Test func aSilentProcessOpensAProblemOnce() async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    try await service.take(
      ShopProcess().sent(rules: [rule("sweep", longestSilence: 1_800)]), at: noon)
    try await service.lookFor(minutes: 14, after: noon)
    try await service.lookHourly(at: noon.adding(14 * aMinute))
    #expect(try await service.told() == [])
    var now = try await service.lookFor(minutes: 200, after: noon.adding(14 * aMinute))
    for _ in 0..<2 {
      try await service.lookHourly(at: now)
      now = now.adding(aMinute)
    }
    // its flow is silent as it is, which is not said
    let first = try #require(try await service.allProblems().first)
    #expect(try await service.told() == [Told(.silent, of: "web-1")])
    #expect(first.facts == .silentProcess(.init(lastSign: noon)))
    #expect(first.found == 1)
    try await service.take(ShopProcess().sent(), at: now)
    now = try await service.lookFor(minutes: 20, after: now)
    try await service.lookHourly(at: now)
    #expect(try await service.allProblems().first?.found == 2)
  }
}

/// The hour's look goes through a service's processes by pages, each past the last, though those of a page stay as they are: one behind
/// so many that others came after is told, and so is each of more than a page.
@Test(arguments: [(replaced: 110, silent: 1), (replaced: 0, silent: 110)])
func theProcessesOfAServiceAreLookedAtByPages(replaced: Int, silent: Int) async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    let next = noon.adding(aMinute)
    for number in 0..<replaced {
      let host = "job-\(number)"
      try await service.take(ShopProcess(instance: "a\(number)", host: host).sent(), at: noon)
      try await service.take(
        ShopProcess(instance: "b\(number)", host: host, startedAt: next).sent(stoppedAt: next),
        at: next)
    }
    for number in 0..<silent {
      try await service.take(
        ShopProcess(instance: "z\(number)", host: "web-\(number)").sent(), at: noon)
    }
    // vigil heard it all, and no minute's look was made that tells of those that were replaced
    let now = noon.adding(20 * aMinute)
    for minute in 1...20 {
      try await service.store.write { tx in
        _ = try tx.beginMinute(
          at: noon.adding(Int64(minute) * aMinute), isTheFirst: false, refused: [])
      }
    }
    let look = try await service.lookHourly(at: now)
    #expect(look.problems.count == silent)
    let rules = try await service.told().map(\.rules)
    #expect(rules == Array(repeating: [.silent], count: silent))
  }
}

/// A flow that had no `ok` for longer than its rule bears, or never had one, is told once for each silence. The time in which vigil was
/// away is not of it, nor that in which no process lived.
@Test func aSilentFlowOpensAProblem() async throws {
  func after(_ hours: Int, away: Range<Int> = 0..<0, ok: Int?) async throws -> [StoredProblem] {
    try await withService { service, _, _ in
      try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
      for minute in stride(from: 0, through: hours * 60, by: 5) where !away.contains(minute) {
        let now = noon.adding(Int64(minute) * aMinute)
        let runs = ok == minute ? [ran("sweep", at: now, trace: 1)] : []
        try await service.take(
          ShopProcess().sent(runs, rules: [rule("sweep", longestSilence: 7_200)]), at: now)
        for later in 0..<5 {
          _ = try await service.lookEachMinute(
            now: now.adding(Int64(later) * aMinute), isTheFirst: false, wentOn: {})
        }
        if minute % 60 == 0 { try await service.lookHourly(at: now) }
      }
      return try await service.allProblems()
    }
  }
  #expect(try await after(1, ok: nil).isEmpty)
  let never = try await after(4, ok: nil)
  #expect(never.map(Told.init) == [Told(.silent, of: "sweep")])
  #expect(never.first?.found == 1)
  #expect(never.first?.facts == .silentFlow(.init(lastOK: nil, longestSeconds: 7_200)))
  #expect(try await after(3, ok: 120).isEmpty)
  #expect(
    try await after(5, ok: 120).map(\.facts) == [
      .silentFlow(.init(lastOK: noon.adding(2 * anHour), longestSeconds: 7_200))
    ])
  // three hours of which vigil was away for two
  #expect(try await after(3, away: 30..<150, ok: nil).isEmpty)
}

/// An order that was paid and that no shipment followed, by its subject, is told; not one that was followed, nor one with another
/// word, and not before its time or on a day that did not store what may have followed.
@Test func whatDidNotFollowOpensAProblem() async throws {
  let rules = [
    rule("pay", followedBy: [FollowRule(word: "card", flow: "ship", withinSeconds: 3_600)])
  ]
  func after(minutes: Int, isFull: Bool = false, followed: [String]) async throws -> [StoredProblem]
  {
    try await withService { service, _, _ in
      try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
      try await service.take(
        ShopProcess().sent(
          [
            ran("pay", .ok, "card", at: noon, trace: 1, subject: "a"),
            ran("pay", .ok, "card", at: noon, trace: 2, subject: "b"),
            ran("pay", .ok, "cash", at: noon, trace: 3, subject: "c"),
            // a shipment before it is another order's
            ran("ship", at: noon.adding(-aMinute), trace: 4, subject: "b"),
          ], rules: rules), at: noon)
      for minute in 1...minutes {
        let now = noon.adding(Int64(minute) * aMinute)
        if minute % 5 == 0 {
          let ships =
            minute == 30 ? followed.map { ran("ship", at: now, trace: 5, subject: $0) } : []
          try await service.take(ShopProcess().sent(ships), at: now)
        }
        _ = try await service.lookEachMinute(now: now, isTheFirst: false, wentOn: {})
      }
      let now = noon.adding(Int64(minutes) * aMinute)
      if isFull {
        try await service.store.write { tx in try tx.storeProblemsAlone(of: theShop, at: now) }
      }
      try await service.lookHourly(at: now)
      try await service.lookHourly(at: now.adding(aMinute))
      return try await service.allProblems()
    }
  }
  let one = try await after(minutes: 70, followed: ["a"])
  #expect(one.map(Told.init) == [Told(.silent, of: "pay")])
  #expect(
    one.map(\.facts) == [
      .notFollowed(.init(subject: SentText("b"), at: noon, withinSeconds: 3_600))
    ])
  #expect(try await after(minutes: 70, followed: ["a", "b"]).isEmpty)
  #expect(try await after(minutes: 55, followed: []).isEmpty)
  #expect(try await after(minutes: 70, followed: []).first?.found == 2)
  #expect(try await after(minutes: 70, isFull: true, followed: []).isEmpty)
}

/// An hour's look is due an hour after the last, which the database knows: one that a stop left out is made at once.
@Test func theHoursLookIsDueByWhatTheDatabaseKnows() async throws {
  try await withService { service, _, _ in
    #expect(try await service.isTheHoursLookDue(at: noon))
    try await service.lookFor(minutes: 1, after: noon)
    try await service.lookHourly(at: noon)
    #expect(try await !service.isTheHoursLookDue(at: noon.adding(59 * aMinute)))
    #expect(try await service.isTheHoursLookDue(at: noon.adding(anHour)))
  }
}

/// The time in which vigil was down is of no process's silence and of no follower's time: each begins to count again once vigil hears.
@Test func whileVigilWasDownNothingWasSilentAndNothingWasLate() async throws {
  func after(minutesBack: Int, sendsAgain: Bool) async throws -> [Told] {
    try await withService { service, _, _ in
      try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
      let rules = [
        rule("pay", followedBy: [FollowRule(word: nil, flow: "ship", withinSeconds: 1_800)])
      ]
      try await service.take(
        ShopProcess().sent([ran("pay", at: noon, trace: 1, subject: "a")], rules: rules), at: noon)
      try await service.lookFor(minutes: 1, after: noon)
      let back = noon.adding(2 * anHour)
      _ = try await service.lookEachMinute(now: back, isTheFirst: true, wentOn: {})
      try await service.lookHourly(at: back)
      #expect(try await service.told() == [])
      for minute in 1...minutesBack {
        let now = back.adding(Int64(minute) * aMinute)
        if sendsAgain, minute % 5 == 1 { try await service.take(ShopProcess().sent(), at: now) }
        _ = try await service.lookEachMinute(now: now, isTheFirst: false, wentOn: {})
      }
      try await service.lookHourly(at: back.adding(Int64(minutesBack) * aMinute))
      return try await service.told()
    }
  }
  #expect(try await after(minutesBack: 12, sendsAgain: false) == [])
  #expect(try await after(minutesBack: 20, sendsAgain: false) == [Told(.silent, of: "web-1")])
  #expect(try await after(minutesBack: 25, sendsAgain: true) == [])
  #expect(try await after(minutesBack: 40, sendsAgain: true) == [Told(.silent, of: "pay")])
}

/// More of a service's shares rose than a look holds: those are told that chance explains least, and the look says how many it left out.
@Test func ofTheManySharesThatRoseThoseAreToldThatChanceExplainsLeast() async throws {
  let leftOut = 5
  let rose = try await problems {
    try await $0.take(
      ShopProcess().sent(orders(700, from: 0, at: noon), stoppedAt: noon), at: noon)
  } since: { service in
    let now = noon.adding(anHour)
    try await service.take(
      second.sent(orders(600, from: 1_000, at: now), stoppedAt: now), at: now)
    try await service.store.write { tx in
      let server = try tx.ensureService(project: theShop, name: "shop-api").id
      let release = try tx.ensureRelease(service: server, version: "c2", build: "", at: now)
      let day = ArrivalDay(service: server, sender: .server, at: now)
      for number in 0..<maxSuspectsOfAService + leftOut {
        let group = try #require(
          try tx.group(
            fingerprint: "\(number)", title: "\(number)", outcome: .loggedError, isAWarning: true,
            release: release, on: day))
        _ = try tx.countEvents(30 + number, in: group, release: release, at: now, on: day)
      }
    }
    #expect(try await service.lookHourly(at: now).suspectsLeftOut == leftOut)
  }
  // lookup: whether a title is one of them
  let told = Set(rose.map(\.title.rawValue))
  #expect(told == Set((leftOut..<maxSuspectsOfAService + leftOut).map { "\($0)" }))
}

/// The look asks of silent flows beside the writer, however many have a rule: where it finds nothing, of them as of a service's
/// processes, it holds the writer for its own end alone.
@Test func flowsThatAreNotSilentHoldNoWriter() async throws {
  try await withService { service, _, _ in
    try await service.take(
      ShopProcess().sent(
        (0..<9).map { ran("sweep \($0)", at: noon, trace: $0) },
        rules: (0..<9).map { rule("sweep \($0)", longestSilence: 9_000) }), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let look = try await service.lookHourly(at: noon.adding(aMinute))
    #expect(look.problems == [])
    #expect(look.transactions == 1)
  }
}
