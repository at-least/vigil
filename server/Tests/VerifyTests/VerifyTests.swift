import Domain
import Foundation
import Testing

@testable import Verify

let deployedAt = Timestamp(rawValue: 1_765_400_000_000_000)
let hour: Int64 = 3_600_000_000

func at(hours: Int64) -> Timestamp {
  Timestamp(rawValue: deployedAt.rawValue + hours * hour)
}

/// An app's deploy at `deployedAt`.
let deployed = WatchedDeploy(at: deployedAt, kind: .app, isBaseline: false, replacedAt: nil)

/// A look at an app's deploy.
func look(isBaseline: Bool, deployedAt: Timestamp, now: Timestamp, windows: Windows) -> Look {
  look(
    WatchedDeploy(at: deployedAt, kind: .app, isBaseline: isBaseline, replacedAt: nil), now: now,
    windows: windows)
}

/// The deployed release's service.
let service = ServiceID(rawValue: 1)

func windows(
  before: (Int, Int), after: (Int, Int), groups: [GroupCount] = []
) -> Windows {
  Windows(
    service: service, before: Exposure(units: .whole(before.0), crashed: .whole(before.1)),
    after: Exposure(units: .whole(after.0), crashed: .whole(after.1)), groups: groups)
}

func group(_ id: Int64, isNew: Bool = false, wasVerified: Bool = false, before: Int, after: Int)
  -> GroupCount
{
  GroupCount(
    group: GroupID(rawValue: id), isNew: isNew, wasVerified: wasVerified,
    before: WholeCount(problems: before), after: WholeCount(problems: after))
}

func verdict(_ look: Look) -> Verdict? {
  if case .decide(let verdict, _, _) = look { verdict } else { nil }
}

func regressions(_ look: Look) -> [Regression] {
  if case .decide(_, _, let found) = look { found } else { [] }
}

@Test func poissonTailValues() {
  #expect(abs(poissonTail(1, 1) - (1 - exp(-1))) <= 1e-12)
  #expect(poissonTail(0, 5) == 1)
  #expect(poissonTail(30, 3) <= 1e-15)
  #expect(poissonTail(5, 0) == 0)
  // by the direct sum, on either side of the mean
  func summed(_ k: Int, _ lambda: Double) -> Double {
    1 - (0..<k).reduce(0) { $0 + exp(Double($1) * log(lambda) - lambda - lgamma(Double($1) + 1)) }
  }
  for (k, lambda) in [(3, 7.5), (8, 7.5), (20, 7.5), (90, 100), (101, 100), (130, 100)] {
    #expect(abs(poissonTail(k, lambda) - summed(k, lambda)) <= 1e-12, "\(k) of \(lambda)")
  }
  // a billion events, as a count record may say, none of which is summed
  #expect(abs(poissonTail(1_000_000_000, 1e9) - 0.5) <= 1e-4)
}

@Test func aGroupsRateRisesWhenItDoublesAndIsUnlikely() {
  let cases: [(why: String, before: Int, after: Int, rose: Bool)] = [
    ("noise", 2, 3, false),
    ("3 expected with smoothing", 2, 30, true),
    ("within twice the old rate", 20, 30, false),
    ("unlikely by chance, but under twice the old rate", 99, 150, false),
    ("twice the old rate, but likely by chance", 2, 6, false),
    ("exactly twice the old rate, unlikely by chance", 49, 100, true),
  ]
  for c in cases {
    let look = look(
      isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15),
      windows: windows(
        before: (1_000, 0), after: (1_000, 0), groups: [group(1, before: c.before, after: c.after)])
    )
    #expect(
      regressions(look).map(\.subject)
        == (c.rose ? [.group(id: GroupID(rawValue: 1), rule: .errorRate)] : []),
      "\(c.why)")
  }
}

@Test func aCountUnderTheMinimumNeverRises() {
  #expect(!rose(Sampled(records: 4), expected: Expected(count: 0.1)))
  #expect(rose(Sampled(records: 5), expected: Expected(count: 0.1)))
  #expect(!rose(WholeCount(problems: 4), expected: Expected(count: 0.1)))
  #expect(rose(WholeCount(problems: 5), expected: Expected(count: 0.1)))
}

@Test func theCrashRateIsComparedFromMinSessionsOnEachSide() {
  for (before, after) in [(minSessions.records, 1_000), (1_000, minSessions.records)] {
    let look = look(
      isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15),
      windows: windows(before: (before, 0), after: (after, 30)))
    #expect(
      regressions(look).map(\.subject) == [.crashRate(service: service)], "\(before) → \(after)")
  }
  let few = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15),
    windows: windows(before: (minSessions.records - 1, 0), after: (1_000, 30)))
  #expect(regressions(few).isEmpty)
  let cases: [(before: Int, after: Int, regressed: Bool)] = [
    (2, 3, false), (2, 30, true), (99, 150, false),
  ]
  for c in cases {
    let look = look(
      isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15),
      windows: windows(before: (1_000, c.before), after: (1_000, c.after)))
    #expect((verdict(look) == .regressed) == c.regressed, "\(c.before) → \(c.after)")
  }
}

@Test func sessionsToDecideValues() {
  let least = minSessions.records
  let most = maxSessionsToDecide.records
  let cases: [(sessions: Int, crashed: Int, want: Int)] = [
    (40, 0, least), (least - 1, 0, least), (least, 0, 250),
    (10_000, 99, 250), (10_000, 9, 2_500), (10_000, 0, most),
    (1_000, 999, least),
  ]
  for c in cases {
    let before = Exposure(units: .whole(c.sessions), crashed: .whole(c.crashed))
    #expect(
      sessionsToDecide(before: before).records == c.want, "\(c.crashed) of \(c.sessions) crashed")
  }
}

