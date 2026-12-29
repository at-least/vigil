import Domain
import Foundation
import Testing

@testable import Ingest
@testable import Service
@testable import Store

private let noon = morning.adding(12 * anHour)

private func sha(_ digit: Character) -> String { String(repeating: digit, count: 40) }

/// A shop whose release c2 fails 11 of 100 orders with an error, whose problem `body` is given.
private func withAnError(
  _ body: (Service, _ problem: ProblemID, _ now: Timestamp) async throws -> Void
) async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    try await service.take(orders(700, failed: 0, in: "c1", from: 0, at: noon), at: noon)
    try await service.release("c2", commits: [sha("2"), sha("1")], at: noon.adding(aMinute))
    let now = noon.adding(anHour)
    try await service.take(orders(100, failed: 11, in: "c2", from: 1_000, at: now), at: now)
    let problems = try await service.allProblems()
    try #require(problems.map(Told.init) == [Told(.error, of: "Shop/Orders.swift pay(): pay()")])
    try await body(service, problems[0].id, now)
  }
}

private func orders(
  _ count: Int, failed: Int, in release: String, from trace: Int, at time: Timestamp
) -> PlannedBatch {
  ShopProcess(release: release, instance: release).sent(
    (0..<count).map {
      ran(
        "POST /orders", $0 < failed ? .failed : .ok, $0 < failed ? "500" : "", kind: .request,
        at: time, trace: trace + $0)
    }, errors: (0..<failed).map { logged("pay()", at: time, trace: trace + $0) }, stoppedAt: time)
}

/// So many runs of the flow `order` in a release, of which the first `refused` are refused with `soldOut`, each by `caller`.
private func flows(
  _ count: Int, _ refused: Int, in release: String, from trace: Int, at time: Timestamp,
  caller: String? = nil, rules: [PlannedRule] = []
) -> PlannedBatch {
  ShopProcess(release: release, instance: release).sent(
    (0..<count).map {
      ran(
        "order", $0 < refused ? .refused : .ok, $0 < refused ? "soldOut" : "", at: time,
        trace: trace + $0, caller: $0 < refused ? caller : nil)
    }, rules: rules, stoppedAt: time)
}

/// A shop in which 100 of 1,000 orders were refused in c1 and 120 of 400 in c2, whose problem `body` is given. It is marked fixed by
/// the commit 3, which c3 holds.
private func withAMendedRise(
  _ body: (Service, _ problem: ProblemID, _ now: Timestamp) async throws -> Void
) async throws {
  try await withService { service, _, _ in
    try await service.take(flows(1_000, 100, in: "c1", from: 0, at: noon), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let now = noon.adding(anHour)
    try await service.take(flows(400, 120, in: "c2", from: 2_000, at: now), at: now)
    try await service.lookHourly(at: now)
    let problems = try await service.allProblems()
    try #require(problems.map(Told.init) == [Told(.more, of: "order")])
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problems[0].id, by: sha("3"), who: "claude", now: now)
    try await body(service, problems[0].id, now)
  }
}

/// A fix counts the requests of the releases that hold its commit alone: it says how many would tell while they are too few, and is
/// gone once they do. The commit may be of no release yet, and be written short where one release holds it.
@Test func aFixThatHoldsIsGoneOnceEnoughRunsTell() async throws {
  try await withAnError { service, problem, now in
    try await service.markFixed(problem, by: sha("3"), who: "claude", now: now)
    func state() async throws -> (ProblemState, FixMeasure?) {
      let (problem, _, fix) = try #require(try await service.problem(problem, changes: 1, now: now))
      return (problem.state, fix)
    }
    // no release holds it, and an old one goes on failing
    try await service.take(orders(10, failed: 5, in: "c2", from: 2_000, at: now), at: now)
    try await service.lookHourly(at: now)
    #expect(try await state() == (.fixed, nil))
    try await service.release("c3", commits: [sha("4"), sha("3"), sha("2"), sha("1")], at: now)
    try await service.take(orders(20, failed: 0, in: "c3", from: 3_000, at: now), at: now)
    try await service.lookHourly(at: now)
    let measure = FixMeasure(
      since: Share(0, of: 20), during: Share(16, of: 110), before: Share(0, of: 700))
    #expect(try await state() == (.fixed, measure))
    #expect(measure.told == .tooFew(runsThatTell: 37))
    // a later one whose commits no longer list the fix, but the newest of one that does
    try await service.release("c5", commits: [sha("5"), sha("4")], at: now)
    try await service.take(orders(17, failed: 0, in: "c5", from: 4_000, at: now), at: now)
    let look = try await service.lookHourly(at: now)
    #expect(look.problems.map(\.what) == [.gone])
    #expect(try await state().0 == .gone)
    // what a release without it meets says nothing of it, and one that holds it opens the problem again
    try await service.take(orders(10, failed: 5, in: "c2", from: 5_000, at: now), at: now)
    #expect(try await state().0 == .gone)
    let back = try await service.take(
      orders(10, failed: 1, in: "c5", from: 6_000, at: now), at: now)
    #expect(back.problems.map(\.what) == [.back])
    let (opened, changes, fix) = try #require(
      try await service.problem(problem, changes: 9, now: now))
    #expect(opened.state == .open)
    #expect(opened.mark == nil)
    #expect(fix == nil)
    #expect(opened.facts.before == Share(0, of: 700))
    #expect(changes.count == 4)
  }
}

/// A server that nobody registers says its commit as its version.
@Test func aReleaseNamedByItsCommitHoldsTheFix() async throws {
  try await withAnError { service, problem, now in
    try await service.markFixed(problem, by: sha("3"), who: "claude", now: now)
    let back = try await service.take(
      orders(9, failed: 1, in: sha("3"), from: 3_000, at: now), at: now)
    #expect(back.problems.map(\.what) == [.back])
  }
}

/// A fix that leaves half of the events is met again, and is none.
@Test func afterAFixOneErrorIsEnoughToBringItBack() async throws {
  try await withAnError { service, problem, now in
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem, by: String(sha("3").prefix(9)), who: "claude", now: now)
    let stored = try await service.take(
      orders(100, failed: 5, in: "c3", from: 3_000, at: now), at: now)
    #expect(stored.problems.map(\.what) == [.back])
  }
}

/// A commit is taken whole, or short where one commit of the releases begins so.
@Test func aShortHashIsTakenWhereOneCommitBeginsSo() async throws {
  try await withAnError { service, problem, now in
    let (first, other) = ("abcdef1" + sha("0").dropFirst(7), "abcdef1" + sha("1").dropFirst(7))
    try await service.release("c3", commits: [first, other], at: now)
    func refusal(_ commit: String) async throws -> MarkRefusal? {
      do {
        try await service.markFixed(problem, by: commit, who: "claude", now: now)
        return nil
      } catch let refusal as MarkRefusal { return refusal }
    }
    #expect(
      try await refusal("ABCDEF1")
        == .twoCommits("abcdef1", CommitSHA(rawValue: first), CommitSHA(rawValue: other)))
    #expect(try await refusal("abcdef") == .notACommit("abcdef"))
    #expect(try await refusal("main") == .notACommit("main"))
    #expect(try await refusal("7777777") == .noSuchCommit("7777777"))
    #expect(try await refusal("abcdef10") == nil)
    let gone = ProblemID(rawValue: 99)
    await #expect(throws: MarkRefusal.noProblem(gone)) {
      try await service.markFixed(gone, by: first, who: "claude", now: now)
    }
  }
}

/// A share that rose is met in every release, so a single run says nothing of its fix: it is back as it is over the share before the
/// problem again, and gone as little is left of what it had risen by.
@Test(arguments: [
  (refused: 10, ends: ProblemState.gone), (refused: 18, ends: .fixed), (refused: 30, ends: .open),
])
func aRiseIsMendedOnceItsShareIsWhatItWas(refused: Int, ends: ProblemState) async throws {
  try await withService { service, _, _ in
    try await service.take(flows(1_000, 50, in: "c1", from: 0, at: noon), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let now = noon.adding(anHour)
    try await service.take(flows(400, 60, in: "c2", from: 2_000, at: now), at: now)
    try await service.lookHourly(at: now)
    let problem = try #require(try await service.allProblems().first)
    #expect(problem.facts == .more(.init(since: Share(60, of: 400), before: Share(50, of: 1_000))))
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: now)
    try await service.take(flows(200, refused, in: "c3", from: 3_000, at: now), at: now)
    try await service.lookHourly(at: now)
    let after = try #require(try await service.allProblems().first)
    #expect(after.state == ends)
    switch ends {
    case .open:
      #expect(after.facts == .more(.init(since: Share(30, of: 200), before: Share(50, of: 1_000))))
    case .fixed:
      // between the two the runs will tell, for as long as any of those that met it counts
      for (days, state) in [(30, ProblemState.fixed), (31, .quiet)] {
        try await service.lookHourly(at: now.adding(Int64(days) * aDay))
        #expect(try await service.allProblems().first?.state == state)
      }
    default: break
    }
  }
}