@Test func aVerificationWaitsForItsSessionsOrItsDeadline() {
  let before = (10_000, 9)
  let waiting = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 3),
    windows: windows(before: before, after: (2_499, 0)))
  guard case .wait(let next, _, let found) = waiting else {
    Issue.record("\(waiting) is no wait")
    return
  }
  #expect(next == at(hours: 4))
  #expect(found.isEmpty)
  let enough = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 3),
    windows: windows(before: before, after: (2_500, 0)))
  #expect(verdict(enough) == .pass)
  let deadline = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 14),
    windows: windows(before: before, after: (400, 0)))
  #expect(verdict(deadline) == .inconclusive(reason: .deadline))
  let regressed = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 14),
    windows: windows(before: before, after: (400, 40)))
  #expect(verdict(regressed) == .regressed)
}

/// A fix is judged at its deploy's verdict alone, so a verdict that finds nothing waits for what the fix is judged on,
/// to the deadline at most; one that finds a regression is given at once, as no fix is worth its users' crashes.
@Test func aVerdictWaitsForItsFixUnlessItFindsARegression() {
  func decided(crashed: Int = 0, aFixNeedsMore: Bool, hours: Int64 = 2) -> Verdict? {
    var windows = windows(before: (1_000, 100), after: (100, crashed))
    windows.aFixNeedsMore = aFixNeedsMore
    return verdict(
      look(isBaseline: false, deployedAt: deployedAt, now: at(hours: hours), windows: windows))
  }
  #expect(decided(aFixNeedsMore: false) == .pass)
  #expect(decided(aFixNeedsMore: true) == nil)
  #expect(decided(aFixNeedsMore: true, hours: 24 * 14) == .pass)
  #expect(decided(crashed: 50, aFixNeedsMore: true) == .regressed)
}

/// A server's release is judged on a whole day of its traffic, however soon it has roots enough, as its night and its
/// day differ; the next deploy ends the window where it stands.
@Test func aServerDeployDecidesAtTheEndOfItsWindow() {
  func decided(
    before: Int = 1_000, after: Int = 1_000, errors: Int = 0, hours: Int64, replacedAt: Int64? = nil
  ) -> Verdict? {
    let deploy = WatchedDeploy(
      at: deployedAt, kind: .server, isBaseline: false, replacedAt: replacedAt.map(at(hours:)))
    return verdict(
      look(
        deploy, now: at(hours: hours),
        windows: windows(
          before: (before, 0), after: (after, 0), groups: [group(1, before: 1, after: errors)])))
  }
  #expect(decided(after: 100_000, hours: 23) == nil)
  #expect(decided(errors: 100, hours: 23) == nil)
  #expect(decided(hours: 24) == .pass)
  #expect(decided(errors: 100, hours: 24) == .regressed)
  #expect(decided(hours: 3, replacedAt: 3) == .pass)
  // the roots are a server's sessions: fewer than `minRoots` on either side pass nothing
  #expect(decided(after: 999, hours: 24) == .inconclusive(reason: .deadline))
  #expect(decided(before: 999, hours: 24) == .inconclusive(reason: .tooFewBefore))
  #expect(decided(after: 0, hours: 24) == .inconclusive(reason: .noData))
}

/// A verdict says what of a day it was judged on, as its operations' volume is judged on a whole one alone.
@Test func aServersEvidenceSaysTheDayItHeld() {
  func day(hours: Int64, replacedAt: Int64? = nil, holdsAWholeDay: Bool = false) -> JudgedService {
    var windows = windows(before: (1_000, 0), after: (1_000, 0))
    windows.holdsAWholeDay = holdsAWholeDay
    switch look(
      WatchedDeploy(
        at: deployedAt, kind: .server, isBaseline: false, replacedAt: replacedAt.map(at(hours:))),
      now: at(hours: hours), windows: windows)
    {
    case .wait(_, let evidence, _), .decide(_, let evidence, _): return evidence.service
    }
  }
  #expect(day(hours: 23) == .server(.windowStillOpen))
  #expect(day(hours: 3, replacedAt: 3) == .server(.underADay))
  #expect(day(hours: 24) == .server(.underADay))
  #expect(day(hours: 24, holdsAWholeDay: true) == .server(.wholeDay))
}

/// A server's looks while its window is open find its new errors, and the last of them is at the window's end.
@Test func aServersLooksBeforeItsWindowsEndOpenItsNewErrors() {
  func waiting(_ kind: ServiceKind, minutes: Int64) -> (next: Timestamp, found: [FindingSubject])? {
    let deploy = WatchedDeploy(at: deployedAt, kind: kind, isBaseline: false, replacedAt: nil)
    let look = look(
      deploy, now: deployedAt.adding(minutes * 60_000_000),
      windows: windows(
        before: (1_000, 0), after: (50, 0), groups: [group(1, isNew: true, before: 0, after: 1)]))
    guard case .wait(let next, _, let found) = look else { return nil }
    return (next, found.map(\.subject))
  }
  let early = waiting(.server, minutes: 70)
  #expect(early?.next == deployedAt.adding(130 * 60_000_000))
  #expect(early?.found == [.group(id: GroupID(rawValue: 1), rule: .newError)])
  let last = 23 * 60 + 10
  #expect(waiting(.server, minutes: Int64(last))?.next == at(hours: 24))
  #expect(
    waiting(.app, minutes: Int64(last))?.next == deployedAt.adding(Int64(last + 60) * 60_000_000))
}

/// A release that shared its day with another ran a part of the operations, which reads as a fall of each: one rolled
/// back, or one beside an older one. The minutes in which a deploy replaces the instances are no such share.
@Test func aReleaseServedTheDayWhereOthersAnsweredLittleOfIt() {
  func served(_ own: Double, _ all: Double) -> Bool {
    servedTheDay(Estimated(weight: own), of: Estimated(weight: all))
  }
  #expect(served(1_000, 1_000))
  #expect(served(900, 1_000))
  #expect(!served(899, 1_000))
  #expect(!served(0, 0))
}

/// What the sweep keeps for a deploy still watching, and the share of its window gone by, are of its own window.
@Test func aWatchedDeploysBoundsAreOfItsOwnWindow() {
  func server(replacedAt: Timestamp?) -> WatchedDeploy {
    WatchedDeploy(at: deployedAt, kind: .server, isBaseline: false, replacedAt: replacedAt)
  }
  #expect(server(replacedAt: nil).earliestMinuteRead == deployedAt.minute - 1_441)
  #expect(server(replacedAt: at(hours: 2)).earliestMinuteRead == deployedAt.minute - 121)
  #expect(server(replacedAt: nil).elapsed(at: at(hours: 6)) == 0.25)
  #expect(deployed.elapsed(at: at(hours: 24 * 7)) == 0.5)
  #expect(server(replacedAt: nil).isWholeDay(at: at(hours: 24)))
  #expect(!server(replacedAt: nil).isWholeDay(at: at(hours: 23)))
  #expect(!server(replacedAt: at(hours: 23)).isWholeDay(at: at(hours: 24)))
  // replaced in its own minute, or by a clock set back: a window of that minute
  for replacedAt in [deployedAt, at(hours: -1)] {
    let window = server(replacedAt: replacedAt).windowMinutes(at: at(hours: 1))
    #expect(window.after == deployedAt.minute...deployedAt.minute)
    #expect(window.before == deployedAt.minute - 1...deployedAt.minute - 1)
  }
}

@Test func aServersWindowEndsAtADayOrItsNextDeploy() {
  func minutes(replacedAt: Int64?, hours: Int64) -> Int {
    WatchedDeploy(
      at: deployedAt, kind: .server, isBaseline: false, replacedAt: replacedAt.map(at(hours:))
    ).windowMinutes(at: at(hours: hours)).after.count
  }
  #expect(minutes(replacedAt: nil, hours: 2) == 121)
  #expect(minutes(replacedAt: nil, hours: 40) == 1_441)
  #expect(minutes(replacedAt: 3, hours: 40) == 181)
  #expect(minutes(replacedAt: 30, hours: 40) == 1_441)
}

@Test func noDataIsNeverAPass() {
  let look = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 14),
    windows: windows(before: (5_000, 5), after: (0, 0)))
  #expect(verdict(look) == .inconclusive(reason: .noData))
}

@Test func theFirstDeployIsABaselineAndOpensNothing() {
  let look = look(
    isBaseline: true, deployedAt: deployedAt, now: deployedAt,
    windows: windows(
      before: (0, 0), after: (10, 5), groups: [group(1, isNew: true, before: 0, after: 5)]))
  #expect(verdict(look) == .inconclusive(reason: .baseline))
  #expect(regressions(look).isEmpty)
}

@Test func aNewOrReturnedErrorIsFoundAtOnceAndTheReleaseStillWaits() {
  let groups = [
    group(5, isNew: true, before: 0, after: 1), group(6, before: 1, after: 1),
    group(7, wasVerified: true, before: 2, after: 3),
  ]
  let found = [
    Regression.newError(
      group: GroupID(rawValue: 5), events: WholeCount(problems: 1), over: Estimated(weight: 10)),
    .errorReturned(
      group: GroupID(rawValue: 7), before: WholeCount(problems: 2), events: WholeCount(problems: 3),
      over: Estimated(weight: 10)),
  ]
  let waiting = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 1),
    windows: windows(before: (1_000, 0), after: (10, 1), groups: groups))
  guard case .wait(let next, _, let seen) = waiting else {
    Issue.record("\(waiting) is no wait")
    return
  }
  #expect(next == at(hours: 2))
  #expect(seen == found)
  let due = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 14),
    windows: windows(before: (1_000, 0), after: (10, 1), groups: groups))
  #expect(verdict(due) == .regressed)
  #expect(regressions(due) == found)
}

@Test func theWindowBeforeIsAsLongAsTheWindowAfter() {
  let (before, after) = deployed.windowMinutes(at: at(hours: 1))
  #expect(after.count == 61)
  #expect(before.count == 61)
  #expect(before.upperBound + 1 == after.lowerBound)
}

/// The status reads the last day of a deploy's window and the day just before the deploy, however long it watches: a day
/// before the days compared would be the deployed release's own.
@Test func theStatusComparesADayOfEachSideAtMost() {
  let hour = deployed.comparedMinutes(at: at(hours: 1))
  #expect(hour.before == deployedAt.minute - 61...deployedAt.minute - 1)
  #expect(hour.after == deployedAt.minute...deployedAt.minute + 60)
  let week = deployed.comparedMinutes(at: at(hours: 24 * 7))
  #expect(week.before == deployedAt.minute - 1_440...deployedAt.minute - 1)
  let last = deployedAt.minute + 7 * 1_440
  #expect(week.after == last - 1_439...last)
  // past its window's end, that window's last day
  let end = deployedAt.minute + 14 * 1_440
  #expect(deployed.comparedMinutes(at: at(hours: 24 * 40)).after == end - 1_439...end)
}

@Test func aLateLookReadsNoFurtherBackThanOneAtTheDeadline() {
  let late = deployed.windowMinutes(at: at(hours: 24 * 40))
  let onTime = deployed.windowMinutes(at: at(hours: 24 * 14))
  #expect(late.before == onTime.before)
  #expect(late.after == onTime.after)
  #expect(deployed.earliestMinuteRead == onTime.before.lowerBound)
  #expect(onTime.before.count == 14 * 1_440 + 1)
}

@Test func aRangeIsTheCommitsNewerThanThePreviousDeploys() {
  let sha = { (text: String) in CommitSHA(rawValue: text) }
  #expect(commitRange(commits: [sha("c3")], previous: .none) == .unknown(reason: .baseline))
  #expect(
    commitRange(
      commits: [sha("c5"), sha("c4"), sha("c3")],
      previous: .deployed(commits: [sha("c3"), sha("c2")]))
      == .known(commits: [sha("c5"), sha("c4")]))
  #expect(
    commitRange(commits: nil, previous: .deployed(commits: [sha("c3")]))
      == .unknown(reason: .notRegistered))
  #expect(
    commitRange(commits: [sha("c5")], previous: .deployed(commits: nil))
      == .unknown(reason: .notRegistered))
  #expect(
    commitRange(commits: [sha("c5"), sha("c4")], previous: .deployed(commits: [sha("c3")]))
      == .unknown(reason: .previousCommitMissing))
}