/// A share that was 10 in 100, rose to 30 and was mended to 1 may be 8 again: that is a rise since the mend, and still less than before
/// the problem.
@Test func aMendedRiseThatStaysUnderWhatItWasIsNotBack() async throws {
  try await withAMendedRise { service, _, now in
    try await service.take(flows(1_000, 10, in: "c3", from: 3_000, at: now), at: now)
    #expect(try await service.lookHourly(at: now).problems.map(\.what) == [.gone])
    // the releases before the fix are of no share by then
    let later = now.adding(8 * aDay)
    try await service.take(flows(1_000, 10, in: "c3", from: 5_000, at: later), at: later)
    try await service.release("c4", commits: [sha("4"), sha("3")], at: later)
    try await service.take(flows(1_000, 80, in: "c4", from: 7_000, at: later), at: later)
    let look = try await service.lookHourly(at: later)
    #expect(look.problems == [])
    #expect(try await service.allProblems().first?.state == .gone)
    let muchLater = later.adding(anHour)
    try await service.take(flows(1_000, 500, in: "c4", from: 9_000, at: muchLater), at: muchLater)
    #expect(try await service.lookHourly(at: muchLater).problems.map(\.what) == [.back])
  }
}

/// A release that holds the fix is held against the share before the problem with those after it, and not with the good ones before it: the
/// one that is worse brings the problem back, with its own share, and is named. So it is with a fifth of the runs of one that came first.
@Test func aBadReleaseAfterAGoodOneBringsAMendedRiseBack() async throws {
  try await withAMendedRise { service, _, now in
    try await service.take(flows(5_000, 50, in: "c3", from: 10_000, at: now), at: now)
    #expect(try await service.lookHourly(at: now).problems.map(\.what) == [.gone])
    let nextDay = now.adding(aDay)
    try await service.release("c4", commits: [sha("4"), sha("3")], at: nextDay)
    try await service.take(flows(500, 500, in: "c4", from: 20_000, at: nextDay), at: nextDay)
    #expect(try await service.lookHourly(at: nextDay).problems.map(\.what) == [.back])
    let back = try #require(try await service.allProblems().first)
    #expect(
      back.facts == .more(.init(since: Share(500, of: 500), before: Share(100, of: 1_000))))
    #expect(try await service.version(of: back) == "c4")
  }
}

/// The share before a problem is of the runs that there were, and may be low by chance. A release that is over that one, and not over what those
/// with the fix before it showed the share to be, is as they are: with none of these it would be a rise.
@Test(arguments: [
  (isAfterOthers: true, comes: [ProblemNews.What]()), (isAfterOthers: false, comes: [.back]),
])
func aReleaseLikeThoseBeforeItIsNotBack(isAfterOthers: Bool, comes: [ProblemNews.What])
  async throws
{
  try await withAMendedRise { service, _, now in
    if isAfterOthers {
      try await service.take(flows(5_000, 650, in: "c3", from: 10_000, at: now), at: now)
      try await service.lookHourly(at: now)
    }
    let nextDay = now.adding(aDay)
    try await service.release("c4", commits: [sha("4"), sha("3")], at: nextDay)
    try await service.take(flows(500, 85, in: "c4", from: 20_000, at: nextDay), at: nextDay)
    #expect(try await service.lookHourly(at: nextDay).problems.map(\.what) == comes)
  }
}

/// So of a slow name: the p95 is that of the release from which on it is slow again, however many runs of a good one came before it.
@Test func aSlowReleaseAfterAGoodOneBringsAMendedSlownessBack() async throws {
  func sent(_ count: Int, ms: Int64, in release: String, from trace: Int, at time: Timestamp)
    -> PlannedBatch
  {
    ShopProcess(release: release, instance: release).sent(
      (0..<count).map { ran("order", at: time, trace: trace + $0, ms: ms) }, stoppedAt: time)
  }
  try await withService { service, _, _ in
    try await service.take(sent(700, ms: 20, in: "c1", from: 0, at: noon), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let now = noon.adding(anHour)
    try await service.take(sent(200, ms: 80, in: "c2", from: 1_000, at: now), at: now)
    try await service.lookHourly(at: now)
    let problem = try #require(try await service.allProblems().first)
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: now)
    for part in 0..<2 {
      try await service.take(
        sent(5_000, ms: 20, in: "c3", from: 10_000 + part * 5_000, at: now), at: now)
    }
    #expect(try await service.lookHourly(at: now).problems.map(\.what) == [.gone])
    let nextDay = now.adding(aDay)
    try await service.release("c4", commits: [sha("4"), sha("3")], at: nextDay)
    try await service.take(sent(500, ms: 10_000, in: "c4", from: 30_000, at: nextDay), at: nextDay)
    #expect(try await service.lookHourly(at: nextDay).problems.map(\.what) == [.back])
    let problems = try await service.allProblems()
    guard case .slower(let again)? = problems.first?.facts else {
      Issue.record("wanted the first problem to be of a name that is slower: \(problems)")
      return
    }
    #expect(again.longer == Share(500, of: 500))
    #expect(durationBuckets[again.p95] >= 10_000_000)
  }
}

/// What the first release with a fix was, before a later one with it.
private enum EarlierRelease: CaseIterable {
  case good, manyByOneCaller, aLittleWorse, ofFewRuns
}

/// So many runs of the flow `order`, of which the ones that a problem would count are `bad`, each by `caller`, spread among the others:
/// refused where `ms` is nil, and else so long, while the others take 20 ms.
private struct Orders {
  var count: Int
  var bad: Int
  var ms: Int64?
  var caller: String?

  func sent(in release: String, from trace: Int, at time: Timestamp) -> [PlannedBatch] {
    stride(from: 0, to: count, by: 5_000).map { start in
      ShopProcess(release: release, instance: "\(release) \(start)").sent(
        (start..<min(start + 5_000, count)).map { number in
          let isBad = number * bad / count != (number + 1) * bad / count
          return ran(
            "order", isBad && ms == nil ? .refused : .ok, isBad && ms == nil ? "soldOut" : "",
            at: time, trace: trace + number, ms: isBad ? ms ?? 20 : 20,
            caller: isBad ? caller : nil)
        }, stoppedAt: time)
    }
  }
}

/// No earlier release with the fix hides a later bad one: neither the many runs of its one caller, nor that it was a little worse than what was
/// before the problem. A later one that is as good as the earlier one is not back.
@Test(
  arguments: [Rule.more, .slower].flatMap { rule in
    EarlierRelease.allCases.flatMap { earlier in [false, true].map { (rule, earlier, $0) } }
  })
private func aBadReleaseIsBackWhateverCameBeforeIt(
  rule: Rule, earlier: EarlierRelease, isBad: Bool
) async throws {
  let isSlow = rule == .slower
  let first: Orders
  let asGood: Orders
  switch earlier {
  case .good:
    first = Orders(count: 5_000, bad: 50, ms: isSlow ? 80 : nil)
    asGood = Orders(count: 1_000, bad: 10, ms: first.ms)
  case .manyByOneCaller:
    first = Orders(count: 5_000, bad: 2_000, ms: isSlow ? 80 : nil, caller: "user:1")
    asGood = Orders(count: 1_000, bad: 400, ms: first.ms, caller: "user:2")
  case .aLittleWorse:
    first = Orders(count: 10_000, bad: isSlow ? 2_000 : 1_300, ms: isSlow ? 25 : nil)
    asGood = Orders(count: 500, bad: first.bad / 20, ms: first.ms)
  case .ofFewRuns:
    first = Orders(count: 200, bad: isSlow ? 40 : 26, ms: isSlow ? 25 : nil)
    asGood = Orders(count: 500, bad: isSlow ? 100 : 65, ms: first.ms)
  }
  let bad =
    isSlow
    ? Orders(count: 500, bad: 100, ms: 10_000) : Orders(count: 1_000, bad: 300)
  try await withService { service, _, _ in
    func take(_ orders: Orders, in release: String, from trace: Int, at time: Timestamp)
      async throws
    {
      for batch in orders.sent(in: release, from: trace, at: time) {
        try await service.take(batch, at: time)
      }
    }
    try await take(
      isSlow ? Orders(count: 700, bad: 0, ms: 80) : Orders(count: 1_000, bad: 100), in: "c1",
      from: 0, at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let now = noon.adding(anHour)
    try await take(
      isSlow ? Orders(count: 200, bad: 200, ms: 80) : Orders(count: 400, bad: 120), in: "c2",
      from: 2_000, at: now)
    try await service.lookHourly(at: now)
    let problem = try #require(try await service.allProblems().first)
    try #require(Told(problem) == Told(rule, of: "order"))
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: now)
    try await take(first, in: "c3", from: 10_000, at: now)
    #expect(try await !service.lookHourly(at: now).problems.map(\.what).contains(.back))
    let nextDay = now.adding(aDay)
    try await service.release("c4", commits: [sha("4"), sha("3")], at: nextDay)
    try await take(isBad ? bad : asGood, in: "c4", from: 30_000, at: nextDay)
    let look = try await service.lookHourly(at: nextDay)
    #expect(look.problems.map(\.what).contains(.back) == isBad)
    let after = try #require(try await service.allProblems().first)
    #expect((after.state == .open) == isBad)
    // few runs are taken with the share before the problem, and the rise may be since them as well
    if isBad, earlier != .ofFewRuns { #expect(try await service.version(of: after) == "c4") }
  }
}

/// One that became slow again after its fix says how slow it is now, in the releases that hold the fix.
@Test func aSlowNameThatIsBackSaysHowSlowItIsNow() async throws {
  func sent(_ count: Int, ms: Int64, in release: String, from trace: Int, at time: Timestamp)
    -> PlannedBatch
  {
    ShopProcess(release: release, instance: release).sent(
      (0..<count).map { ran("order", at: time, trace: trace + $0, ms: ms) }, stoppedAt: time)
  }
  try await withService { service, _, _ in
    try await service.take(sent(700, ms: 20, in: "c1", from: 0, at: noon), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let now = noon.adding(anHour)
    try await service.take(sent(200, ms: 80, in: "c2", from: 1_000, at: now), at: now)
    try await service.lookHourly(at: now)
    let problem = try #require(try await service.allProblems().first)
    guard case .slower(let first) = problem.facts else {
      Issue.record("wanted a problem of a name that became slower: \(problem)")
      return
    }
    #expect(durationBuckets[first.p95] == 89_130)
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: now)
    try await service.take(sent(200, ms: 800, in: "c3", from: 2_000, at: now), at: now)
    let look = try await service.lookHourly(at: now)
    #expect(look.problems.map(\.what) == [.back])
    let problems = try await service.allProblems()
    guard case .slower(let again)? = problems.first?.facts else {
      Issue.record("wanted the first problem to be of a name that became slower again: \(problems)")
      return
    }
    #expect(durationBuckets[again.p95] == 891_300)
    #expect(again.p95Before == first.p95Before)
  }
}

/// With too few runs for a month nobody knows, and it is said so.
@Test func aFixThatTooFewRunsTellOfIsQuietAfterAMonth() async throws {
  try await withAnError { service, problem, now in
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem, by: sha("3"), who: "claude", now: now)
    var day = now
    for _ in 0..<30 {
      #expect(try await service.allProblems().first?.state == .fixed)
      day = day.adding(aDay)
      try await service.take(orders(1, failed: 0, in: "c3", from: 3_000, at: day), at: day)
      try await service.lookHourly(at: day)
    }
    #expect(try await service.allProblems().first?.state == .quiet)
  }
}

/// A dismissed one says nothing at the rate it was dismissed at, and is opened again at twice that.
@Test func aDismissedProblemReturnsAtTwiceItsRate() async throws {
  try await withAnError { service, problem, now in
    try await service.dismiss(problem, reason: "the bank's test card", who: "claude", now: now)
    let next = now.adding(anHour)
    try await service.take(orders(200, failed: 5, in: "c2", from: 2_000, at: next), at: next)
    try await service.lookHourly(at: next)
    #expect(try await service.allProblems().first?.state == .dismissed)
    try await service.take(orders(200, failed: 60, in: "c2", from: 3_000, at: next), at: next)
    let look = try await service.lookHourly(at: next.adding(aMinute))
    #expect(look.problems.map(\.what) == [.moreOften])
    #expect(try await service.allProblems().first?.state == .open)
  }
}

/// 13 in 100 where 8 were met when it was dismissed is what was dismissed, however many runs show that it is no chance.
@Test func aDismissedProblemThatComesALittleMoreOftenStaysDismissed() async throws {
  try await withAnError { service, problem, now in
    try await service.take(orders(1_900, failed: 209, in: "c2", from: 2_000, at: now), at: now)
    try await service.dismiss(problem, reason: "the bank's test card", who: "claude", now: now)
    let next = now.adding(anHour)
    try await service.take(orders(2_000, failed: 260, in: "c2", from: 4_000, at: next), at: next)
    #expect(try await service.lookHourly(at: next).problems == [])
    #expect(try await service.allProblems().first?.state == .dismissed)
  }
}

/// A shop whose process on web-1 was killed six times in two days, a problem that `body` is given, marked fixed by the commit 3 that a
/// release holds from `mended` on. Another process lived from so many days before the first until then, or none for any time where
/// that is nil, and vigil heard them all; `steady` is the one of that release that came in its place.
private func withAFixOfRestarts(
  besideOneOfDaysBefore days: Int64? = 20,
  _ body: (Service, _ problem: ProblemID, _ steady: ShopProcess, _ mended: Timestamp) async throws
    -> Void
) async throws {
  try await withService { service, _, _ in
    for time in 0..<6 {
      let killed = noon.adding(Int64(time) * 8 * anHour)
      try await service.hear(until: killed.adding(-3 * aMinute))
      try await service.kill(time, in: "c1", at: killed)
    }
    let problem = try #require(try await service.allProblems().first)
    try #require(Told(problem) == Told(.restarted, of: "web-1"))
    try #require(problem.found == 6)
    let mended = noon.adding(41 * anHour)
    try await service.hear(until: mended)
    if let days {
      let before = ShopProcess(
        instance: "before", host: "web-2", startedAt: noon.adding(-days * aDay))
      try await service.take(before.sent(stoppedAt: mended), at: mended)
    }
    try await service.release(sha("3"), commits: [sha("3")], at: mended)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: mended)
    let steady = ShopProcess(
      release: sha("3"), instance: "steady", host: "web-2", startedAt: mended)
    try await body(service, problem.id, steady, mended)
  }
}

extension Service {
  /// The version of the release that a problem is of.
  fileprivate func version(of problem: StoredProblem) async throws -> String? {
    let release = try #require(problem.release)
    let rows = try await store.storedRows("releases", ["id", "version"], by: "id")
    return rows.first { $0[0] == "INTEGER \(release.rawValue)" }.map { String($0[1].dropFirst(5)) }
  }

  /// Has vigil make its minute's looks until `now`, as far as they say that it heard its servers, from the last one on.
  fileprivate func hear(until now: Timestamp) async throws {
    try await store.write { tx in
      var next = try tx.read.looks()?.minuteAt.adding(awayAfter) ?? now
      while next < now {
        _ = try tx.beginMinute(at: next, isTheFirst: false, refused: [])
        next = next.adding(awayAfter)
      }
      _ = try tx.beginMinute(at: now, isTheFirst: false, refused: [])
    }
  }

  /// Has a process on web-1 fall silent at `time`, and another one come in its place.
  fileprivate func kill(_ number: Int, in release: String, at time: Timestamp) async throws {
    try await take(
      ShopProcess(release: release, instance: "killed \(number)", startedAt: time).sent(), at: time)
    let next = time.adding(aMinute)
    try await take(
      ShopProcess(release: release, instance: "next \(number)", startedAt: next).sent(
        stoppedAt: next),
      at: next)
    try await lookFor(minutes: 8, after: time)
  }
}

/// What is told by a caller, a process or a silence has no share: a fix of it holds once none was found for so many hours that it
/// would have been. The hours of the problem are those in which vigil heard a living process, and one at the least: six in 208 hours are as
/// unlikely as one in a hundred to be none in 241, six in 41 hours to be none in 48, and six in one to be none in two.
@Test(arguments: [(besideOneOfDaysBefore: 20, gone: 241), (0, 48), (nil, 2)] as [(Int64?, Int)])
func aFixOfWhatIsFoundNowAndThenIsJudgedByTheHours(days: Int64?, gone: Int) async throws {
  try await withAFixOfRestarts(besideOneOfDaysBefore: days) { service, _, steady, mended in
    for (hours, state) in [(gone - 1, ProblemState.fixed), (gone, .gone)] {
      let now = mended.adding(Int64(hours) * anHour)
      try await service.hear(until: now)
      try await service.take(steady.sent(), at: now)
      try await service.lookHourly(at: now)
      #expect(try await service.allProblems().first?.state == state)
    }
    let late = mended.adding(29 * aDay)
    try await service.hear(until: late.adding(-3 * aMinute))
    try await service.kill(20, in: sha("3"), at: late)
    #expect(try await service.allProblems().first?.state == .open)
  }
}

/// So is the rate of one that is dismissed: it says nothing as it comes as often, and is back as it comes at twice that rate.
@Test(
  arguments: [
    (besideOneOfDaysBefore: 20, rate: Share(6, of: 208)), (0, Share(6, of: 41)),
    (nil, Share(6, of: 1)),
  ] as [(Int64?, Share)])