/// A verdict at the deadline, and a baseline's, waits for no report: each look says how many were still to be read.
@Test func aVerdictWaitsWhileItsWindowHasReportsToRead() {
  let pending = Windows(
    service: service, before: Exposure(units: .whole(1_000), crashed: .whole(10)),
    after: Exposure(units: .whole(1_000), crashed: .whole(0)),
    groups: [], pendingReports: 1)
  func looked(isBaseline: Bool = false, hours: Int64) -> (verdict: Verdict?, pendingReports: Int) {
    switch look(
      isBaseline: isBaseline, deployedAt: deployedAt, now: at(hours: hours), windows: pending)
    {
    case .wait(_, let evidence, _): (nil, evidence.pendingReports)
    case .decide(let verdict, let evidence, _): (verdict, evidence.pendingReports)
    }
  }
  #expect(looked(hours: 2) == (nil, 1))
  #expect(looked(hours: 24 * 14) == (.pass, 1))
  #expect(looked(isBaseline: true, hours: 1) == (.inconclusive(reason: .baseline), 1))
}

@Test func aReleaseComparedWithTooFewSessionsBeforeIsNoPass() {
  let few = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 2),
    windows: windows(before: (99, 0), after: (300, 30)))
  #expect(verdict(few) == .inconclusive(reason: .tooFewBefore))
  let enough = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 2),
    windows: windows(before: (1_000, 10), after: (300, 2)))
  #expect(verdict(enough) == .pass)
}

@Test func aWindowWithUnsymbolicatedErrorsNeverPasses() {
  let lacked = Unsymbolicated(errors: 2, missing: [DebugID(kind: .elf, id: "ab")])
  func decided(before: (Int, Int), after: (Int, Int), groups: [GroupCount] = []) -> Look {
    var windows = windows(before: before, after: after, groups: groups)
    windows.unsymbolicated = lacked
    return look(isBaseline: false, deployedAt: deployedAt, now: at(hours: 2), windows: windows)
  }
  // every other rule would pass it
  let clean = decided(before: (1_000, 10), after: (300, 2))
  #expect(verdict(clean) == .inconclusive(reason: .unsymbolicated))
  guard case .decide(_, let evidence, _) = clean else { return }
  #expect(evidence.unsymbolicated == lacked)
  // what the rules do find stands, and so does a reason that already keeps it from passing
  let regressed = decided(
    before: (1_000, 10), after: (300, 2), groups: [group(1, isNew: true, before: 0, after: 1)])
  #expect(verdict(regressed) == .regressed)
  #expect(
    verdict(decided(before: (99, 0), after: (300, 2))) == .inconclusive(reason: .tooFewBefore))
}

/// Sessions or crashes: `sampled` of them, standing for `estimated`.
func counted(sampled: Int, estimated: Double) -> Counted {
  Counted(sampled: Sampled(records: sampled), estimated: Estimated(weight: estimated))
}

/// crash_rate reads the sampled installs' sessions and their crashes, one population (6.3): here the window after was
/// sampled at a quarter, so its 10 crashes sampled stand for 40, which against the sessions sampled would read as
/// a rise.
@Test func theCrashRateReadsTheSessionsAndCrashesSampled() {
  let quarterAfter = Windows(
    service: service,
    before: Exposure(
      units: counted(sampled: 1_000, estimated: 1_000),
      crashed: counted(sampled: 10, estimated: 10)),
    after: Exposure(
      units: counted(sampled: 1_000, estimated: 4_000),
      crashed: counted(sampled: 10, estimated: 40)), groups: [])
  let quarterLook = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15), windows: quarterAfter)
  #expect(regressions(quarterLook).isEmpty)
  #expect(verdict(quarterLook) == .pass)
  // 30 crashes sampled over the same 1,000 sessions sampled are a rise, though those sessions stand for 4,000
  let risen = Windows(
    service: service, before: quarterAfter.before,
    after: Exposure(
      units: counted(sampled: 1_000, estimated: 4_000),
      crashed: counted(sampled: 30, estimated: 120)), groups: [])
  let risenLook = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15), windows: risen)
  #expect(regressions(risenLook).map(\.subject) == [.crashRate(service: service)])
  // too few sessions were sampled after, at the deadline, however many they stand for
  let fewAfter = Windows(
    service: service, before: quarterAfter.before,
    after: Exposure(
      units: counted(sampled: 99, estimated: 396), crashed: counted(sampled: 30, estimated: 120)),
    groups: [])
  let fewAfterLook = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15), windows: fewAfter)
  #expect(regressions(fewAfterLook).isEmpty)
  #expect(verdict(fewAfterLook) == .inconclusive(reason: .deadline))
  // too few sessions were sampled before, however many they stand for
  let fewSampled = Windows(
    service: service,
    before: Exposure(
      units: counted(sampled: 99, estimated: 396), crashed: counted(sampled: 0, estimated: 0)),
    after: Exposure(
      units: counted(sampled: 1_000, estimated: 1_000),
      crashed: counted(sampled: 30, estimated: 30)), groups: [])
  let fewLook = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15), windows: fewSampled)
  #expect(regressions(fewLook).isEmpty)
  #expect(verdict(fewLook) == .inconclusive(reason: .tooFewBefore))
}

/// A server sends no crash and has no session: its exposure is root operations, and no rule reads a crash in them.
@Test func aServersVerdictReadsNoCrashRate() {
  func subjects(_ kind: ServiceKind) -> [FindingSubject] {
    let look = look(
      WatchedDeploy(at: deployedAt, kind: kind, isBaseline: false, replacedAt: nil),
      now: at(hours: 24 * 14), windows: windows(before: (1_000, 0), after: (1_000, 50)))
    return regressions(look).map(\.subject)
  }
  #expect(subjects(.app) == [.crashRate(service: service)])
  #expect(subjects(.server) == [])
}