func aDismissedProblemOfWhatIsFoundNowAndThenReturnsAtTwiceItsRate(days: Int64?, rate: Share)
  async throws
{
  try await withAFixOfRestarts(besideOneOfDaysBefore: days) { service, problem, steady, mended in
    try await service.dismiss(problem, reason: "the host's", who: "claude", now: mended)
    let mark = try await service.allProblems().first?.mark
    guard case .dismissed(let dismissal)? = mark else {
      Issue.record("wanted the problem to be dismissed, and its mark is \(mark as Any)")
      return
    }
    #expect(dismissal.rate == rate)
    var now = mended
    func isKilled(_ times: Range<Int>, each spacing: Int64) async throws -> [ProblemNews.What] {
      for time in times {
        now = now.adding(spacing)
        try await service.hear(until: now.adding(-3 * aMinute))
        try await service.kill(time, in: sha("3"), at: now)
      }
      now = now.adding(10 * aMinute)
      try await service.hear(until: now)
      if days != nil { try await service.take(steady.sent(), at: now) }
      return try await service.lookHourly(at: now).problems.map(\.what)
    }
    #expect(try await isKilled(10..<12, each: 20 * anHour) == [])
    #expect(try await service.allProblems().first?.state == .dismissed)
    #expect(try await isKilled(20..<80, each: 12 * aMinute) == [.moreOften])
    #expect(try await service.allProblems().first?.state == .open)
  }
}

/// A fix may be live before the hour's look finds what it is to mend. A flow that has no `ok` for its time since then is back; one that
/// had one is not, and neither is one whose silence was dismissed, or that nobody marked: each silence of these is found once.
@Test(arguments: [
  (marked: ProblemState.fixed, runs: false, ends: ProblemState.open, found: 1, changes: 3),
  (.fixed, true, .fixed, 1, 2), (.dismissed, false, .dismissed, 0, 2), (.open, false, .open, 1, 1),
])
func aSilentFlowWhoseFixWasLiveBeforeItsProblemIsBack(
  marked: ProblemState, runs: Bool, ends: ProblemState, found: Int, changes: Int
) async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    var problem: ProblemID?
    for minute in stride(from: 0, through: 6 * 60, by: 5) {
      let now = noon.adding(Int64(minute) * aMinute)
      // the fix goes live after 130 minutes, and the look after 180 opens the problem
      if minute == 130 { try await service.release(sha("3"), commits: [sha("3")], at: now) }
      let isOK = minute == 0 || runs && minute == 240
      let process =
        minute < 130
        ? ShopProcess()
        : ShopProcess(release: sha("3"), instance: "i3", startedAt: noon.adding(130 * aMinute))
      try await service.take(
        process.sent(
          isOK ? [ran("sweep", at: now, trace: minute)] : [],
          rules: [rule("sweep", longestSilence: 9_000)],
          stoppedAt: minute == 125 ? now : nil), at: now)
      try await service.hear(until: now)
      if minute % 60 == 0 { try await service.lookHourly(at: now) }
      if minute == 185 {
        let opened = try #require(try await service.allProblems().first)
        #expect(Told(opened) == Told(.silent, of: "sweep"))
        problem = opened.id
        if marked == .fixed {
          try await service.markFixed(opened.id, by: sha("3"), who: "claude", now: now)
        }
        if marked == .dismissed {
          try await service.dismiss(opened.id, reason: "by hand now", who: "claude", now: now)
        }
      }
      // 150 minutes since the fix was live are over after 280
      if minute == 240 {
        #expect(try await service.allProblems().first?.state == marked)
      }
    }
    let told = try #require(problem)
    let (held, log, _) = try #require(
      try await service.problem(told, changes: 9, now: noon.adding(6 * anHour)))
    #expect(held.state == ends)
    #expect(held.found == found)
    #expect(log.count == changes)
  }
}

/// Hours in which nobody could have been killed, or vigil would not have known, say nothing of a fix.
@Test(arguments: [(vigilHears: false, aProcessLives: true), (true, false)])
func hoursThatVigilDidNotHearSayOfNoFixThatItHolds(vigilHears: Bool, aProcessLives: Bool)
  async throws
{
  try await withAFixOfRestarts { service, _, steady, mended in
    var steady = steady
    var now = mended.adding(250 * anHour)
    if vigilHears { try await service.hear(until: now) }
    try await service.lookFor(minutes: 1, after: now.adding(-aMinute))
    if !aProcessLives {
      try await service.take(steady.sent(stoppedAt: mended), at: mended)
      (steady.instance, steady.startedAt) = ("steady again", now)
    }
    try await service.take(steady.sent(), at: now)
    try await service.lookHourly(at: now)
    #expect(try await service.allProblems().first?.state == .fixed)
    now = now.adding(242 * anHour)
    try await service.hear(until: now)
    try await service.take(steady.sent(), at: now)
    try await service.lookHourly(at: now)
    #expect(try await service.allProblems().first?.state == .gone)
  }
}

/// After a rollback the process of an old release says nothing of a fix that it does not hold, however long it lives.
@Test func theHoursOfAReleaseWithoutTheFixSayNothingOfIt() async throws {
  try await withAFixOfRestarts { service, _, steady, mended in
    var now = mended.adding(anHour)
    try await service.hear(until: now)
    try await service.take(steady.sent(stoppedAt: now), at: now)
    let old = ShopProcess(instance: "old", host: "web-2", startedAt: now)
    now = now.adding(250 * anHour)
    try await service.hear(until: now)
    try await service.take(old.sent(stoppedAt: now), at: now)
    try await service.lookHourly(at: now)
    #expect(try await service.allProblems().first?.state == .fixed)
    // with the hour before the rollback it is as many as tell
    let again = ShopProcess(
      release: sha("3"), instance: "again", host: "web-2", startedAt: now)
    now = now.adding(240 * anHour)
    try await service.hear(until: now)
    try await service.take(again.sent(), at: now)
    try await service.lookHourly(at: now)
    #expect(try await service.allProblems().first?.state == .gone)
  }
}

/// A shop whose flow `sweep` had no `ok` for three hours, which its rule bears for two, with its open problem.
private func withASilentFlow(
  _ body: (Service, _ problem: ProblemID, _ now: Timestamp) async throws -> Void
) async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    let now = try await service.runs("c1", from: noon, minutes: 180)
    let problem = try #require(try await service.allProblems().first)
    try #require(Told(problem) == Told(.silent, of: "sweep"))
    try await body(service, problem.id, now)
  }
}

extension Service {
  /// Has a process of the release live for so many minutes, which vigil hears, with an hour's look each ten minutes, and no `ok` of `sweep`; answers
  /// when it stopped.
  fileprivate func runs(_ release: String, from start: Timestamp, minutes: Int64) async throws
    -> Timestamp
  {
    let process = ShopProcess(
      release: release, instance: "\(release) \(start.rawValue)", startedAt: start)
    for minute in stride(from: 0, through: minutes, by: 5) {
      let now = start.adding(minute * aMinute)
      try await take(
        process.sent(
          rules: [rule("sweep", longestSilence: 7_200)], stoppedAt: minute == minutes ? now : nil),
        at: now)
      try await hear(until: now)
      if minute % 10 == 0 { try await lookHourly(at: now) }
    }
    return start.adding(minutes * aMinute)
  }

  /// Whether the flow `sweep` is read to be silent.
  fileprivate func isReadToBeSilent(at now: Timestamp) async throws -> Bool {
    try await store.read { tx in
      let api = try #require(try tx.servers().first)
      let flow = try #require(try tx.flowsWithALongestSilence(of: api.id).first)
      return try tx.silence(of: flow, of: api, at: now) != nil
    }
  }
}

/// After a rollback the hours of the old release say nothing of the fix of a silent flow. Those of the release that holds it do, before the
/// rollback and after it, and the flow is back in that one, though a newer one without the fix is live.
@Test func aFlowThatIsSilentAfterARollbackIsNotBack() async throws {
  try await withASilentFlow { service, problem, start in
    try await service.release("c2", commits: [sha("2")], at: start)
    try await service.markFixed(problem, by: sha("2"), who: "claude", now: start)
    var now = try await service.runs("c2", from: start, minutes: 10)
    now = try await service.runs("c1", from: now, minutes: 170)
    #expect(try await service.told() == [Told(.silent, state: .fixed, of: "sweep")])
    now = try await service.runs("c3", from: now, minutes: 130)
    now = try await service.runs("c2", from: now, minutes: 100)
    #expect(try await service.told() == [Told(.silent, state: .fixed, of: "sweep")])
    _ = try await service.runs("c2", from: now, minutes: 10)
    let back = try #require(try await service.allProblems().first)
    #expect(Told(back) == Told(.silent, of: "sweep"))
    #expect(try await service.version(of: back) == "c2")
  }
}

/// While no live release holds the fix nothing is read to be silent, so a release that comes with it has the whole time of the rule.
@Test func aFlowWhoseFixIsNotLiveIsNotReadToBeSilent() async throws {
  try await withASilentFlow { service, problem, start in
    try await service.markFixed(problem, by: sha("2"), who: "claude", now: start)
    let now = try await service.runs("c1", from: start, minutes: 180)
    #expect(try await !service.isReadToBeSilent(at: now))
    try await service.release("c2", commits: [sha("2")], at: now)
    let late = try await service.runs("c2", from: now, minutes: 110)
    #expect(try await !service.isReadToBeSilent(at: late))
    #expect(try await service.told() == [Told(.silent, state: .fixed, of: "sweep")])
    _ = try await service.runs("c2", from: late, minutes: 10)
    #expect(try await service.told() == [Told(.silent, of: "sweep")])
  }
}

/// A try-on that was marked before an hour's look saw that the refusals of its release rose has no share to be judged by. The releases that
/// hold its fix are asked over the share before that rise: one that is as bad brings it back, and one that is as good as before does not.
@Test(arguments: [
  (refused: 120, comes: [ProblemNews.What.back]), (refused: 40, comes: []),
])
func whatWasRepeatedAndMarkedBeforeItsRiseWasSeenIsAskedOfTheFixsReleases(
  refused: Int, comes: [ProblemNews.What]
) async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    try await service.take(
      flows(1_000, 100, in: "c1", from: 0, at: noon, rules: [rule("order")]), at: noon)
    let now = noon.adding(anHour)
    try await service.take(flows(20, 5, in: "c2", from: 2_000, at: now, caller: "user:1"), at: now)
    try await service.take(flows(380, 115, in: "c2", from: 3_000, at: now), at: now)
    try await service.lookFor(minutes: 8, after: now)
    let problem = try #require(try await service.allProblems().first)
    #expect(Told(problem) == Told(.repeated, of: "order"))
    let mended = now.adding(10 * aMinute)
    try await service.release("c3", commits: [sha("3")], at: mended)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: mended)
    try await service.take(flows(400, refused, in: "c3", from: 5_000, at: mended), at: mended)
    let look = try await service.lookHourly(at: mended.adding(10 * aMinute))
    #expect(look.problems.map(\.what) == comes)
    let after = try #require(try await service.allProblems().first)
    guard !comes.isEmpty else {
      #expect(Told(after) == Told(.repeated, state: .fixed, of: "order"))
      return
    }
    #expect(Told(after) == Told(.more, of: "order"))
    #expect(after.facts == .more(.init(since: Share(120, of: 400), before: Share(100, of: 1_000))))
    #expect(try await service.version(of: after) == "c3")
  }
}

/// Every mark is a line of the problem's log with who made it, and one that is taken back opens the problem.
@Test func aMarkSaysWhoMadeIt() async throws {
  try await withAnError { service, problem, now in
    await #expect(throws: MarkRefusal.isOpen(problem)) {
      try await service.reopen(problem, who: "claude", now: now)
    }
    await #expect(throws: MarkRefusal.noWords) {
      try await service.dismiss(problem, reason: " ", who: "claude", now: now)
    }
    try await service.note("the bank was down", on: problem, who: "codex", now: now)
    try await service.dismiss(problem, reason: "the bank's", who: "claude", now: now)
    try await service.reopen(problem, who: "user", now: now)
    let (held, changes, _) = try #require(try await service.problem(problem, changes: 3, now: now))
    #expect(held.state == .open)
    #expect(held.mark == nil)
    #expect(changes.map(\.who) == ["user", "claude", "codex"])
    #expect(
      changes.map(\.change) == [
        .reopened, .dismissed(reason: "the bank's"), .noted("the bank was down"),
      ])
  }
}

/// A few runs that are a little longer than usual, or many long ones of one caller in a day, are no slowness that is back: what
/// opened it asked for a longer p95 too, and counted a caller once a day, however many faster ones came after them.
@Test(arguments: [
  (slow: 9, ms: Int64(25), of: 200, caller: String?.none, news: [ProblemNews.What.gone]),
  (slow: 50, ms: 800, of: 200, caller: "user:1", news: []),
  (slow: 50, ms: 800, of: 200, caller: nil, news: [.back]),
  (slow: 300, ms: 800, of: 300 + maxRowsOfASuspect, caller: "user:1", news: [.gone]),
  (slow: 300, ms: 800, of: 300 + maxRowsOfASuspect, caller: nil, news: [.back]),
])
func aMendedSlownessIsBackByWhatWouldOpenIt(
  slow: Int, ms: Int64, of count: Int, caller: String?, news: [ProblemNews.What]
) async throws {
  try await withService { service, _, _ in
    try await service.take(orders(700, slow: 0, ms: 20, in: "c1", from: 0, at: noon), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    let now = noon.adding(anHour)
    try await service.take(orders(200, slow: 200, ms: 80, in: "c2", from: 1_000, at: now), at: now)
    try await service.lookHourly(at: now)
    let problem = try #require(try await service.allProblems().first)
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: now)
    try await service.take(
      orders(count, slow: slow, ms: ms, in: "c3", from: 2_000, at: now, caller: caller), at: now)
    #expect(try await service.lookHourly(at: now).problems.map(\.what) == news)
  }
}

/// What the shop's process of the release sent of `count` runs of "order", of which the first `slow` took `ms` and the others 20.
private func orders(
  _ count: Int, slow: Int, ms: Int64, in release: String, from trace: Int, at time: Timestamp,
  caller: String? = nil
) -> PlannedBatch {
  ShopProcess(release: release, instance: release).sent(
    (0..<count).map {
      ran(
        "order", at: time.adding(Int64($0)), trace: trace + $0, ms: $0 < slow ? ms : 20,
        caller: caller)
    }, stoppedAt: time)
}

/// A share that rose by runs that have no row, as the `ok` ones of a day that stores problems alone, says nothing of a mended problem: not that it is back,
/// as the runs may be one person's, and not that it is gone, though 1,000 good ones came before them. Runs with rows after them tell.
@Test(arguments: [0, 1_000])
func runsThatNoRowIsOfSayNothingOfAMendedSlowness(good: Int) async throws {
  try await withService { service, _, _ in
    try await service.take(orders(700, slow: 0, ms: 800, in: "c1", from: 0, at: noon), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    var now = noon.adding(anHour)
    try await service.take(orders(200, slow: 200, ms: 800, in: "c2", from: 1_000, at: now), at: now)
    try await service.lookHourly(at: now)
    let problem = try #require(try await service.allProblems().first)
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: now)
    now = noon.adding(aDay)
    try await service.take(orders(good, slow: 0, ms: 800, in: "c3", from: 2_000, at: now), at: now)
    try await service.store.write { [now] tx in try tx.storeProblemsAlone(of: theShop, at: now) }
    try await service.release("c4", commits: [sha("4"), sha("3")], at: now)
    let stored = try await service.take(
      orders(200, slow: 50, ms: 800, in: "c4", from: 4_000, at: now, caller: "user:1"), at: now)
    #expect(stored.runs == 0)
    #expect(try await service.lookHourly(at: now).problems == [])
    now = noon.adding(2 * aDay)
    try await service.take(orders(200, slow: 100, ms: 800, in: "c4", from: 5_000, at: now), at: now)
    #expect(try await service.lookHourly(at: now).problems.map(\.what) == [.back])
  }
}

/// 40 refusals of one caller in a day are one person's, after a fix as before it.
@Test func aCallerWhoTriesAgainAndAgainBringsNoMendedRiseBack() async throws {
  try await withAMendedRise { service, _, now in
    try await service.take(
      flows(100, 40, in: "c3", from: 3_000, at: now, caller: "user:1"), at: now)
    #expect(try await service.lookHourly(at: now).problems == [])
    try await service.take(flows(400, 200, in: "c3", from: 4_000, at: now), at: now)
    #expect(try await service.lookHourly(at: now).problems.map(\.what) == [.back])
  }
}

/// A crash of a release that is not live opens nothing; one that holds the fix opens the problem again once it is live, and leaves
/// one that was dismissed.
@Test(arguments: [ProblemState.fixed, .gone, .quiet, .dismissed])
func whatAReleaseMetBeforeItWasLiveBringsAFixedProblemBack(state: ProblemState) async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    try await service.take(phone(crashes: [crashed(in: "save", at: noon)]), at: noon)
    try await service.readAll(now: noon)
    let problem = try #require(try await service.allProblems().first)
    if state == .dismissed {
      try await service.dismiss(problem.id, reason: "a test's", who: "claude", now: noon)
    } else {
      try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: noon)
      try await service.store.write { tx in try tx.set(state, of: problem.id, at: noon) }
    }
    let now = noon.adding(anHour)
    for version in ["2", "3"] {
      try await service.release(version, app: true, commits: [sha(Character(version))], at: now)
      try await service.take(
        phone(crashes: [crashed(in: "save", at: now)], version: version, launched: now), at: now)
    }
    try await service.readAll(now: now)
    #expect(try await service.lookHourly(at: now).problems == [])
    func launch(_ version: String, at time: Timestamp) async throws {
      for install in ["p2", "p3"] {
        try await service.take(phone(install: install, version: version, launched: time), at: time)
      }
    }
    // one that does not hold the fix says nothing of it
    try await launch("2", at: now)
    #expect(try await service.lookHourly(at: now.adding(anHour)).problems == [])
    #expect(try await service.allProblems().first?.state == state)
    try await launch("3", at: now.adding(anHour))
    let look = try await service.lookHourly(at: now.adding(2 * anHour))
    #expect(look.problems.map(\.what) == (state == .dismissed ? [] : [.back]))
    #expect(try await service.allProblems().first?.state == (state == .dismissed ? state : .open))
    #expect(try await service.lookHourly(at: now.adding(3 * anHour)).problems == [])
  }
}