/// error_rate's count is whole, as every problem is sent, so its exposure is the estimated sessions: a quarter of the
/// window after's sessions were sampled, and its 10 events are the rate before, not four times it.
@Test func anErrorRateReadsTheEstimatedSessions() {
  let quarterAfter = Windows(
    service: service,
    before: Exposure(
      units: counted(sampled: 1_000, estimated: 1_000),
      crashed: counted(sampled: 0, estimated: 0)),
    after: Exposure(
      units: counted(sampled: 250, estimated: 1_000), crashed: counted(sampled: 0, estimated: 0)),
    groups: [group(1, before: 10, after: 10)])
  let quarterLook = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15), windows: quarterAfter)
  #expect(regressions(quarterLook).isEmpty)
  let risen = Windows(
    service: service, before: quarterAfter.before, after: quarterAfter.after,
    groups: [group(1, before: 10, after: 40)])
  let risenLook = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15), windows: risen)
  #expect(
    regressions(risenLook).map(\.subject) == [.group(id: GroupID(rawValue: 1), rule: .errorRate)])
}

/// The sessions a release waits for are counted as sampled, from the crash rate of what was sampled before.
@Test func aReleaseWaitsForSessionsSampled() {
  let before = Exposure(
    units: counted(sampled: 1_000, estimated: 4_000), crashed: counted(sampled: 9, estimated: 36)
  )
  #expect(sessionsToDecide(before: before) == Sampled(records: 250))
  // too few were sampled before to give a rate, however many they stand for
  let fewBefore = Exposure(
    units: counted(sampled: 99, estimated: 396), crashed: counted(sampled: 0, estimated: 0))
  #expect(sessionsToDecide(before: fewBefore) == minSessions)
  // at the deadline, 100 sessions sampled of the 250 that decide are no pass, though they stand for 400
  let short = Windows(
    service: service,
    before: Exposure(
      units: counted(sampled: 1_000, estimated: 1_000),
      crashed: counted(sampled: 10, estimated: 10)),
    after: Exposure(
      units: counted(sampled: 100, estimated: 400), crashed: counted(sampled: 0, estimated: 0)),
    groups: [])
  let shortLook = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 15), windows: short)
  #expect(verdict(shortLook) == .inconclusive(reason: .deadline))
  let windows = Windows(
    service: service, before: before,
    after: Exposure(
      units: counted(sampled: 249, estimated: 996), crashed: counted(sampled: 0, estimated: 0)),
    groups: [])
  let waiting = look(isBaseline: false, deployedAt: deployedAt, now: at(hours: 2), windows: windows)
  #expect(verdict(waiting) == nil)
}

/// `runs` runs of an operation sampled, `failed` of them failed or past the budget, each weighing `weight` and taking
/// `milliseconds`.
func counts(_ runs: Int, failed: Int = 0, milliseconds: Int64 = 100, weight: Double = 1)
  -> OperationCounts
{
  var durations = DurationHistogram()
  durations.add(
    Estimated(weight: Double(runs) * weight), toBucket: durationBucket(of: milliseconds * 1_000))
  return OperationCounts(
    count: Counted(
      sampled: Sampled(records: runs), estimated: Estimated(weight: Double(runs) * weight)),
    failed: Sampled(records: failed), problems: WholeCount(problems: failed), durations: durations)
}

/// An app's operation, whose one origin is its own service.
func operation(_ name: String = "checkout", before: OperationCounts, after: OperationCounts)
  -> OperationWindow
{
  byOrigin(name, [(service, before, after)], before: before, after: after)
}

/// An operation's windows with each origin's counts, every rate held 1.
func byOrigin(
  _ name: String, _ origins: [(ServiceID, before: OperationCounts, after: OperationCounts)],
  before: OperationCounts, after: OperationCounts, leastRate: SamplingRate = .whole
) -> OperationWindow {
  func runs(_ counts: OperationCounts) -> OriginRuns {
    OriginRuns(count: counts.count, failed: counts.failed)
  }
  return OperationWindow(
    name: name, before: before, after: after,
    origins: origins.map {
      OriginWindow(
        before: runs($0.before),
        after: OriginSeen(origin: $0.0, runs: runs($0.after), leastRate: leastRate))
    })
}

/// The rules a verdict finds of one operation, over 1,000 sessions before and `sessions` after.
func operationRules(_ window: OperationWindow, sessions: Int = 1_000) -> [OperationRule] {
  var windows = windows(before: (1_000, 10), after: (sessions, 0))
  windows.operations = [window]
  let look = look(
    isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 14), windows: windows)
  return regressions(look).compactMap {
    if case .operation(_, window.name, let rule) = $0.subject { rule } else { nil }
  }
}

@Test func aRisenFailureRateOpensFailureRate() {
  let before = counts(1_000, failed: 9)
  // 9 of 1,000 predict, +1 smoothed, 10
  #expect(
    operationRules(operation(before: before, after: counts(1_000, failed: 25))) == [.failureRate])
  #expect(operationRules(operation(before: before, after: counts(1_000, failed: 19))) == [])
  // more runs that fail as often are no rise
  #expect(operationRules(operation(before: before, after: counts(5_000, failed: 60))) == [])
  // one not there before predicts by no share of its own: its failures are the daily pass's
  #expect(operationRules(operation(before: .none, after: counts(1_000, failed: 25))) == [])
}

/// Each origin's share of failures is its own (6.3): ten times the runs from the origin that always failed more is no
/// rise, though the operation's failures over its runs went from a fiftieth to a tenth.
@Test func eachOriginPredictsItsOwnFailures() {
  let app = ServiceID(rawValue: 2)
  let window = byOrigin(
    "GET /cart",
    [
      (service, counts(1_000, failed: 2), counts(1_000, failed: 2)),
      (app, counts(100, failed: 20), counts(1_000, failed: 198)),
    ], before: counts(1_100, failed: 22), after: counts(2_000, failed: 200))
  #expect(operationRules(window) == [])
}