/// A problem that came back in the release that holds its fix, and is marked with that commit once more, stays marked whatever that
/// release met before: who marked it had seen that. What it meets later says that the fix does not hold.
@Test func whatWasMetBeforeAMarkDoesNotEndIt() async throws {
  try await withAnError { service, problem, now in
    try await service.release("c3", commits: [sha("3")], at: now)
    try await service.markFixed(problem, by: sha("3"), who: "claude", now: now)
    var now = now.adding(anHour)
    try await service.take(orders(100, failed: 2, in: "c3", from: 2_000, at: now), at: now)
    #expect(try await service.allProblems().first?.state == .open)
    now = now.adding(10 * aMinute)
    try await service.markFixed(problem, by: sha("3"), who: "claude", now: now)
    for hours in [0, 1, 2, 30] {
      let look = try await service.lookHourly(at: now.adding(Int64(hours) * anHour))
      #expect(look.problems == [], "\(hours) hours after the mark")
    }
    #expect(try await service.allProblems().first?.state == .fixed)
    now = now.adding(31 * anHour)
    try await service.take(orders(100, failed: 1, in: "c3", from: 3_000, at: now), at: now)
    #expect(try await service.allProblems().first?.state == .open)
  }
}

/// What a release that was not live met in the hour of the mark was told to nobody, so it opens the problem again once that one is live.
@Test func whatAReleaseThatWasNotLiveMetInTheHourOfTheMarkEndsIt() async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    try await service.take(phone(crashes: [crashed(in: "save", at: noon)]), at: noon)
    try await service.readAll(now: noon)
    let problem = try #require(try await service.allProblems().first)
    try await service.release("3", app: true, commits: [sha("3")], at: noon)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: noon)
    let met = noon.adding(10 * aMinute)
    try await service.take(
      phone(crashes: [crashed(in: "save", at: met)], version: "3", launched: met), at: met)
    try await service.readAll(now: met)
    #expect(try await service.lookHourly(at: met).problems == [])
    let live = noon.adding(3 * anHour)
    for install in ["p2", "p3"] {
      try await service.take(phone(install: install, version: "3", launched: live), at: live)
    }
    #expect(try await service.lookHourly(at: live).problems.map(\.what) == [.back])
  }
}

/// What comes to a problem that the commit 3 fixes, in its order.
private enum Came: CustomTestStringConvertible {
  case mark
  case release(String, String)
  /// A server that nobody registered, of the commit.
  case server(Character)
  var testDescription: String {
    switch self {
    case .mark: "mark"
    case .release(let name, let commits): "\(name): \(commits)"
    case .server(let commit): "server \(commit)"
    }
  }
}

/// A release whose list ends before the fix holds it by the newest commit of any that does, whichever of them came first and
/// whatever came between them.
@Test(arguments: [
  [Came.mark, .release("c4", "43"), .release("hotfix", "a32"), .release("last", "54")],
  [.mark, .release("c4", "43"), .server("3"), .release("last", "54")],
  [.release("c4", "43"), .release("c5", "54"), .release("last", "65"), .mark],
  [.mark, .release("last", "65"), .release("c5", "54"), .release("c4", "43")],
  [.release("last", "54"), .mark, .release("c4", "43")],
  [.release("last", "543"), .server("4"), .server("3"), .mark],
  [.mark, .release("last", "53"), .server("3")],
  [.mark, .release("last", "54"), .release("c4", "43"), .server("4")],
  [.mark, .server("4"), .release("last", "54"), .release("c4", "43")],
])
private func aReleaseHoldsTheFixByAnyThatDoes(came: [Came]) async throws {
  try await withAnError { service, problem, now in
    try await service.release("other", commits: [sha("b"), sha("2")], at: now)
    for one in came {
      switch one {
      case .mark: try await service.markFixed(problem, by: sha("3"), who: "claude", now: now)
      case .release(let name, let commits):
        try await service.release(name, commits: commits.map(sha), at: now)
      case .server(let commit):
        try await service.take(ShopProcess(release: sha(commit)).sent(stoppedAt: now), at: now)
      }
    }
    let other = try await service.take(
      orders(9, failed: 1, in: "other", from: 3_000, at: now), at: now)
    #expect(other.problems == [])
    let back = try await service.take(
      orders(9, failed: 1, in: "last", from: 4_000, at: now), at: now)
    #expect(back.problems.map(\.what) == [.back])
  }
}

/// A release that is registered with the fix holds it, however many others were named that day after it: an error in it brings the problem back.
@Test func aReleaseRegisteredWithTheFixHoldsItBesideAnyNumberOfOthers() async throws {
  try await withAnError { service, problem, now in
    try await service.take(orders(9, failed: 0, in: "c3", from: 3_000, at: now), at: now)
    try await service.store.write { tx in
      let api = try #require(
        try tx.read.servers().first)
      for number in 0..<maxReleasesRead {
        _ = try tx.ensureRelease(service: api.id, version: "other \(number)", build: "", at: now)
      }
    }
    try await service.markFixed(problem, by: sha("3"), who: "claude", now: now)
    try await service.release("c3", commits: [sha("3")], at: now)
    let stored = try await service.take(
      orders(9, failed: 1, in: "c3", from: 4_000, at: now), at: now)
    #expect(stored.problems.map(\.what) == [.back])
  }
}

/// One that is dismissed while nothing runs is held against the days in which it did, and once none of them is kept against the
/// share it was opened with, which is that of its first event.
@Test(arguments: [
  (days: Int64(8), runsYesterday: 0, rate: Share(11, of: 800)),
  (8, 1, Share(11, of: 801)), (40, 0, Share(1, of: 100)),
])
func aProblemDismissedAfterAQuietWeekReturnsAsItComesMoreOften(
  days: Int64, runsYesterday: Int, rate: Share
) async throws {
  try await withAnError { service, problem, now in
    let quiet = now.adding(days * aDay)
    if runsYesterday > 0 {
      let yesterday = quiet.adding(-aDay)
      try await service.take(
        orders(runsYesterday, failed: 0, in: "c2", from: 2_000, at: yesterday), at: yesterday)
    }
    try await service.dismiss(problem, reason: "the bank's test card", who: "claude", now: quiet)
    let mark = try await service.allProblems().first?.mark
    guard case .dismissed(let dismissal)? = mark else {
      Issue.record("wanted the problem to be dismissed, and its mark is \(mark as Any)")
      return
    }
    #expect(dismissal.rate == rate)
    let next = quiet.adding(anHour)
    try await service.take(orders(500, failed: 5, in: "c2", from: 3_000, at: next), at: next)
    #expect(try await service.lookHourly(at: next).problems == [])
    try await service.take(orders(500, failed: 500, in: "c2", from: 4_000, at: next), at: next)
    #expect(try await service.lookHourly(at: next).problems.map(\.what) == [.moreOften])
  }
}

/// A refusal that one caller had again and again, and whose share rose after, has a fix that is judged by the share: it is back as
/// that rose again or as one caller tries on again, and gone as the share is what it was, however few the hours. One that a caller brought
/// back stays what `repeated` found, and is no rise, though the days that the hour's look asks of hold the one from before the fix still; where
/// the release that it is back in rose as that one did, it has the facts of a rise, and that release.
@Test(arguments: [
  (refused: 10, byOne: 0, news: [ProblemNews.What.gone], by: [Rule.more]),
  (refused: 80, byOne: 0, news: [.back], by: [.more]),
  (refused: 0, byOne: 5, news: [.back], by: [.repeated]),
  (refused: 60, byOne: 5, news: [.back, .joined], by: [.repeated, .more]),
])
func whatWasRepeatedAndThenRoseIsJudgedByItsShare(
  refused: Int, byOne: Int, news: [ProblemNews.What], by found: [Rule]
) async throws {
  try await withService { service, _, _ in
    let bearsFive = [rule("order")]
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    try await service.take(
      flows(1_000, 100, in: "c1", from: 0, at: noon, rules: bearsFive), at: noon)
    let now = noon.adding(anHour)
    try await service.take(
      flows(20, 5, in: "c2", from: 2_000, at: now, caller: "user:1"), at: now)
    try await service.lookFor(minutes: 8, after: now)
    #expect(try await service.told() == [Told(.repeated, of: "order")])
    try await service.take(flows(400, 120, in: "c2", from: 3_000, at: now), at: now)
    let risen = try await service.lookHourly(at: now.adding(10 * aMinute))
    #expect(risen.problems.map(\.what) == [.joined])
    let problem = try #require(try await service.allProblems().first)
    #expect(problem.rules == [.repeated, .more])
    #expect(problem.facts.rule == .more)
    let mended = now.adding(anHour)
    try await service.release("c3", commits: [sha("3")], at: mended)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: mended)
    try await service.take(
      flows(200 - byOne, refused, in: "c3", from: 5_000, at: mended), at: mended)
    try await service.take(
      flows(byOne, byOne, in: "c3", from: 6_000, at: mended, caller: "user:2"), at: mended)
    var told: [ProblemNews] = []
    for minute in 1...8 {
      told += try await service.lookEachMinute(
        now: mended.adding(Int64(minute) * aMinute), isTheFirst: false, wentOn: {}
      ).problems
    }
    told += try await service.lookHourly(at: mended.adding(10 * aMinute)).problems
    #expect(told.map(\.what) == news)
    #expect(told.map(\.rule) == found)
    guard news.first == .back else { return }
    let back = try #require(try await service.allProblems().first)
    #expect(back.rules == found)
    #expect(try await service.version(of: back) == "c3")
    guard news.last == .joined else {
      return
    }
    guard case .more(let rise) = back.facts else {
      Issue.record("wanted the facts of a rise: \(back.facts)")
      return
    }
    #expect(rise.before == Share(100, of: 1_000))
    #expect(rise.since.of == 200)
  }
}

/// A problem that one caller brought back in the release with the fix is asked of the releases from that one on, so a rise in one before the fix, which no
/// hour's look had found by then, is none of it: it keeps what `repeated` found, and the release that it is back in.
@Test func aRiseBeforeTheFixDoesNotJoinWhatIsBackInALaterRelease() async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    try await service.take(
      flows(1_000, 100, in: "c1", from: 0, at: noon, rules: [rule("order")]), at: noon)
    let now = noon.adding(anHour)
    try await service.take(
      flows(20, 5, in: "c2", from: 2_000, at: now, caller: "user:1"), at: now)
    try await service.lookFor(minutes: 8, after: now)
    try await service.take(flows(400, 120, in: "c2", from: 3_000, at: now), at: now)
    let problem = try #require(try await service.allProblems().first)
    #expect(problem.rules == [.repeated])
    let mended = now.adding(anHour)
    try await service.release("c3", commits: [sha("3")], at: mended)
    try await service.markFixed(problem.id, by: sha("3"), who: "claude", now: mended)
    try await service.take(flows(200, 0, in: "c3", from: 5_000, at: mended), at: mended)
    try await service.take(
      flows(5, 5, in: "c3", from: 6_000, at: mended, caller: "user:2"), at: mended)
    try await service.lookFor(minutes: 8, after: mended)
    let back = try #require(try await service.allProblems().first)
    #expect(back.state == .open)
    #expect(back.rules == [.repeated])
    #expect(try await service.version(of: back) == "c3")
    // the rise of c2 is there to be found, and is that of no other problem
    let hourly = try await service.lookHourly(at: mended.adding(10 * aMinute))
    #expect(hourly.problems == [])
    #expect(try await service.allProblems() == [back])
  }
}

/// The hour's look at the marks reads beside the writer: a mark that stands takes no write of it.
@Test func aMarkThatStandsHoldsNoWriter() async throws {
  try await withAMendedRise { service, problem, now in
    try await service.take(flows(20, 3, in: "c3", from: 5_000, at: now), at: now)
    let look = try await service.lookHourly(at: now.adding(anHour))
    #expect(look.problems == [])
    #expect(try await service.told() == [Told(.more, state: .fixed, of: "order")])
    try await service.reopen(problem, who: "claude", now: now.adding(anHour))
    let ofNoMark = try await service.lookHourly(at: now.adding(anHour))
    #expect(look.transactions == ofNoMark.transactions)
  }
}

/// What is judged beside the writer, each in a shop where it is told of.
private enum JudgedKind: CaseIterable {
  /// A mended share, whose problem is gone.
  case aMarkedProblem
  /// A dismissal of what one caller tried again and again.
  case aDismissal
  /// The group of a crash that a release with the fix met before the release was live.
  case aGroupToOpen
  /// The rise of a refusal that one caller tried again and again.
  case aRise
  case anAwaitedRun
  /// One whose follower the server never ran.
  case anAwaitedRunOfNoFollower
  case aSilentFlow
  case aSilentProcess
  /// One after which the service was silent until another started, beside one that had lived all along and was not heard since.
  case aSilentProcessBeforeTheNext

  var isTold: [ProblemNews.What] {
    switch self {
    case .aMarkedProblem: [.gone]
    case .aDismissal: []
    case .aGroupToOpen: [.back]
    case .aRise: [.joined]
    case .anAwaitedRun, .anAwaitedRunOfNoFollower, .aSilentFlow, .aSilentProcess,
      .aSilentProcessBeforeTheNext:
      [.opened]
    }
  }

  /// What may come between the judging of it and its write.
  var mayCome: [Comes] {
    switch self {
    case .aMarkedProblem:
      [.nothing, .aMarkAnew, .aMarkTakenBack, .aDismissal, .theSame]
    case .aDismissal: [.nothing, .aMarkAnew, .aDismissal, .aRise, .anError]
    case .aGroupToOpen: [.nothing, .aMarkAnew, .aMarkTakenBack, .aDismissal, .anError, .theSame]
    case .aRise: [.nothing, .aMarkAnew, .aDismissal, .anError, .theSame]
    case .anAwaitedRun: [.nothing, .anOK, .aFullDay, .theSame]
    case .anAwaitedRunOfNoFollower: [.nothing, .anOK, .aFullDay, .allTheNames, .theSame]
    case .aSilentFlow: [.nothing, .anOK, .theSame]
    case .aSilentProcess: [.nothing, .aSign, .oneInItsPlace, .aSignOfAnother, .theSame]
    case .aSilentProcessBeforeTheNext: [.nothing, .aSignOfAnother, .aSignOfTheNext, .theSame]
    }
  }
}

private enum Comes {
  case nothing, aMarkAnew, aMarkTakenBack, aDismissal, aRise, anError, anOK, aFullDay, allTheNames
  case aSign, oneInItsPlace
  /// Of one that lived all along, so that the service was never silent.
  case aSignOfAnother
  /// Of the one that started after the silence, which ended it already. Its start is a little later by this batch, which was longer on its way.
  case aSignOfTheNext
  /// The write of another that judged the same.
  case theSame

  /// Whether what was judged rests on nothing that it moved.
  var movesNothing: Bool { self == .nothing || self == .aSignOfTheNext }
}

private let livedAllAlong = ShopProcess(
  instance: "i2", host: "web-2", startedAt: noon.adding(-anHour))
private let theNext = ShopProcess(instance: "i3", host: "web-3", startedAt: noon.adding(anHour))

/// Writes what was judged, and answers what is told, nil where its basis moved.
private typealias WriteOfWhatWasJudged = @Sendable (WriteTx) throws -> [ProblemNews]?

private func write(of judged: some Judged) -> WriteOfWhatWasJudged {
  { tx in
    let (news, moved) = try tx.carryOut([judged], at: judgedAt)
    return moved == 0 ? news : nil
  }
}

private let judgedAt = noon.adding(3 * anHour)