/// What `failureRate` found of an operation, nil where it found nothing.
func risenFailures(_ operation: OperationWindow) -> Risen<Sampled>? {
  if case .failureRate(_, let risen, _) = failureRate(operation, service: service) {
    risen
  } else {
    nil
  }
}

/// A client's first day, or the deploy that begins to follow the apps' `vigil=` entries: runs of an origin with none before
/// are predicted by the operation's share, so they hide no rise of the others'.
@Test func aNewOriginIsPredictedByTheOperationsShare() throws {
  let app = ServiceID(rawValue: 2)
  func found(own: Int, ownFailed: Int, app appRuns: Int, appFailed: Int) -> Risen<Sampled>? {
    risenFailures(
      byOrigin(
        "GET /cart",
        [
          (service, counts(1_000, failed: 4), counts(own, failed: ownFailed)),
          (app, .none, counts(appRuns, failed: appFailed)),
        ], before: counts(1_000, failed: 4),
        after: counts(own + appRuns, failed: ownFailed + appFailed)))
  }
  let risen = try #require(found(own: 1_000, ownFailed: 40, app: 100, appFailed: 0))
  // 4 of 1,000 over 1,100 runs, and with one failure more among those before
  #expect(abs(risen.unsmoothed.count - 4.4) < 1e-9)
  #expect(abs(risen.expected.count - 5.5) < 1e-9)
  // the client's own runs are held to that share too
  #expect(found(own: 1_000, ownFailed: 4, app: 100, appFailed: 20) != nil)
  #expect(found(own: 1_000, ownFailed: 4, app: 100, appFailed: 3) == nil)
  // every run moved to the app's origin
  #expect(found(own: 0, ownFailed: 0, app: 1_000, appFailed: 40) != nil)
  #expect(found(own: 0, ownFailed: 0, app: 1_000, appFailed: 4) == nil)
}

/// A cost of the share drawn toward the operation's (server/SPEC.md 6.4): an origin that always failed more, of which
/// fewer runs than `runsDrawnFromTheWhole` were sampled before, is found risen though each of its runs fails as often as
/// it did. One with more is not.
@Test func anOriginOfAFewRunsBeforeThatAlwaysFailedMoreReadsAsARise() throws {
  func found(before: (Int, failed: Int), after: (Int, failed: Int)) -> Risen<Sampled>? {
    risenFailures(
      byOrigin(
        "GET /cart",
        [
          (service, counts(1_000, failed: 4), counts(1_000, failed: 4)),
          (
            ServiceID(rawValue: 2), counts(before.0, failed: before.failed),
            counts(after.0, failed: after.failed)
          ),
        ], before: counts(1_000 + before.0, failed: 4 + before.failed),
        after: counts(1_000 + after.0, failed: 4 + after.failed)))
  }
  // 1 run in 5 fails on both sides, and its rate went from 0.01 to 1
  let rateRaised = try #require(found(before: (5, failed: 1), after: (500, failed: 100)))
  #expect(abs(rateRaised.expected.count - 40.5) < 0.05)
  #expect(rateRaised.after == Sampled(records: 104))
  // no rate changed, and it ran more: 5 in 9 fail on both sides
  let ranMore = try #require(found(before: (9, failed: 5), after: (1_000, failed: 556)))
  #expect(abs(ranMore.expected.count - 273.9) < 0.05)
  #expect(ranMore.after == Sampled(records: 560))
  #expect(found(before: (20, failed: 4), after: (500, failed: 100)) == nil)
}

/// The 1 added to the operation's count before is in what a rise is found against and not in the rate before itself; and
/// an origin with ten runs before, of which none failed, predicts half the operation's share and not none.
@Test func aRegressionHoldsTheRateBeforeWithoutWhatItsRuleAdded() {
  let window = byOrigin(
    "GET /cart",
    [
      (service, counts(1_000, failed: 10), counts(1_000, failed: 10)),
      (ServiceID(rawValue: 2), counts(10), counts(1_000, failed: 240)),
    ], before: counts(1_010, failed: 10), after: counts(2_000, failed: 250))
  guard case .failureRate(_, let found, let origins) = failureRate(window, service: service) else {
    Issue.record("no failure rate is found of 250 failures of 2,000 runs where 10 of 1,010 failed")
    return
  }
  // 10.0 of the first, its 10 of 1,000 drawn toward 10 of 1,010, and 4.95 of the second, half of 10 of 1,010
  #expect(abs(found.unsmoothed.count - 14.9495) < 1e-4)
  // and 1 of 1,010 over the 2,000
  #expect(abs(found.expected.count - 16.9297) < 1e-4)
  // by which its fix is judged
  #expect(origins == window.origins)
  #expect(
    crashRate(windows(before: (1_000, 10), after: (2_000, 100))) == [
      .crashRate(
        service: service,
        risen: Risen(
          before: Sampled(records: 10), after: Sampled(records: 100), expected: Expected(count: 22),
          unsmoothed: Expected(count: 20), over: Sampled(records: 2_000)))
    ])
  let events = windows(
    before: (1_000, 0), after: (2_000, 0), groups: [group(1, before: 10, after: 100)])
  #expect(
    errorRates(events) == [
      .errorRate(
        group: GroupID(rawValue: 1),
        risen: Risen(
          before: WholeCount(problems: 10), after: WholeCount(problems: 100),
          expected: Expected(count: 22), unsmoothed: Expected(count: 20),
          over: Estimated(weight: 2_000)))
    ])
}