extension Service {
  /// Judges it beside the writer at `judgedAt`, and answers what writes that.
  fileprivate func judge(_ kind: JudgedKind) async throws -> WriteOfWhatWasJudged {
    let process = ShopProcess(startedAt: noon)
    let c2 = noon.adding(anHour)
    func oneTriesOn() async throws -> StoredProblem {
      try await lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
      try await take(
        flows(1_000, 100, in: "c1", from: 0, at: noon, rules: [rule("order")]), at: noon)
      try await release("c2", commits: [sha("3")], at: c2)
      try await take(flows(20, 5, in: "c2", from: 2_000, at: c2, caller: "user:1"), at: c2)
      try await lookFor(minutes: 8, after: c2)
      return try #require(try await allProblems().first)
    }
    switch kind {
    case .aMarkedProblem:
      try await take(flows(1_000, 100, in: "c1", from: 0, at: noon), at: noon)
      try await lookFor(minutes: 1, after: noon)
      try await take(flows(400, 120, in: "c2", from: 2_000, at: c2), at: c2)
      try await lookHourly(at: c2)
      let problem = try #require(try await allProblems().first)
      try await release("c3", commits: [sha("3")], at: c2)
      try await markFixed(problem.id, by: sha("3"), who: "claude", now: c2)
      try await take(flows(700, 7, in: "c3", from: 5_000, at: c2), at: c2)
      let judged = try await store.read { tx in
        try tx.judge(problem.id, asking: 1, at: judgedAt)
      }
      return write(of: try #require(judged))
    case .aDismissal:
      let problem = try await oneTriesOn()
      let dismissal = try await store.read { tx in
        try tx.dismissal(of: problem.id, reason: "by hand", who: "claude", at: judgedAt)
      }
      return write(of: try #require(dismissal))
    case .aGroupToOpen:
      try await goLive("1", at: noon)
      try await take(phone(crashes: [crashed(in: "save", at: noon)]), at: noon)
      try await readAll(now: noon)
      let problem = try #require(try await allProblems().first)
      try await release("3", app: true, commits: [sha("3")], at: noon)
      try await markFixed(problem.id, by: sha("3"), who: "claude", now: noon)
      let met = noon.adding(10 * aMinute)
      try await take(
        phone(crashes: [crashed(in: "save", at: met)], version: "3", launched: met), at: met)
      try await readAll(now: met)
      for install in ["p2", "p3"] {
        try await take(phone(install: install, version: "3", launched: c2), at: c2)
      }
      let toOpen = try await store.read { tx in
        try tx.askOfGroups(after: nil, limit: 9, at: judgedAt).toOpen
      }
      return write(of: try #require(toOpen.first))
    case .aRise:
      _ = try await oneTriesOn()
      try await take(flows(400, 120, in: "c2", from: 3_000, at: c2), at: c2)
      let read = try await store.read { tx in
        let api = try #require(try tx.servers().first)
        let name = try #require(try tx.namesAsked(of: api.id).first)
        let (releases, counted) = try tx.countedLately(of: api, at: judgedAt)
        let asked = try tx.askOf(name, of: api, releases: releases, in: counted)
        return try tx.asItJoins(try #require(asked.suspects.first), asking: 1, at: judgedAt)
      }
      return write(of: try #require(read))
    case .anAwaitedRun, .anAwaitedRunOfNoFollower:
      var runs = [ran("pay", at: noon, trace: 1, subject: "a")]
      if kind == .anAwaitedRun { runs.append(ran("ship", at: noon, trace: 2, subject: "b")) }
      try await take(
        process.sent(
          runs,
          rules: [
            rule("pay", followedBy: [FollowRule(word: nil, flow: "ship", withinSeconds: 3_600)])
          ]), at: noon)
      try await lookFor(minutes: 2, after: noon)
      try await take(process.sent(), at: judgedAt)
      let read = try await store.read { tx in
        let run = try #require(try tx.awaitedRuns(dueAt: judgedAt, after: nil, limit: 9).first)
        return try tx.judge(run, at: judgedAt)
      }
      return write(of: read)
    case .aSilentFlow:
      try await take(
        process.sent(
          [ran("sweep", at: noon, trace: 1)], rules: [rule("sweep", longestSilence: 7_200)]),
        at: noon)
      try await take(process.sent(), at: judgedAt)
      let read = try await store.read { tx in
        let api = try #require(try tx.servers().first)
        let flow = try #require(try tx.flowsWithALongestSilence(of: api.id).first)
        return try tx.silence(of: flow, of: api, at: judgedAt)
      }
      return write(of: try #require(read))
    case .aSilentProcess, .aSilentProcessBeforeTheNext:
      if kind == .aSilentProcessBeforeTheNext {
        try await take(livedAllAlong.sent(), at: noon.adding(-aMinute))
        try await take(theNext.sent(), at: judgedAt.adding(-aMinute))
      }
      try await take(process.sent(), at: noon)
      let read = try await store.read { tx in
        let api = try #require(try tx.servers().first)
        return try tx.silentProcesses(of: api, after: nil, limit: 9, at: judgedAt).lost
      }
      return write(of: try #require(read.first))
    }
  }

  /// Has it come to the shop in which that was judged.
  fileprivate func come(_ comes: Comes, between kind: JudgedKind, and write: WriteOfWhatWasJudged)
    async throws
  {
    let process = ShopProcess(startedAt: noon)
    func problem() async throws -> ProblemID { try #require(try await allProblems().first).id }
    switch comes {
    case .nothing: break
    case .aMarkAnew:
      try await markFixed(problem(), by: sha("3"), who: "claude", now: judgedAt)
    case .aMarkTakenBack: try await reopen(problem(), who: "claude", now: judgedAt)
    case .aDismissal:
      try await dismiss(problem(), reason: "the bank's", who: "claude", now: judgedAt)
    case .aRise:
      try await take(flows(400, 120, in: "c2", from: 3_000, at: judgedAt), at: judgedAt)
      try #require(try await lookHourly(at: judgedAt).problems.map(\.what) == [.joined])
    case .anError where kind == .aGroupToOpen:
      let crash = crashed(in: "save", at: judgedAt)
      try await take(phone(crashes: [crash], version: "3"), at: judgedAt)
      try await readAll(now: judgedAt)
    case .anError:
      try await take(
        flows(5, 5, in: "c2", from: 9_000, at: judgedAt, caller: "user:2"), at: judgedAt)
      try await lookFor(minutes: 8, after: judgedAt)
    case .anOK:
      let flow = kind == .aSilentFlow ? "sweep" : "ship"
      try await take(
        process.sent([ran(flow, at: judgedAt, trace: 3, subject: "a")]), at: judgedAt)
    case .aFullDay:
      try await store.write { tx in try tx.storeProblemsAlone(of: theShop, at: judgedAt) }
    case .allTheNames:
      try await store.write { tx in
        let api = try #require(try tx.read.servers().first)
        var ends = RunEnds(of: api.id, sender: .server, counts: true)
        for number in 0..<maxRunNames {
          _ = try ends.name("name \(number)", kind: .flow, in: tx)
        }
      }
    case .aSign: try await take(process.sent(), at: judgedAt)
    case .oneInItsPlace:
      try await take(
        ShopProcess(instance: "i2", startedAt: noon.adding(aMinute)).sent(), at: judgedAt)
    case .aSignOfAnother: try await take(livedAllAlong.sent(), at: judgedAt)
    case .aSignOfTheNext:
      var later = theNext
      later.startedAt = theNext.startedAt.adding(18_000)
      try await take(later.sent(), at: judgedAt)
    case .theSame: _ = try await store.write(write)
    }
  }
}

/// What was judged beside the writer is written only where all that it rested on is still as it was read, and where any of it moved nothing is:
/// the next look judges anew, and who dismissed is told to look again.
@Test(arguments: JudgedKind.allCases.flatMap { kind in kind.mayCome.map { (kind, $0) } })
private func whatWasJudgedIsWrittenOnlyWhereNothingItRestsOnMoved(kind: JudgedKind, comes: Comes)
  async throws
{
  try await withService { service, _, _ in
    let write = try await service.judge(kind)
    try await service.come(comes, between: kind, and: write)
    let before = try await service.allProblems()
    let told = try await service.store.write(write)
    #expect(told?.map(\.what) == (comes.movesNothing ? kind.isTold : nil))
    let after = try await service.allProblems()
    #expect((after == before) == !comes.movesNothing)
    let left = try await service.store.read { tx in
      let api = try #require(try tx.servers().first)
      let awaited = try tx.awaitedRuns(dueAt: judgedAt, after: nil, limit: 9)
      return (
        awaited: awaited,
        // a look goes on past a run whose basis moved
        next: try tx.awaitedRuns(dueAt: judgedAt, after: awaited.last, limit: 9),
        silent: try tx.silentProcesses(of: api, after: nil, limit: 9, at: judgedAt).lost.count
      )
    }
    #expect(left.next == [])
    switch kind {
    case .aSilentProcess, .aSilentProcessBeforeTheNext:
      let silences = try await service.store.countedRows(of: "silences")
      #expect(silences == (comes.movesNothing || comes == .theSame ? 1 : 0))
      if comes == .aSignOfAnother {
        // it is silent still, and the next look says so, but the service was not
        #expect(left.silent == 1)
        let next = try await service.lookHourly(at: judgedAt)
        #expect(next.problems.map(\.what) == [.opened])
        let silencesThen = try await service.store.countedRows(of: "silences")
        #expect(silencesThen == 0)
      } else {
        // the one that lived all along is silent too where it gave no sign
        #expect(left.silent == (kind == .aSilentProcessBeforeTheNext ? 1 : 0))
      }
    case .anAwaitedRun, .anAwaitedRunOfNoFollower:
      #expect(left.awaited.isEmpty == [.nothing, .theSame].contains(comes))
      // the next look is through with what was followed, or says nothing any more
      #expect(try await service.lookHourly(at: judgedAt).problems == [])
      let stillAwaited = try await service.store.read { tx in
        try tx.awaitedRuns(dueAt: judgedAt, after: nil, limit: 9)
      }
      #expect(stillAwaited == [])
    default: break
    }
  }
}