/// A server's runs are compared by the day, each origin's at the rate it is sampled at now, and only over a whole day:
/// its night and its day differ by more than half.
@Test func aServersVolumeIsJudgedOnAWholeWindowAlone() throws {
  let app = ServiceID(rawValue: 2)
  let tenth = try #require(SamplingRate(rawValue: 0.1))
  let hundredth = try #require(SamplingRate(rawValue: 0.01))
  func found(
    _ origins: [(ServiceID, before: OperationCounts, after: OperationCounts)],
    after: Int = 10, leastRate: SamplingRate = .whole, holdsAWholeDay: Bool = true
  ) -> Regression? {
    var windows = windows(before: (2_000, 0), after: (2_000, 0))
    windows.holdsAWholeDay = holdsAWholeDay
    windows.operations = [
      byOrigin(
        "GET /cart", origins, before: counts(100), after: counts(after), leastRate: leastRate)
    ]
    return operationRegressions(windows, of: .server).first
  }
  func seen(_ found: Regression?) -> Sampled? {
    if case .dailyVolume(_, _, let after, _, _) = found { after } else { nil }
  }
  let runs = { (count: Int) in OriginRuns(count: .whole(count), failed: .zero) }
  #expect(
    found([(app, counts(100), counts(10))])
      == .dailyVolume(
        operation: OperationName(service: service, name: "GET /cart"),
        before: Sampled(records: 100), after: Sampled(records: 10), expected: Expected(count: 100),
        days: [
          OriginWindow(
            before: runs(100), after: OriginSeen(origin: app, runs: runs(10), leastRate: .whole))
        ]))
  #expect(found([(app, counts(100), counts(90))]) == nil)
  // a window the next deploy cut, or a release rolled back
  #expect(found([(app, counts(100), counts(10))], holdsAWholeDay: false) == nil)
  // a lowered rate alone is no fall: none came, or two did before every process had it
  #expect(found([(app, counts(100), .none)]) != nil)
  #expect(found([(app, counts(100), .none)], leastRate: tenth) == nil)
  #expect(found([(app, counts(100), counts(2))], leastRate: hundredth) == nil)
  // nor is a raised one: the one record of a hundredth stands for a hundred runs, and shows one
  let one = OperationCounts(
    count: Counted(sampled: Sampled(records: 1), estimated: Estimated(weight: 100)),
    failed: .zero, problems: .zero, durations: DurationHistogram())
  #expect(found([(app, one, counts(20))]) == nil)
  // a new app's runs hide no fall of the server's own
  #expect(
    seen(found([(service, counts(100), counts(10)), (app, .none, counts(400))], after: 410))
      == Sampled(records: 10))
  // nor do those of one that had a run before
  #expect(
    seen(found([(service, counts(100), counts(10)), (app, counts(1), counts(400))], after: 410))
      == Sampled(records: 11))
  // a rate raised in the days before hides none: some processes may still send at a tenth, and both days are read at it
  #expect(
    seen(found([(app, counts(1_000), counts(200))], after: 200, leastRate: tenth))
      == Sampled(records: 20))
  // where a day back at the level before, a little under it, would not show the return, none is found
  #expect(found([(app, counts(40), .none)]) != nil)
  #expect(found([(app, counts(39), .none)]) == nil)
  #expect(found([(app, counts(66), counts(33))], after: 33) != nil)
  #expect(found([(app, counts(60), counts(30))], after: 30) == nil)
  // an operation that stopped is found by the runs of all its origins, too few of one to show its fall among them
  #expect(
    found([(service, counts(30), .none), (app, counts(19), .none)], after: 0) != nil)
  #expect(
    found([(service, counts(39), .none), (app, counts(19), .none)], after: 0) != nil)
  // nor where it is the few runs of one origin that went, beside another's
  #expect(
    found([(service, counts(30), .none), (app, counts(10), counts(10))], after: 10) == nil)
}

@Test func aSlowerP95OpensDuration() {
  func rules(_ before: OperationCounts, _ after: OperationCounts) -> [OperationRule] {
    operationRules(operation(before: before, after: after)).filter { $0 != .volume }
  }
  #expect(rules(counts(500, milliseconds: 100), counts(500, milliseconds: 400)) == [.duration])
  #expect(rules(counts(500, milliseconds: 100), counts(500, milliseconds: 120)) == [])
  #expect(rules(counts(500, milliseconds: 400), counts(500, milliseconds: 100)) == [])
  // fewer than 200 on a side are no percentile
  #expect(rules(counts(199, milliseconds: 100), counts(500, milliseconds: 400)) == [])
  #expect(rules(counts(500, milliseconds: 100), counts(199, milliseconds: 400)) == [])
}

@Test func anOperationReachedLessOpensVolume() {
  func rules(_ before: Int, _ after: Int, sessions: Int = 1_000) -> [OperationRule] {
    operationRules(operation(before: counts(before), after: counts(after)), sessions: sessions)
  }
  #expect(rules(100, 10) == [.volume])
  // gone altogether, it has no row after
  #expect(rules(100, 0) == [.volume])
  #expect(rules(100, 51) == [])
  #expect(rules(19, 0) == [])
  // half the sessions reach it half as often
  #expect(rules(100, 50, sessions: 500) == [])
  // under minSessions neither side says how often it is reached
  #expect(rules(1_000, 0, sessions: 99) == [])
  var windows = windows(before: (99, 0), after: (1_000, 0))
  windows.operations = [operation(before: counts(1_000), after: counts(0))]
  #expect(operationRegressions(windows, of: .app) == [])
}

/// Which names are past the cap changes with what arrives, so what moved in their one count is no operation's change.
@Test func theNamesPastTheCapAreJudgedByNoDeploy() {
  let after = counts(1_000, failed: 500, milliseconds: 4_000)
  #expect(
    operationRules(operation(otherOperations, before: counts(1_000), after: after)) == [])
  #expect(
    operationRules(operation(before: counts(1_000), after: after)) == [.failureRate, .duration])
}

/// What an app does in 10,000 sessions before and after, seen at rates of 1, a tenth, and a tenth after 1 before:
/// 2 % of 10,000 runs fail. Unchanged it opens nothing at any rate, and a tripled failure rate is found at each; only
/// the sessions a verdict waits for take ten times as many launches at a tenth.
@Test func aLowerRateDecidesLaterAndOpensNothingFalse() {
  func window(sessions: Int, failedOf1000: Int, rate: Double) -> (Exposure, OperationCounts) {
    func sampled(_ whole: Int) -> Int { Int(holding: Double(whole) * rate) }
    let runs = sessions
    let failed = runs * failedOf1000 / 1_000
    var seen = counts(sampled(runs), failed: sampled(failed), weight: 1 / rate)
    // every failure is sent, from installs outside the sample too
    seen.problems = WholeCount(problems: failed)
    let exposure = Exposure(
      units: Counted(
        sampled: Sampled(records: sampled(sessions)),
        estimated: Estimated(weight: Double(sessions))), crashed: .whole(0))
    return (exposure, seen)
  }
  func rules(rateBefore: Double, rateAfter: Double, failedOf1000: Int) -> [OperationRule] {
    let (sessionsBefore, before) = window(sessions: 10_000, failedOf1000: 20, rate: rateBefore)
    let (sessionsAfter, after) = window(
      sessions: 10_000, failedOf1000: failedOf1000, rate: rateAfter)
    let look = look(
      isBaseline: false, deployedAt: deployedAt, now: at(hours: 24 * 14),
      windows: Windows(
        service: service, before: sessionsBefore, after: sessionsAfter, groups: [],
        operations: [operation(before: before, after: after)]))
    return regressions(look).compactMap {
      if case .operation(_, _, let rule) = $0.subject { rule } else { nil }
    }
  }
  for (before, after) in [(1, 1), (0.1, 0.1), (1, 0.1), (0.1, 1)] {
    #expect(
      rules(rateBefore: before, rateAfter: after, failedOf1000: 20) == [], "\(before) \(after)")
    #expect(
      rules(rateBefore: before, rateAfter: after, failedOf1000: 60) == [.failureRate],
      "\(before) \(after)")
  }
  func isDecided(sessions: Int, rate: Double) -> Bool {
    let (before, _) = window(sessions: 10_000, failedOf1000: 20, rate: rate)
    let (after, _) = window(sessions: sessions, failedOf1000: 20, rate: rate)
    return mayDecide(
      deployed, now: at(hours: 2),
      windows: Windows(service: service, before: before, after: after, groups: []))
  }
  #expect(isDecided(sessions: 5_000, rate: 1))
  #expect(!isDecided(sessions: 5_000, rate: 0.1))
}

/// A rule of a look has room for so many subjects that findings name, half of it for the crashes and hangs of a rule of
/// groups and half for the logged errors. Those a finding names already meet it whatever their count, and take their
/// places; the most counted of the others open one, and of as many the first given.
@Test func aRuleOpensTheMostCountedWhileItHasRoom() {
  func new(_ id: Int64, _ events: Int) -> Regression {
    .newError(
      group: GroupID(rawValue: id), events: WholeCount(problems: events),
      over: Estimated(weight: 1))
  }
  func slower(_ name: String, _ runs: Int) -> Regression {
    .duration(
      operation: OperationName(service: service, name: name), p95BeforeMicroseconds: 1,
      p95AfterMicroseconds: 9, runs: Sampled(records: runs))
  }
  // 1 and 2 are crashes with a finding, 3 to 24 ones with none, and 24 was met the most; those past 100 are logged errors,
  // each met more than any crash
  let crashes = [new(1, 1), new(2, 1)] + (3...23).map { new($0, 5) } + [new(24, 6)]
  let logged = (1...Int64(maxNamedOfAGroupKind) + 3).map { new(100 + $0, 1_000 - Int($0)) }
  let slow = (1...maxNamedOfARule + 1).map { slower("\($0)", $0) }
  func known(_ regression: Regression, named: [Int64]) -> KnownSubject {
    guard case .group(let group, _) = regression.subject else {
      return KnownSubject(kind: .operation, isNamed: false)
    }
    return KnownSubject(
      kind: group.rawValue > 100 ? .loggedError : .crashOrHang,
      isNamed: named.contains(group.rawValue))
  }
  let unread = NewErrorsLeftOut(crashesAndHangs: 40, loggedErrors: 500)
  let settling = Settling(slow + logged + crashes, unread: unread) { known($0, named: [1, 2]) }
  let room = maxNamedOfAGroupKind - 2
  #expect(
    settling.named
      == [new(1, 1), new(2, 1), new(24, 6)] + (3..<3 + Int64(room) - 1).map { new($0, 5) }
      + logged.prefix(maxNamedOfAGroupKind) + slow.dropFirst().reversed())
  #expect(
    settling.leftOut == (3 + Int64(room) - 1...23).map { new($0, 5) } + logged.suffix(3)
      + [slow[0]])
  let crashesLeft = 40 + crashes.count - maxNamedOfAGroupKind
  #expect(
    settling.newErrorsLeftOut == NewErrorsLeftOut(crashesAndHangs: crashesLeft, loggedErrors: 503))
  #expect(
    settling.asFound.counts == [
      RuleCount(
        rule: .newError, found: crashes.count + logged.count + 540, leftOut: crashesLeft + 503),
      RuleCount(rule: .duration, found: slow.count, leftOut: 1),
    ])
  #expect(settling.asFound.regressions == settling.named + settling.leftOut)
  // a rule of groups that are not new parts its places the same
  func risen(_ id: Int64, _ events: Int) -> Regression {
    .errorRate(
      group: GroupID(rawValue: id),
      risen: Risen(
        before: .zero, after: WholeCount(problems: events), expected: Expected(count: 1),
        unsmoothed: Expected(count: 0), over: Estimated(weight: 1)))
  }
  let louder = (1...Int64(maxNamedOfAGroupKind) + 1).map { risen(100 + $0, 1_000 - Int($0)) }
  let rates = Settling(louder + [risen(1, 5)], unread: .none) { known($0, named: []) }
  #expect(rates.named == [risen(1, 5)] + louder.dropLast())
  #expect(rates.leftOut == louder.suffix(1))
  // a rule whose every subject has a finding leaves none out, however many
  let all = Settling(crashes, unread: .none) { known($0, named: Array(1...24)) }
  #expect(
    all.named == crashes.suffix(1) + crashes.dropFirst(2).dropLast() + crashes.prefix(2))
  #expect(all.leftOut.isEmpty)
}
