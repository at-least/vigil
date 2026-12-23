import Domain
import Testing

@testable import Findings

let now = Timestamp(rawValue: 1_765_400_000_000_000)
let agent = TokenName(rawValue: "daily-agent")
let commit = CommitSHA(rawValue: "c9c9c9c")
let group = GroupID(rawValue: 1)

@Test func eachStateMovesOrIsRefusedByEachEvent() throws {
  let fixed = FindingState.fixed(commit: commit, declaredAt: now, by: agent)
  let verified = FindingState.verified(byDeploy: DeployID(rawValue: 4), at: now)
  let dismissed = FindingState.dismissed(reason: "a tester's device", by: agent, at: now)
  #expect(try next(.open, .fix(commit: commit, by: agent), now: now) == fixed)
  #expect(try next(fixed, .verify(byDeploy: DeployID(rawValue: 4)), now: now) == verified)
  #expect(try next(fixed, .recur, now: now) == .open)
  #expect(try next(.open, .recur, now: now) == .open)
  #expect(try next(.open, .verify(byDeploy: DeployID(rawValue: 4)), now: now) == .open)
  #expect(
    try next(verified, .dismiss(reason: "a tester's device", by: agent), now: now) == dismissed)
  #expect(try next(dismissed, .reopen, now: now) == .open)
  #expect(try next(dismissed, .fix(commit: commit, by: agent), now: now) == fixed)
  #expect(throws: Refusal.fixOfAVerifiedFinding) {
    try next(verified, .fix(commit: commit, by: agent), now: now)
  }
  #expect(throws: Refusal.reopenOfAFindingNotDismissed) {
    try next(.open, .reopen, now: now)
  }
  #expect(throws: Refusal.dismissalOfADismissedFinding) {
    try next(dismissed, .dismiss(reason: "again", by: agent), now: now)
  }
}

func evidence(
  _ subject: FindingSubject, before: Int = 1, after: Int, expected: Double,
  exposure: Counted = .whole(100)
) -> FindingEvidence {
  .regression(
    Regression(
      subject: subject, before: before, after: after, expected: expected,
      // the 1 a rule adds to the count before, taken out of it
      unsmoothed: expected * Double(before) / Double(before + 1), exposure: exposure,
      basis: oneOrigin(subject, before: before, after: after, expected: expected, exposure)),
    deploy: DeployID(rawValue: 2))
}

/// A failure rate's basis, the app's own runs alone: as many before as made its rule expect `expected`.
func oneOrigin(
  _ subject: FindingSubject, before: Int, after: Int, expected: Double, _ exposure: Counted
) -> RegressionBasis {
  guard case .operation(let service, _, .failureRate) = subject else { return .exposure }
  let ran = expected > 0 ? Int(holding: exposure.sampled.amount * Double(before + 1) / expected) : 0
  return .origins([
    OriginWindow(
      before: ran == 0
        ? .none : OriginRuns(count: .whole(ran), failed: Sampled(records: before)),
      after: OriginSeen(
        origin: service, runs: OriginRuns(count: exposure, failed: Sampled(records: after)),
        leastRate: .whole))
  ])
}

/// An app's operation in the window that judges its fix: one origin, the app's own.
func seen(_ operation: OperationCounts) -> SubjectSeen {
  SubjectSeen(
    operation: operation,
    origins: [
      OriginSeen(
        origin: ServiceID(rawValue: 1),
        runs: OriginRuns(count: operation.count, failed: operation.failed), leastRate: .whole)
    ])
}

/// Sessions or crashes: `sampled` of them, standing for `estimated`.
func counted(sampled: Int, estimated: Double) -> Counted {
  Counted(sampled: Sampled(records: sampled), estimated: Estimated(weight: estimated))
}

/// A fix's window after is read by each rule's own population: an error rate's group events against the estimated
/// sessions, a crash rate's crashes against the sessions sampled, and the sessions that verify it, sampled.
@Test func aFixIsJudgedByItsRulesPopulation() {
  // found at 10 events in 100 sessions, from 2; the window after was sampled at a tenth
  let rate = evidence(.group(id: group, rule: .errorRate), after: 10, expected: 2)
  let tenth = Exposure(
    units: counted(sampled: 100, estimated: 1_000), crashed: counted(sampled: 0, estimated: 0))
  // over the sessions sampled 10 events would be expected, too few to judge it on
  #expect(judgeFix(rate, after: tenth, groupEvents: 9) == .verified)
  #expect(judgeFix(rate, after: tenth, groupEvents: 90) == .recurred)
  let crashes = evidence(.crashRate(service: ServiceID(rawValue: 1)), after: 20, expected: 5)
  func crashed(_ sampled: Int) -> Exposure {
    Exposure(
      units: counted(sampled: 200, estimated: 2_000),
      crashed: counted(sampled: sampled, estimated: Double(sampled * 10)))
  }
  // 8 crashes sampled are a fifth; they stand for 80, which the sessions sampled would read as a return
  #expect(judgeFix(crashes, after: crashed(8), groupEvents: 0) == .verified)
  // 40 over 200 sessions sampled are the rate it was opened at, though the sessions stand for 2,000
  #expect(judgeFix(crashes, after: crashed(40), groupEvents: 0) == .recurred)
  // 99 sessions sampled, standing for 990: too few to verify
  #expect(
    judgeFix(
      rate,
      after: Exposure(
        units: counted(sampled: 99, estimated: 990), crashed: counted(sampled: 0, estimated: 0)),
      groupEvents: 0)
      == .waiting)
  // a dismissed error rate reopens only above its rate, scaled by the estimated sessions
  let again = Regression(
    subject: .group(id: group, rule: .errorRate), before: 1, after: 40, expected: 1, unsmoothed: 1,
    exposure: counted(sampled: 100, estimated: 1_000), basis: .exposure)
  #expect(afterDismissal(of: rate, regression: again) == .note)
}

let loggedErrorsGroup = FindingSubject.group(id: group, rule: .newError)

/// What a logged error's rate was opened at is all its fix is judged by: a site that logs is never gone for certain, and
/// its rate under a fifth of that is a fix.
@Test func aRateFindingIsVerifiedUnderAFifthOfItsOpenedRate() {
  // 10 events in 100 sessions, 50 predicted in 500: a fifth is 10
  let opened = evidence(loggedErrorsGroup, after: 10, expected: 0)
  func judged(_ events: Int, sessions: Int = 500) -> FixJudgment {
    judgeFix(
      opened, after: Exposure(units: .whole(sessions), crashed: .whole(0)), groupEvents: events,
      outcome: .loggedError)
  }
  #expect(judged(10) == .verified)
  // a rate at the bound is above it half the time: 11 to 15 where 10 are expected tell neither, 16 are a recurrence
  #expect(judged(11) == .waiting)
  #expect(judged(15) == .waiting)
  #expect(judged(16) == .recurred)
  // 2 in 100 are a fifth exactly, and 12 events of one rate divide so one time in fifty: no fall is shown yet
  #expect(judged(2, sessions: 100) == .waiting)
  #expect(judged(4, sessions: 200) == .verified)
  #expect(judged(0, sessions: 100) == .verified)
  #expect(judged(0, sessions: 99) == .waiting)
  // a count no fixed rate makes is a recurrence however few the sessions
  #expect(judged(60, sessions: 120) == .recurred)
  // an untracked one's rate is its week's events over its service's sessions
  let week = FindingEvidence.untracked(
    Untracked(
      subject: .group(group, installs: GroupInstalls(installs: 1, isAtLeast: false)), events: 10,
      exposure: .whole(100), from: now, to: now))
  let quiet = Exposure(units: .whole(500), crashed: .whole(0))
  #expect(judgeFix(week, after: quiet, groupEvents: 10, outcome: .loggedError) == .verified)
  #expect(judgeFix(week, after: quiet, groupEvents: 16, outcome: .loggedError) == .recurred)
}

/// A rise from a level the service always had is fixed when it is back at that level, though that is no fifth of the
/// rate it was opened at.
@Test func aRiseIsVerifiedBackAtItsRateBefore() {
  let rise = evidence(.group(id: group, rule: .errorRate), before: 20, after: 40, expected: 21)
  let window = Exposure(units: .whole(100), crashed: .whole(0))
  #expect(judgeFix(rise, after: window, groupEvents: 20) == .verified)
  // a little above it may be chance
  #expect(judgeFix(rise, after: window, groupEvents: 25) == .waiting)
  #expect(judgeFix(rise, after: window, groupEvents: 40) == .recurred)
  // 4 before in as many sessions, 5 expected with the one added to smooth them: 40 in 1,000 are the rate before
  let small = evidence(.group(id: group, rule: .errorRate), before: 4, after: 15, expected: 5)
  let ten = Exposure(units: .whole(1_000), crashed: .whole(0))
  #expect(judgeFix(small, after: ten, groupEvents: 40) == .verified)
  #expect(judgeFix(small, after: ten, groupEvents: 45) == .waiting)
  // none before, over few sessions: the one added to smooth it is no rate a fix may keep, a fifth of 110 is
  let fromNone = evidence(
    .group(id: group, rule: .errorRate), before: 0, after: 110, expected: 50,
    exposure: .whole(5_000))
  let long = Exposure(units: .whole(5_000), crashed: .whole(0))
  #expect(judgeFix(fromNone, after: long, groupEvents: 22) == .verified)
  #expect(judgeFix(fromNone, after: long, groupEvents: 50) == .recurred)
}

/// A rare error opens a finding only where it happens to be seen, so the rate it was opened at may be many times the
/// true one, and a fix that changed nothing would fall far under it: the fewer its events, the more is asked to show a
/// fall.
@Test func aRateOpenedOnAnEventOrTwoIsVerifiedOnFarMoreSessions() {
  func judged(opened: Int, over: Int, _ events: Int, sessions: Int) -> FixJudgment {
    judgeFix(
      evidence(loggedErrorsGroup, before: 0, after: opened, expected: 0, exposure: .whole(over)),
      after: Exposure(units: .whole(sessions), crashed: .whole(0)), groupEvents: events,
      outcome: .loggedError)
  }
  // one event: one rate puts it in the first 300 of 30,000 sessions one time in a hundred
  #expect(judged(opened: 1, over: 300, 0, sessions: 29_600) == .waiting)
  #expect(judged(opened: 1, over: 300, 0, sessions: 29_800) == .verified)
  // two: a tenth squared
  #expect(judged(opened: 2, over: 300, 0, sessions: 2_690) == .waiting)
  #expect(judged(opened: 2, over: 300, 0, sessions: 2_710) == .verified)
  // five are settled by a release of a small app
  #expect(judged(opened: 5, over: 1_000, 0, sessions: 1_600) == .verified)
  // 2 in the first 8 sessions are no rate of a fourth a fix may be held to, nor one it fell from
  #expect(judged(opened: 2, over: 8, 5, sessions: 100) == .waiting)
  // a rate seen on few sessions allows a fix a fifth of it, as any
  #expect(judged(opened: 8, over: 10, 24, sessions: 300) == .verified)
}

/// Under `minSessions` sampled an estimate may be many times off, or nothing at all: a count over it shows neither.
@Test func anEstimateOfAFewSampledJudgesNothing() {
  let failing = FindingEvidence.untracked(
    Untracked(
      subject: .operation(service: ServiceID(rawValue: 1), name: "checkout"), events: 500,
      exposure: counted(sampled: 100, estimated: 1_000), from: now, to: now))
  // a problem from outside the sample, and no run sampled
  #expect(judgeFix(failing, runs(0, problems: 1)) == .waiting)
  #expect(judgeFix(failing, runs(3, problems: 0, weight: 100)) == .waiting)
  #expect(judgeFix(failing, runs(99, problems: 900, weight: 10)) == .waiting)
  #expect(judgeFix(failing, runs(100, problems: 900, weight: 10)) == .recurred)
  // what was sampled itself is counted, however few
  let sampled = evidence(checkout(.failureRate), after: 50, expected: 1)
  #expect(judgeFix(sampled, runs(20, failed: 18)) == .recurred)
}

/// A verdict is held back for a fix only while waiting can settle it: not once its subject is back, nor at a pace that
/// brings too few sessions by the deadline.
@Test func aVerdictWaitsForAFixItsWindowWillJudge() {
  // 2 in 100 sessions: 900 show that they are gone
  let logged = fixRule(
    of: evidence(loggedErrorsGroup, before: 0, after: 2, expected: 0), outcome: .loggedError)
  func waits(_ sessions: Int, events: Int = 0, elapsed: Double, rule: FixRule? = nil) -> Bool {
    isWorthWaitingFor(
      rule ?? logged, after: Exposure(units: .whole(sessions), crashed: .whole(0)),
      subject: SubjectSeen(groupEvents: WholeCount(problems: events)), elapsed: elapsed)
  }
  #expect(waits(451, elapsed: 0.5))
  #expect(!waits(449, elapsed: 0.5))
  #expect(!waits(901, elapsed: 0.5))
  // gone back to its rate by more than chance at one look, 6 where a fifth is 2: not at each of hundreds
  #expect(waits(500, events: 6, elapsed: 0.1))
  #expect(!waits(500, events: 12, elapsed: 0.1))
  // an estimate is waited on until enough of it is sampled, at its pace
  let crash = FixRule.anyEvent
  #expect(waits(51, elapsed: 0.5, rule: crash))
  #expect(!waits(49, elapsed: 0.5, rule: crash))
}

/// Both of the window's needs have a pace: enough estimated sessions at once, and too few of them sampled by the
/// deadline.
@Test func aFixIsWaitedForOnlyAtThePaceOfItsSampledSessionsToo() {
  let rule = fixRule(
    of: evidence(loggedErrorsGroup, before: 0, after: 10, expected: 0), outcome: .loggedError)
  func waits(sampled: Int) -> Bool {
    isWorthWaitingFor(
      rule,
      after: Exposure(
        units: counted(sampled: sampled, estimated: 5_000), crashed: .whole(0)),
      subject: SubjectSeen(), elapsed: 0.5)
  }
  #expect(waits(sampled: 50))
  #expect(!waits(sampled: 49))
}

/// A deploy that held the fix and had the fault all the same, where its window cannot judge the fix by the finding's
/// own rule: the finding its own look opened, its release registered late, and a regression of the same fault.
@Test func aDeployThatFoundTheFaultItselfReopensItsFix() {
  let deploy = DeployID(rawValue: 3)
  let found = evidence(checkout(.failureRate), after: 2, expected: 0)
  func judged(_ evidence: FindingEvidence, found rule: OperationRule?) -> FixJudgment {
    judgeFix(
      of: checkout(.failureRate), evidence: evidence, outcome: nil, by: deploy,
      seen: Evidence(
        service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
        after: Exposure(units: .whole(100), crashed: .whole(0)),
        unitsToDecide: Sampled(records: 100),
        regressions: rule.map {
          [
            Regression(
              subject: checkout($0), before: 1, after: 2, expected: 1, unsmoothed: 1,
              exposure: .whole(100), basis: .exposure)
          ]
        } ?? [], unsymbolicated: .none, pendingReports: 0),
      held: seen(runs(100)))
  }
  #expect(judged(found, found: nil) == .waiting)
  #expect(judged(found, found: .failureRate) == .recurred)
  // another fault of the operation is another finding's
  #expect(judged(found, found: .duration) == .waiting)
  let own = FindingEvidence.regression(
    Regression(
      subject: checkout(.failureRate), before: 0, after: 90, expected: 1, unsmoothed: 1,
      exposure: .whole(100),
      basis: oneOrigin(checkout(.failureRate), before: 0, after: 90, expected: 1, .whole(100))),
    deploy: deploy)
  #expect(judged(own, found: nil) == .recurred)
}

/// A weight no rate gives is said as the most a sentence holds, not trapped on.
@Test func anExposurePastAnIntIsSaidHeld() {
  let rule = fixRule(
    of: evidence(
      loggedErrorsGroup, before: 0, after: 1, expected: 0,
      exposure: counted(sampled: 100, estimated: 1e30)), outcome: .loggedError)
  #expect(
    exposureLacking(
      rule,
      after: Exposure(
        units: counted(sampled: 100, estimated: 1e20), crashed: counted(sampled: 0, estimated: 0)
      ), of: .server,
      subject: SubjectSeen())
      == .tooFewUnits(of: .server, have: .max, need: .max))
}

@Test func aRateThatDidNotFallIsARecurrence() {
  let window = Exposure(units: .whole(250), crashed: .whole(25))
  let rate = evidence(.group(id: group, rule: .errorRate), after: 10, expected: 0.5)
  #expect(judgeFix(rate, after: window, groupEvents: 25) == .recurred)
  // a half of it is no fix either
  #expect(judgeFix(rate, after: window, groupEvents: 12) == .recurred)
  let rise = evidence(
    .group(id: group, rule: .errorRate), before: 20, after: 40, expected: 21)
  #expect(judgeFix(rise, after: window, groupEvents: 100) == .recurred)
  let crashes = evidence(.crashRate(service: ServiceID(rawValue: 1)), after: 10, expected: 0.5)
  #expect(judgeFix(crashes, after: window, groupEvents: 0) == .recurred)
}

/// `runs` runs of an operation, each weighing `weight`: `failed` of them failed, `problems` in all however they came,
/// and each took `milliseconds`.
func runs(
  _ runs: Int, failed: Int = 0, problems: Int? = nil, milliseconds: Int64 = 100,
  weight: Double = 1
) -> OperationCounts {
  var durations = DurationHistogram()
  durations.add(
    Estimated(weight: Double(runs) * weight), toBucket: durationBucket(of: milliseconds * 1_000))
  return OperationCounts(
    count: Counted(
      sampled: Sampled(records: runs), estimated: Estimated(weight: Double(runs) * weight)),
    failed: Sampled(records: failed), problems: WholeCount(problems: problems ?? failed),
    durations: durations)
}

func checkout(_ rule: OperationRule) -> FindingSubject {
  FindingSubject.operation(service: ServiceID(rawValue: 1), name: "checkout", rule: rule)
}

/// A fix of an operation's finding, on a window of `sessions` sessions.
func judgeFix(_ found: FindingEvidence, _ operation: OperationCounts, sessions: Int = 100)
  -> FixJudgment
{
  judgeFix(
    fixRule(of: found, outcome: nil),
    seen: Evidence(
      service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
      after: Exposure(units: .whole(sessions), crashed: .whole(0)),
      unitsToDecide: Sampled(records: 100), regressions: [], unsymbolicated: .none,
      pendingReports: 0), subject: seen(operation))
}

/// Each rule's fix is judged by the rule's own count on its own least: the failures over the runs, the p95 and the runs
/// over the sessions, each against the window before the regression.
@Test func anOperationsFixIsJudgedByItsOwnRule() {
  // 10 of 100 runs failed, 1 expected: a fifth is 2 in 100
  let failing = evidence(checkout(.failureRate), after: 10, expected: 1)
  #expect(judgeFix(failing, runs(250, failed: 5)) == .verified)
  #expect(judgeFix(failing, runs(250, failed: 25)) == .recurred)
  #expect(judgeFix(failing, runs(99, failed: 0)) == .waiting)
  // the runs are what it is judged on, however few the sessions
  #expect(judgeFix(failing, runs(250, failed: 5), sessions: 10) == .verified)
  // failures from outside the sample are in no rate
  #expect(judgeFix(failing, runs(250, failed: 5, problems: 300)) == .verified)

  let slower = FindingEvidence.regression(
    Regression(
      subject: checkout(.duration), before: 100_000, after: 400_000, expected: 100_000,
      unsmoothed: 100_000,
      exposure: .whole(500), basis: .exposure), deploy: DeployID(rawValue: 2))
  #expect(judgeFix(slower, runs(200, milliseconds: 110)) == .verified)
  #expect(judgeFix(slower, runs(200, milliseconds: 400)) == .recurred)
  #expect(judgeFix(slower, runs(199, milliseconds: 400)) == .waiting)
  // one just past its rule's edge and unchanged is under it as often: 155 ms, then 140, is nearer it than 100
  let barely = FindingEvidence.regression(
    Regression(
      subject: checkout(.duration), before: 100_000, after: 155_000, expected: 100_000,
      unsmoothed: 100_000,
      exposure: .whole(500), basis: .exposure), deploy: DeployID(rawValue: 2))
  #expect(judgeFix(barely, runs(1_000, milliseconds: 140)) == .waiting)
  // the middle of the two as a ratio is 124.5 ms, and of their sum 127.5
  #expect(judgeFix(barely, runs(1_000, milliseconds: 125)) == .waiting)
  #expect(judgeFix(barely, runs(1_000, milliseconds: 110)) == .verified)
  // two p95s that near are told apart on more runs than one four times the other, and a worse one is back on as few
  #expect(judgeFix(barely, runs(999, milliseconds: 110)) == .waiting)
  #expect(judgeFix(barely, runs(200, milliseconds: 400)) == .recurred)
  #expect(judgeFix(slower, runs(200, milliseconds: 110), sessions: 10) == .verified)

  // 50 expected in 100 sessions, 5 ran; 40 expected need 80, and minSessions is more
  let unreached = evidence(checkout(.volume), after: 5, expected: 50)
  #expect(judgeFix(unreached, runs(45)) == .verified)
  #expect(judgeFix(unreached, runs(5)) == .recurred)
  #expect(judgeFix(unreached, runs(45), sessions: 99) == .waiting)
  #expect(judgeFix(unreached, runs(0), sessions: 99) == .waiting)
}

/// A release that still runs the operation as little as the one that opened its finding is no fix of it, though a short
/// window shows no fall by the rule: 1,000 runs predicted in 5,000 sessions, of which 400 ran.
@Test func aVolumeThatDidNotComeBackIsNotVerified() {
  let unreached = evidence(
    checkout(.volume), before: 1_000, after: 400, expected: 1_000, exposure: .whole(5_000))
  // 20 predicted, of which half would be under the rule's least: too few sessions to tell
  #expect(judgeFix(unreached, runs(20), sessions: 100) == .waiting)
  // 40 predicted
  for count in [21, 25] {
    #expect(judgeFix(unreached, runs(count), sessions: 200) == .waiting)
  }
  #expect(judgeFix(unreached, runs(16), sessions: 200) == .recurred)
  #expect(judgeFix(unreached, runs(34), sessions: 200) == .verified)
  // a fall found on few runs, 17 where 35 were predicted, is told from its return by more of them: one that is back
  // is waited for until it shows, and then verified though it runs a little under
  let few = evidence(checkout(.volume), before: 35, after: 17, expected: 35)
  func waits(_ count: Int, sessions: Int) -> Bool {
    isWorthWaitingFor(
      fixRule(of: few, outcome: nil),
      after: Exposure(units: .whole(sessions), crashed: .whole(0)),
      subject: SubjectSeen(operation: runs(count)), elapsed: 0.1)
  }
  #expect(waits(36, sessions: 120))
  #expect(!waits(42, sessions: 120))
  #expect(!waits(105, sessions: 300))
  #expect(judgeFix(few, runs(95), sessions: 300) == .verified)
  // one whose runs show the return already is verified on no more than 40 predicted
  #expect(judgeFix(few, runs(60), sessions: 120) == .verified)
  #expect(judgeFix(few, runs(60), sessions: 110) == .waiting)
}

/// A finding of a fixed rate says over what it is judged, never under the sampled sessions any verdict needs.
@Test func theTermsOfARateAskForASampledMinimum() {
  let rule = fixRule(
    of: evidence(loggedErrorsGroup, before: 0, after: 10, expected: 0), outcome: .loggedError)
  #expect(terms(of: rule) == .rate(.eventsOverExposure, perThousand: 20, over: 100))
}

/// An operation's terms are its own rule's limits: the p95s that settle its fix, and the runs a thousand sessions held.
@Test func theTermsOfAnOperationsFixAreItsRulesLimits() {
  func duration(opened: Int) -> FixTerms {
    terms(
      of: fixRule(
        of: evidence(checkout(.duration), before: 100_000, after: opened, expected: 100_000),
        outcome: nil))
  }
  #expect(duration(opened: 400_000) == .duration(atMost: 150_000, past: 150_000, over: 200))
  #expect(duration(opened: 160_000) == .duration(atMost: 126_491, past: 150_000, over: 1_000))
  let volume = evidence(
    checkout(.volume), before: 1_000, after: 400, expected: 1_000, exposure: .whole(5_000))
  #expect(terms(of: fixRule(of: volume, outcome: nil)) == .volume(perThousand: 200, over: 200))
  let mixed = failing(
    origins((1_000, failed: 2), (100, failed: 20)),
    origins((1_000, failed: 2), (1_000, failed: 498)))
  let found = FindingEvidence.regression(mixed, deploy: DeployID(rawValue: 2))
  // what it is judged by: the app back at its 20 in 100, not a fifth of the whole's 250 in 1,000
  guard
    case .rate(.problemsOverRunsSampledByOrigin, let perThousand, 100) = terms(
      of: fixRule(of: found, outcome: nil))
  else {
    Issue.record(
      "not the terms of a rate by origin: \(terms(of: fixRule(of: found, outcome: nil)))")
    return
  }
  #expect((92...94).contains(perThousand))
}

/// Back at the rate before is back at what the window before held, not at what the rule added to it: 250 failures in
/// 2,000 runs were found against 111 of which 10 were seen, and 100 are no fix.
@Test func aFixIsHeldToTheRateBeforeAndNotToWhatItsRuleAdded() {
  let found = FindingEvidence.regression(
    Regression(
      subject: checkout(.failureRate), before: 10, after: 250, expected: 111, unsmoothed: 10,
      exposure: .whole(2_000),
      basis: .origins([
        OriginWindow(
          before: OriginRuns(count: .whole(2_000), failed: Sampled(records: 10)),
          after: OriginSeen(
            origin: ServiceID(rawValue: 1),
            runs: OriginRuns(count: .whole(2_000), failed: Sampled(records: 250)),
            leastRate: .whole))
      ])), deploy: DeployID(rawValue: 2))
  #expect(judgeFix(found, runs(2_000, failed: 100)) == .recurred)
  #expect(judgeFix(found, runs(2_000, failed: 50)) == .verified)
  #expect(
    terms(of: fixRule(of: found, outcome: nil))
      == .rate(.problemsOverRunsSampled, perThousand: 25, over: 100))
}

/// An untracked operation's problems are whole, so their rate is over the estimated runs. One found by installs outside
/// the sample alone was seen at no rate, so any problem is its return.
@Test func anUntrackedOperationsFixIsJudgedByItsWeeksRate() {
  func week(_ events: Int, runs: Counted) -> FindingEvidence {
    .untracked(
      Untracked(
        subject: .operation(service: ServiceID(rawValue: 1), name: "checkout"), events: events,
        exposure: runs, from: now, to: now))
  }
  let known = week(
    100, runs: Counted(sampled: Sampled(records: 100), estimated: Estimated(weight: 1_000)))
  #expect(judgeFix(known, runs(100, problems: 20, weight: 10)) == .verified)
  #expect(judgeFix(known, runs(100, problems: 100, weight: 10)) == .recurred)
  let unseen = week(10, runs: .whole(0))
  #expect(judgeFix(unseen, runs(1_000, problems: 1)) == .recurred)
  #expect(judgeFix(unseen, runs(100)) == .verified)
  #expect(judgeFix(unseen, runs(99)) == .waiting)
  // no estimate is read for it, so few runs sampled, or none, show the return too
  #expect(judgeFix(unseen, runs(50, problems: 1)) == .recurred)
  #expect(judgeFix(unseen, runs(0, problems: 1)) == .recurred)
  #expect(judgeFix(known, runs(50, problems: 50, weight: 10)) == .waiting)
  // nor for a logged error's, found in a week that sampled no session
  let logged = FindingEvidence.untracked(
    Untracked(
      subject: .group(group, installs: GroupInstalls(installs: 3, isAtLeast: false)), events: 10,
      exposure: .whole(0), from: now, to: now))
  let few = Evidence(
    service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
    after: Exposure(units: .whole(50), crashed: .whole(0)),
    unitsToDecide: minSessions, regressions: [], unsymbolicated: .none, pendingReports: 0)
  func judged(_ events: Int) -> FixJudgment {
    judgeFix(
      fixRule(of: logged, outcome: .loggedError), seen: few,
      subject: SubjectSeen(groupEvents: WholeCount(problems: events)))
  }
  #expect(judged(1) == .recurred)
  #expect(judged(0) == .waiting)
  // a verdict waits for one while it may yet be verified, and no longer once a problem shows it did not hold
  func waits(_ seen: SubjectSeen) -> Bool {
    isWorthWaitingFor(
      fixRule(of: unseen, outcome: nil),
      after: Exposure(units: .whole(0), crashed: .whole(0)), subject: seen, elapsed: 0.1)
  }
  #expect(waits(SubjectSeen(operation: runs(50))))
  #expect(!waits(SubjectSeen(operation: runs(50, problems: 1))))
  // an estimate under the problems counted is no rate past one: a fifth of every run is 200 of 1,000
  let under = week(
    50, runs: Counted(sampled: Sampled(records: 1), estimated: Estimated(weight: 2)))
  #expect(judgeFix(under, runs(1_000, problems: 400)) == .recurred)
}

/// A dismissal holds at the level it was made at, by its own rule's test.
@Test func aDismissedOperationReopensPastItsLevel() {
  func regression(_ rule: OperationRule, before: Int, after: Int, expected: Double) -> Regression {
    Regression(
      subject: checkout(rule), before: before, after: after, expected: expected,
      unsmoothed: expected, exposure: .whole(100),
      basis: oneOrigin(
        checkout(rule), before: before, after: after, expected: expected, .whole(100)))
  }
  let failing = evidence(checkout(.failureRate), after: 10, expected: 1)
  #expect(
    afterDismissal(
      of: failing, regression: regression(.failureRate, before: 1, after: 12, expected: 1)) == .note
  )
  #expect(
    afterDismissal(
      of: failing, regression: regression(.failureRate, before: 1, after: 40, expected: 1))
      == .reopen)
  let slower = regression(.duration, before: 100, after: 400, expected: 100)
  let dismissed = FindingEvidence.regression(slower, deploy: DeployID(rawValue: 2))
  #expect(
    afterDismissal(
      of: dismissed, regression: regression(.duration, before: 100, after: 500, expected: 100))
      == .note)
  #expect(
    afterDismissal(
      of: dismissed, regression: regression(.duration, before: 100, after: 700, expected: 100))
      == .reopen)
}

/// A crash is fixed when it is gone: one event in a thousand sessions is a recurrence, where a logged error's is none.
@Test func aCrashGroupsAnyEventIsARecurrence() {
  let window = Exposure(units: .whole(1_000), crashed: .whole(1))
  for outcome in [Outcome.crash, .hang] {
    #expect(
      judgeFix(
        evidence(loggedErrorsGroup, after: 50, expected: 0), after: window, groupEvents: 1,
        outcome: outcome) == .recurred)
  }
  #expect(
    judgeFix(
      evidence(loggedErrorsGroup, after: 50, expected: 0), after: window, groupEvents: 1,
      outcome: .loggedError) == .verified)
  // an untracked crash the same, though its evidence is a week's count
  #expect(
    judgeFix(.untracked(week(3, events: 50, installs: 9)), after: window, groupEvents: 1)
      == .recurred)
}

@Test func aDismissedGroupReopensWhenItsRateRises() {
  let rise = Regression(
    subject: .group(id: group, rule: .errorRate), before: 1, after: 40, expected: 1, unsmoothed: 1,
    exposure: .whole(100), basis: .exposure)
  let again = Regression(
    subject: .group(id: group, rule: .newError), before: 0, after: 1, expected: 0, unsmoothed: 0,
    exposure: .whole(100), basis: .exposure)
  let untracked = FindingEvidence.untracked(
    Untracked(
      subject: .group(group, installs: GroupInstalls(installs: 1, isAtLeast: false)), events: 1,
      exposure: .whole(100), from: Timestamp(rawValue: 0), to: Timestamp(rawValue: 1)))
  for dismissed in [evidence(.group(id: group, rule: .newError), after: 3, expected: 0), untracked]
  {
    #expect(afterDismissal(of: dismissed, regression: rise) == .reopen)
    #expect(afterDismissal(of: dismissed, regression: again) == .note)
  }
}

@Test func aDismissalHoldsForItsSubject() {
  let rate = evidence(.group(id: group, rule: .errorRate), after: 10, expected: 2)
  func regression(_ after: Int, sessions: Int = 100) -> Regression {
    Regression(
      subject: .group(id: group, rule: .errorRate), before: 0, after: after, expected: 1,
      unsmoothed: 1,
      exposure: .whole(sessions), basis: .exposure)
  }
  #expect(afterDismissal(of: rate, regression: regression(6)) == .note)
  #expect(afterDismissal(of: rate, regression: regression(40)) == .reopen)
  #expect(afterDismissal(of: rate, regression: regression(40, sessions: 400)) == .note)
  let new = evidence(.group(id: group, rule: .newError), after: 3, expected: 0)
  let again = Regression(
    subject: .group(id: group, rule: .newError), before: 0, after: 1, expected: 0, unsmoothed: 0,
    exposure: .whole(100), basis: .exposure)
  #expect(afterDismissal(of: new, regression: again) == .note)
  let crashes = evidence(.crashRate(service: ServiceID(rawValue: 1)), after: 20, expected: 5)
  #expect(
    afterDismissal(of: crashes, regression: regression(1)) == .openAnew)
}

/// A fix of a finding whose group, if it is of one, holds errors of `outcome`.
func judgeFix(
  _ found: FindingEvidence, after: Exposure, groupEvents: Int, outcome: Outcome = .crash,
  unsymbolicated: Int = 0, pendingReports: Int = 0
) -> FixJudgment {
  judgeFix(
    fixRule(of: found, outcome: outcome),
    seen: Evidence(
      service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
      after: after,
      unitsToDecide: Sampled(records: 100), regressions: [],
      unsymbolicated: Unsymbolicated(errors: unsymbolicated, missing: []),
      pendingReports: pendingReports),
    subject: SubjectSeen(groupEvents: WholeCount(problems: groupEvents)))
}

/// Either may be the error the fix was for.
@Test(arguments: [(unsymbolicated: 1, pendingReports: 0), (unsymbolicated: 0, pendingReports: 1)])
func aWindowWithAnErrorNotKnownVerifiesNoFixAndStillShowsARecurrence(
  unsymbolicated: Int, pendingReports: Int
) {
  let clean = Exposure(units: .whole(200), crashed: .whole(1))
  func judged(_ found: FindingEvidence, groupEvents: Int) -> FixJudgment {
    judgeFix(
      found, after: clean, groupEvents: groupEvents, unsymbolicated: unsymbolicated,
      pendingReports: pendingReports)
  }
  let new = evidence(.group(id: group, rule: .newError), after: 3, expected: 0)
  #expect(judged(new, groupEvents: 0) == .waiting)
  #expect(judged(new, groupEvents: 1) == .recurred)
  let crashes = evidence(.crashRate(service: ServiceID(rawValue: 1)), after: 20, expected: 5)
  #expect(judged(crashes, groupEvents: 0) == .waiting)
}

@Test func aFixIsJudgedOnTheDeployThatBroughtIt() {
  let new = evidence(.group(id: group, rule: .newError), after: 3, expected: 0)
  #expect(
    judgeFix(new, after: Exposure(units: .whole(100), crashed: .whole(0)), groupEvents: 0)
      == .verified)
  #expect(
    judgeFix(new, after: Exposure(units: .whole(100), crashed: .whole(1)), groupEvents: 1)
      == .recurred)
  #expect(
    judgeFix(new, after: Exposure(units: .whole(99), crashed: .whole(0)), groupEvents: 0)
      == .waiting)
}

let hourMicros: Int64 = 3_600_000_000

func hours(_ count: Int64) -> Timestamp {
  Timestamp(rawValue: now.rawValue + count * hourMicros)
}

/// A deploy registered at `registered` hours whose verdict at `looked` hours saw `sessions`, `unsymbolicated` and
/// `pendingReports`.
func decidedDeploy(
  _ id: Int64, registered: Int64?, looked: Int64, sessions: Counted, unsymbolicated: Int = 0,
  pendingReports: Int = 0
) -> FixDeploy {
  FixDeploy(
    deploy: DeployID(rawValue: id), registeredAt: registered.map(hours),
    verification: .decided(
      verdict: .inconclusive(reason: .deadline),
      evidence: Evidence(
        service: .app, lookedAt: hours(looked),
        before: Exposure(units: .whole(0), crashed: .whole(0)),
        after: Exposure(units: sessions, crashed: .whole(0)),
        unitsToDecide: Sampled(records: 100), regressions: [],
        unsymbolicated: Unsymbolicated(errors: unsymbolicated, missing: []),
        pendingReports: pendingReports)))
}

@Test func eachDeployThatHeldAFixSaysWhyItSettledNothing() {
  let unsettled = unsettledFix(
    [
      decidedDeploy(3, registered: 2, looked: 4, sessions: .whole(280), unsymbolicated: 2),
      decidedDeploy(4, registered: 5, looked: 6, sessions: counted(sampled: 60, estimated: 240)),
      // registered after its verdict, which judged no fix, whatever its window held
      decidedDeploy(5, registered: 9, looked: 8, sessions: .whole(280), unsymbolicated: 1),
      // its verdict came before the fix was declared
      decidedDeploy(6, registered: 0, looked: 0, sessions: .whole(280)),
      // it also had too few sessions: the reports are the reason given
      decidedDeploy(8, registered: 2, looked: 4, sessions: .whole(60), pendingReports: 3),
      // it also had reports to read: the files an agent can upload are the reason given
      decidedDeploy(
        9, registered: 2, looked: 4, sessions: .whole(280), unsymbolicated: 4, pendingReports: 3),
      FixDeploy(
        deploy: DeployID(rawValue: 7), registeredAt: hours(9),
        verification: .watching(nextLookAt: hours(10), waitsFor: [])),
    ], rule: .anyEvent, declaredAt: hours(1))
  #expect(
    unsettled == [
      UnsettledFix(deploy: DeployID(rawValue: 3), why: .unsymbolicated(errors: 2)),
      UnsettledFix(deploy: DeployID(rawValue: 4), why: .tooFewUnits(of: .app, have: 60, need: 100)),
      UnsettledFix(deploy: DeployID(rawValue: 5), why: .decidedBefore),
      UnsettledFix(deploy: DeployID(rawValue: 6), why: .decidedBefore),
      UnsettledFix(deploy: DeployID(rawValue: 8), why: .pendingReports(3)),
      UnsettledFix(deploy: DeployID(rawValue: 9), why: .unsymbolicated(errors: 4)),
    ])
  #expect(
    unsettledFixWords(unsettled, project: "shop", naming: maxListedNumbers)
      == "Deploys 3 and 9 held the commit, but their windows held unsymbolicated errors, any of which may be the error it "
      + "fixed: vigil brief --id setup-shop names the missing symbol files. Deploy 8 held the commit, but decided "
      + "with reports still to be read (3), any of which may be of the error it fixed: one read since is an event of "
      + "its group, which vigil groups --group lists, and while reads fail vigil status has a reportsFailed line. Deploy 4 "
      + "held the commit, but "
      + "decided on too few sessions to judge this fix on (60 of 100). Deploys 5 and 6 were "
      + "registered with the "
      + "commit after their verdicts, which judged no fix. A later deploy that holds the commit can settle it; "
      + "where none will, vigil dismiss closes the finding."
  )
  #expect(
    unsettledFixWords([], project: "shop", naming: maxListedNumbers)
      == "No deploy's release registered the commit. Was it merged and released?")
}

func week(_ group: Int64, events: Int, installs: Int) -> Untracked {
  Untracked(
    subject: .group(
      GroupID(rawValue: group), installs: GroupInstalls(installs: installs, isAtLeast: false)),
    events: events, exposure: .whole(100), from: hours(-168), to: now)
}

func groupOf(_ week: Untracked) -> Int64? {
  if case .group(let group, _) = week.subject { group.rawValue } else { nil }
}

/// An app whose operations fail often holds no crash and no logged error back.
@Test func theDailyRuleOpensOperationsAfterGroups() {
  let operation = Untracked(
    subject: .operation(service: ServiceID(rawValue: 1), name: "checkout"), events: 900,
    exposure: .whole(1_000), from: hours(-168), to: now)
  let candidates = [
    UntrackedCandidate(week: operation, kind: .operation, isJudgedByAWatchingDeploy: false),
    UntrackedCandidate(
      week: week(1, events: 1, installs: 1), kind: .loggedError, isJudgedByAWatchingDeploy: false),
    UntrackedCandidate(
      week: week(2, events: 1, installs: 1), kind: .crashOrHang, isJudgedByAWatchingDeploy: false),
  ]
  #expect(untrackedToOpen(candidates, openUntracked: 0).map(groupOf) == [2, 1, nil])
  #expect(untrackedToOpen(candidates, openUntracked: 1).map(groupOf) == [2, 1])
}

@Test func untrackedGroupsOpenMostEventsFirstThreeAtATime() {
  let candidates = [
    // one event of one install is enough
    UntrackedCandidate(
      week: week(1, events: 1, installs: 1), kind: .crashOrHang, isJudgedByAWatchingDeploy: false),
    UntrackedCandidate(
      week: week(2, events: 0, installs: 0), kind: .crashOrHang, isJudgedByAWatchingDeploy: false),
    UntrackedCandidate(
      week: week(3, events: 50, installs: 5), kind: .crashOrHang, isJudgedByAWatchingDeploy: true),
    UntrackedCandidate(
      week: week(4, events: 10, installs: 5), kind: .crashOrHang, isJudgedByAWatchingDeploy: false
    ),
    UntrackedCandidate(
      week: week(5, events: 10, installs: 2), kind: .crashOrHang, isJudgedByAWatchingDeploy: false
    ),
    UntrackedCandidate(
      week: week(6, events: 11, installs: 1), kind: .crashOrHang, isJudgedByAWatchingDeploy: false
    ),
  ]
  #expect(untrackedToOpen(candidates, openUntracked: 0).compactMap(groupOf) == [6, 4, 5])
  #expect(untrackedToOpen(candidates, openUntracked: 2).compactMap(groupOf) == [6])
  #expect(untrackedToOpen(candidates, openUntracked: 3).isEmpty)
  #expect(
    untrackedToOpen(Array(candidates.prefix(2)), openUntracked: 0).compactMap(groupOf) == [1])
}

@Test func theDailyRuleOpensCrashesBeforeLoggedErrors() {
  let candidates = [
    UntrackedCandidate(
      week: week(1, events: 500, installs: 9), kind: .loggedError, isJudgedByAWatchingDeploy: false
    ),
    UntrackedCandidate(
      week: week(2, events: 2, installs: 1), kind: .crashOrHang, isJudgedByAWatchingDeploy: false),
    UntrackedCandidate(
      week: week(3, events: 40, installs: 3), kind: .loggedError, isJudgedByAWatchingDeploy: false),
  ]
  #expect(untrackedToOpen(candidates, openUntracked: 0).compactMap(groupOf) == [2, 1, 3])
  #expect(untrackedToOpen(candidates, openUntracked: 2).compactMap(groupOf) == [2])
}

@Test func aRegressionMeetsTheNewestFindingOfItsSubject() {
  let rate = evidence(.group(id: group, rule: .errorRate), after: 10, expected: 2)
  let regression = Regression(
    subject: .group(id: group, rule: .errorRate), before: 0, after: 40, expected: 1, unsmoothed: 1,
    exposure: .whole(100), basis: .exposure)
  let verified = FindingState.verified(byDeploy: DeployID(rawValue: 3), at: now)
  let dismissed = FindingState.dismissed(reason: "x", by: agent, at: now)
  func settled(_ state: FindingState, sessions: Int = 100) -> Settlement {
    var regression = regression
    regression.exposure = .whole(sessions)
    return settlement(of: regression, newest: (state, rate))
  }
  #expect(settled(.open) == .logRecurrence)
  #expect(settled(.fixed(commit: commit, declaredAt: now, by: agent)) == .logRecurrence)
  #expect(settled(verified) == .openFinding)
  #expect(settled(dismissed) == .reopen)
  #expect(settled(dismissed, sessions: 400) == .logRecurrence)
}

@Test func anEarlierErrorMayBeAGroupOnlyByAFileThatNamesItNow() {
  let library = DebugID(kind: .elf, id: "ebd996")
  let mapping = DebugID(kind: .r8Mapping, id: "aa")
  let earlierMapping = DebugID(kind: .r8Mapping, id: "bb")
  let otherLibrary = DebugID(kind: .elf, id: "c0ffee")
  #expect(mayHaveHidden(groupNamedBy: [library], lacked: [library, otherLibrary]) == [library])
  // each build's mapping has an id of its own: an earlier build's crash lacked another
  #expect(
    mayHaveHidden(groupNamedBy: [mapping], lacked: [earlierMapping, otherLibrary])
      == [earlierMapping])
  #expect(mayHaveHidden(groupNamedBy: [library], lacked: [earlierMapping, otherLibrary]) == [])
  #expect(mayHaveHidden(groupNamedBy: [], lacked: [library, earlierMapping]) == [])
}

@Test func theWordsOfAnUnsettledFixNameTenDeploysOfEachKindAndCountTheRest() {
  let unsettled = (1...12).map {
    UnsettledFix(
      deploy: DeployID(rawValue: Int64($0)), why: .tooFewUnits(of: .app, have: $0, need: 100))
  }
  #expect(
    unsettledFixWords(unsettled, project: "shop", naming: maxListedNumbers)
      == "Deploys 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 and 2 more held the commit, but decided on too few sessions "
      + "to judge this fix on (1 of 100, 2 of 100, 3 of 100, 4 of 100, 5 of 100, 6 of 100, 7 of 100, 8 of 100, "
      + "9 of 100, 10 of 100 and 2 more). A later deploy that holds the commit can settle it; "
      + "where none will, vigil dismiss closes the finding.")
}

/// Nothing that comes verifies a fix whose window holds an unsymbolicated error, or that its deploy's own look found
/// missing, so neither holds a verdict back.
@Test func aVerdictWaitsForNoFixItCannotVerify() {
  let found = evidence(loggedErrorsGroup, before: 0, after: 2, expected: 0)
  func waits(by deploy: Int64, unsymbolicated: Int) -> Bool {
    isWorthWaitingFor(
      fixOf: found, outcome: .loggedError, by: DeployID(rawValue: deploy),
      after: Exposure(units: .whole(500), crashed: .whole(0)), held: SubjectSeen(),
      unsymbolicated: Unsymbolicated(errors: unsymbolicated, missing: []), elapsed: 0.1)
  }
  #expect(waits(by: 3, unsymbolicated: 0))
  #expect(!waits(by: 3, unsymbolicated: 1))
  #expect(!waits(by: 2, unsymbolicated: 0))
}

/// Two origins of one operation, the server's own traces and an app's: the runs of each and those that failed.
func origins(_ own: (Int, failed: Int), _ app: (Int, failed: Int)) -> [OriginSeen] {
  [(ServiceID(rawValue: 1), own), (ServiceID(rawValue: 2), app)].map {
    OriginSeen(
      origin: $0.0,
      runs: OriginRuns(count: .whole($0.1.0), failed: Sampled(records: $0.1.failed)),
      leastRate: .whole)
  }
}

func windows(_ before: [OriginSeen], _ after: [OriginSeen]) -> [OriginWindow] {
  zip(before, after).map { OriginWindow(before: $0.runs, after: $1) }
}

/// A failure rate found over the two origins, with what its rule predicts of them (`failureRate`).
func failing(_ before: [OriginSeen], _ after: [OriginSeen]) -> Regression {
  let origins = windows(before, after)
  let expected = after.map { smoothedExpectedFailures(of: origins, { $0.before }, in: $0) }
  let unsmoothed = after.map { expectedFailures(of: origins, { $0.before }, in: $0) }
  return Regression(
    subject: checkout(.failureRate), before: summed(before).failed, after: summed(after).failed,
    expected: expected.reduce(Expected(count: 0), +).count,
    unsmoothed: unsmoothed.reduce(Expected(count: 0), +).count, exposure: .whole(summed(after).ran),
    basis: .origins(origins))
}

func summed(_ origins: [OriginSeen]) -> (ran: Int, failed: Int) {
  (
    origins.reduce(0) { $0 + $1.runs.count.sampled.records },
    origins.reduce(0) { $0 + $1.runs.failed.records }
  )
}

/// The fix of what was found, on a window of a server's that held `window` of its operation.
func judged(_ found: Regression, _ window: [OriginSeen], holdsAWholeDay: Bool = true) -> FixJudgment
{
  let (ran, failed) = summed(window)
  return judgeFix(
    fixRule(of: .regression(found, deploy: DeployID(rawValue: 2)), outcome: nil),
    seen: Evidence(
      service: .app, lookedAt: now, before: Exposure(units: .whole(0), crashed: .whole(0)),
      after: Exposure(units: .whole(2_000), crashed: .whole(0)), unitsToDecide: minSessions,
      regressions: [], unsymbolicated: .none, pendingReports: 0),
    subject: SubjectSeen(
      operation: runs(ran, failed: failed), origins: window, holdsAWholeDay: holdsAWholeDay))
}

/// A dismissal accepted each origin's level: more runs of the one that fails are no rise, and as many sampled at twice
/// the rate are half of them.
@Test func aDismissedOperationsLevelIsHeldByOrigin() throws {
  let before = origins((1_000, failed: 2), (100, failed: 0))
  let failed = FindingEvidence.regression(
    failing(before, origins((1_000, failed: 2), (100, failed: 50))), deploy: DeployID(rawValue: 2))
  #expect(
    afterDismissal(
      of: failed, regression: failing(before, origins((1_000, failed: 2), (1_000, failed: 500))))
      == .note)
  #expect(
    afterDismissal(
      of: failed, regression: failing(before, origins((1_900, failed: 100), (100, failed: 50))))
      == .reopen)
  let volume = FindingEvidence.regression(
    try fallen(to: 100, weight: 10), deploy: DeployID(rawValue: 2))
  #expect(try afterDismissal(of: volume, regression: fallen(to: 100, weight: 10)) == .note)
  #expect(try afterDismissal(of: volume, regression: fallen(to: 100, weight: 4)) == .reopen)
  #expect(try afterDismissal(of: volume, regression: fallen(to: 40, weight: 25)) == .note)
  // held to the level dismissed, 400 a day, and not to the 1,000 it had fallen from
  let shallow = FindingEvidence.regression(
    try fallen(to: 400, weight: 1), deploy: DeployID(rawValue: 2))
  #expect(try afterDismissal(of: shallow, regression: fallen(to: 390, weight: 1)) == .note)
}

/// An origin that has stopped sending has no row in either day of a later look, and ran none of the level its fall was
/// dismissed at.
@Test func anOriginThatStoppedIsUnderTheVolumeItWasDismissedAt() {
  func fallen(_ before: [OriginSeen], _ after: [OriginSeen]) -> Regression {
    Regression(
      subject: checkout(.volume), before: 0, after: 0, expected: 0, unsmoothed: 0,
      exposure: .whole(5_000), basis: .days(windows(before, after)))
  }
  /// Two origins fell to 100 and `other` runs, and the second has stopped since, the first running `ran`.
  func laterLook(_ ran: Int, after other: Int) -> AfterDismissal {
    let found = fallen(
      origins((400, failed: 0), (other * 4, failed: 0)),
      origins((100, failed: 0), (other, failed: 0)))
    let first = { (runs: Int) in Array(origins((runs, failed: 0), (0, failed: 0)).prefix(1)) }
    return afterDismissal(
      of: .regression(found, deploy: DeployID(rawValue: 2)),
      regression: fallen(first(ran * 2), first(ran)))
  }
  #expect(laterLook(60, after: 100) == .reopen)
  #expect(
    laterLook(100, after: 20) == .note,
    "one that ran a sixth of the level is not the half a fall is")
}

/// An app's requests fail more than the server's own, and their share of the runs moves between windows: a window that
/// holds few of them is no fix, and one that holds many is no recurrence.
@Test func aFixOfAFailureRateIsJudgedByOrigin() {
  let found = failing(
    origins((1_000, failed: 2), (100, failed: 20)),
    origins((1_000, failed: 2), (1_000, failed: 498)))
  // unchanged, and the app sent few: 54 of 2,000 is far under the 500 it was opened at
  #expect(judged(found, origins((1_900, failed: 4), (100, failed: 50))) == .recurred)
  // at each one's rate before or a little under, and the app sent most
  #expect(judged(found, origins((200, failed: 0), (1_800, failed: 330))) == .verified)
  #expect(judged(found, origins((1_000, failed: 2), (1_000, failed: 180))) == .verified)
  // so few of the app's that an unchanged rate would fail as few times tell nothing
  #expect(judged(found, origins((200, failed: 0), (2, failed: 0))) == .waiting)
}

/// None of five failed, and one of two, say little of an origin: read alone, the first would make its every failure a
/// recurrence, and the second would call a fix that changed nothing one.
@Test func aShareReadOffAFewRunsIsDrawnTowardTheOperations() {
  let clean = failing(
    origins((1_000, failed: 2), (0, failed: 0)), origins((1_000, failed: 300), (5, failed: 0)))
  #expect(judged(clean, origins((20, failed: 0), (2_000, failed: 6))) != .recurred)
  #expect(judged(clean, origins((0, failed: 0), (100, failed: 1))) != .recurred)
  let noisy = failing(
    origins((1_000, failed: 0), (2, failed: 1)), origins((1_000, failed: 300), (20, failed: 5)))
  #expect(judged(noisy, origins((1_000, failed: 300), (1_000, failed: 100))) == .recurred)
}

/// An app's operation has one origin, whose share is the operation's to the last digit: a fifth of 35 in 100 is 7.
@Test func oneOriginIsJudgedAsTheWholeOperation() {
  let found = evidence(checkout(.failureRate), before: 0, after: 35, expected: 1)
  #expect(judgeFix(found, runs(100, failed: 7)) == .verified)

  #expect(judgeFix(found, runs(100, failed: 8)) == .waiting)
  // a share divided before it is multiplied comes out under 17
  let other = evidence(checkout(.failureRate), before: 0, after: 34, expected: 1)
  #expect(judgeFix(other, runs(250, failed: 17)) == .verified)
}

/// A server's volume of one origin, fallen to `sampled` records that each stand for `weight` runs, from 1,000 of a rate
/// of 1.
func fallen(to sampled: Int, weight: Double) throws -> Regression {
  try Regression(
    subject: checkout(.volume), before: 1_000, after: sampled, expected: 1_000, unsmoothed: 1_000,
    exposure: .whole(5_000),
    basis: .days([
      OriginWindow(
        before: OriginRuns(count: .whole(1_000), failed: .zero),
        after: day(sampled, weight: weight))
    ]))
}

/// A day of the server's own traces, sampled at 1/`weight`; `leastRate` where some process may have sampled at a lower one.
func day(_ sampled: Int, weight: Double, origin: Int64 = 1, leastRate: Double? = nil) throws
  -> OriginSeen
{
  let rate = try #require(
    SamplingRate(rawValue: leastRate ?? 1 / weight), "a rate is \(SamplingRate.rangeWords)")
  return OriginSeen(
    origin: ServiceID(rawValue: origin),
    runs: OriginRuns(
      count: counted(sampled: sampled, estimated: Double(sampled) * weight), failed: .zero),
    leastRate: rate)
}

/// A server's volume comes by the hour, so a whole day is compared with the day before the regression, each origin's
/// runs at the lower of the rates it was sampled at in the two.
@Test func aFixOfAServersVolumeIsJudgedOnAWholeDay() throws {
  func found(_ before: Int, after: Int) throws -> Regression {
    try Regression(
      subject: checkout(.volume), before: before, after: after, expected: Double(before),
      unsmoothed: Double(before), exposure: .whole(5_000),
      basis: .days([
        OriginWindow(before: day(before, weight: 10).runs, after: day(after, weight: 10))
      ]))
  }
  let fell = try found(100, after: 10)
  #expect(try judged(fell, [day(95, weight: 10)]) == .verified)
  #expect(try judged(fell, [day(10, weight: 10)]) == .recurred)
  // twice the rate samples twice the runs: as many as before are half of them
  #expect(try judged(fell, [day(190, weight: 5)]) == .verified)
  #expect(try judged(fell, [day(95, weight: 5)]) == .recurred)
  #expect(try judged(fell, [day(95, weight: 10)], holdsAWholeDay: false) == .waiting)
  #expect(try judged(fell, [day(10, weight: 10)], holdsAWholeDay: false) == .waiting)
  // a new app's runs bring back none of the server's own
  #expect(try judged(fell, [day(10, weight: 10), day(90, weight: 1, origin: 2)]) == .recurred)
  func terms(_ found: Regression) -> FixTerms {
    Findings.terms(of: fixRule(of: .regression(found, deploy: DeployID(rawValue: 2)), outcome: nil))
  }
  #expect(terms(fell) == .dailyVolume(runs: 100))
  let rule = fixRule(of: .regression(fell, deploy: DeployID(rawValue: 2)), outcome: nil)
  #expect(
    exposureLacking(
      rule, after: Exposure(units: .whole(2_000), crashed: .whole(0)), of: .server,
      subject: SubjectSeen())
      == .noWholeDay)
  #expect(
    exposureLacking(
      rule, after: Exposure(units: .whole(2_000), crashed: .whole(0)), of: .server,
      subject: SubjectSeen(holdsAWholeDay: true))
      == .tooFewRunsInItsDay)
  // the verdict's evidence says which
  for (day, why) in [
    (DayServed.underADay, UnsettledFix.Why.noWholeDay), (.wholeDay, .tooFewRunsInItsDay),
  ] {
    let evidence = Evidence(
      service: .server(day), lookedAt: hours(4),
      before: Exposure(units: .whole(2_000), crashed: .whole(0)),
      after: Exposure(units: .whole(2_000), crashed: .whole(0)),
      unitsToDecide: Sampled(records: 1_000), regressions: [], unsymbolicated: .none,
      pendingReports: 0)
    let held = FixDeploy(
      deploy: DeployID(rawValue: 3), registeredAt: hours(2),
      verification: .decided(verdict: .pass, evidence: evidence))
    #expect(unsettledFix([held], rule: rule, declaredAt: hours(1)).map(\.why) == [why])
  }
}

/// A rate changed within the window, or in the days before it, makes no fix of a volume that stayed down: the window's
/// runs, sampled at the old rate, are not held against the fewer a lower one predicts.
@Test func aVolumeThatStayedDownIsNoFixWhateverItsRate() throws {
  let half = try fallen(to: 500, weight: 1)
  #expect(try judged(half, [day(500, weight: 1, leastRate: 0.8)]) != .verified)
  let tenth = try fallen(to: 100, weight: 1)
  #expect(try judged(tenth, [day(100, weight: 1, leastRate: 0.1)]) == .recurred)
  #expect(try judged(tenth, [day(1_000, weight: 1, leastRate: 0.1)]) == .verified)
}

/// Two origins fell, and the one that fell further is sampled at a tenth since: what is left of the other is a larger
/// share of what is predicted, and no return.
@Test func aVolumeIsHeldToTheLevelEachOriginFellTo() throws {
  let before = [try day(1_000, weight: 1), try day(1_000, weight: 1, origin: 2)]
  let after = [try day(0, weight: 1), try day(500, weight: 1, origin: 2)]
  let found = Regression(
    subject: checkout(.volume), before: 2_000, after: 500, expected: 2_000, unsmoothed: 2_000,
    exposure: .whole(5_000), basis: .days(windows(before, after)))
  #expect(try judged(found, [day(0, weight: 10), day(560, weight: 1, origin: 2)]) == .waiting)
  #expect(try judged(found, [day(100, weight: 10), day(1_000, weight: 1, origin: 2)]) == .verified)
}

/// One origin's runs stopped and the other's went on: the other's stand in for none of them, whether they grew or the
/// one that stopped is sampled less since.
@Test func aVolumeIsBackWhereTheOriginThatFellIs() throws {
  let before = [try day(1_000, weight: 1), try day(1_000, weight: 1, origin: 2)]
  let after = [try day(0, weight: 1), try day(1_000, weight: 1, origin: 2)]
  let found = Regression(
    subject: checkout(.volume), before: 2_000, after: 1_000, expected: 2_000, unsmoothed: 2_000,
    exposure: .whole(5_000), basis: .days(windows(before, after)))
  for weight in [1.0, 2, 10] {
    let judgment = try judged(
      found, [day(0, weight: weight), day(1_000, weight: 1, origin: 2)])
    #expect(judgment == .recurred, "sampled at 1/\(weight)")
  }
  #expect(try judged(found, [day(0, weight: 1), day(1_900, weight: 1, origin: 2)]) == .recurred)
  #expect(
    try judged(found, [day(1_000, weight: 1), day(1_000, weight: 1, origin: 2)]) == .verified)
  // back, though sampled at a tenth: the 1,000 of the other, there all along, do not hide its 100
  #expect(try judged(found, [day(100, weight: 10), day(1_000, weight: 1, origin: 2)]) == .verified)
}

/// An origin that ran as much all along, a little less on the day of the fall as a day does, does not hide the return of
/// the one that fell, nor stand in for it.
@Test func aSteadyOriginThatDippedIsNoneThatFell() throws {
  for (steady, dipped) in [(1_000, 999), (1_000, 960), (2_000, 1_990), (10_000, 9_900)] {
    let before = [try day(1_000, weight: 1), try day(steady, weight: 1, origin: 2)]
    let after = [try day(0, weight: 1), try day(dipped, weight: 1, origin: 2)]
    let found = Regression(
      subject: checkout(.volume), before: 1_000 + steady, after: dipped,
      expected: Double(1_000 + steady), unsmoothed: Double(1_000 + steady),
      exposure: .whole(50_000), basis: .days(windows(before, after)))
    let back = try judged(found, [day(100, weight: 10), day(steady, weight: 1, origin: 2)])
    #expect(back == .verified, "\(steady) to \(dipped)")
    let gone = try judged(found, [day(0, weight: 10), day(steady, weight: 1, origin: 2)])
    #expect(gone == .recurred, "\(steady) to \(dipped)")
  }
}

/// Origins too small to show their fall alone are judged with the one that shows it: one back while they are still gone
/// is no fix of them.
@Test func aSmallOriginThatStoppedIsPartOfTheFall() throws {
  let before = [try day(40, weight: 1)] + (try (2...4).map { try day(19, weight: 1, origin: $0) })
  let after = try (1...4).map { try day(0, weight: 1, origin: $0) }
  let found = Regression(
    subject: checkout(.volume), before: 97, after: 0, expected: 97, unsmoothed: 97,
    exposure: .whole(5_000), basis: .days(windows(before, after)))
  #expect(judged(found, before) == .verified)
  #expect(judged(found, [before[0]] + after.dropFirst()) == .recurred)
  #expect(judged(found, after) == .recurred)
}

/// The terms of a fix are read off evidence that holds what clients counted, and no process ends by one near the largest
/// Int.
@Test func theTermsOfALargeCountAreHeldAtAnInt() async {
  await #expect(processExitsWith: .success) {
    #expect(
      terms(of: .duration(p95Before: .max, opened: .max))
        == .duration(atMost: .max, past: .max, over: minOperationsToTellAP95.records))
    #expect(
      terms(
        of: .volume(
          before: Expected(count: 1e-300), opened: 1, over: .sessions(Sampled(records: .max))))
        != .gone)
  }
}
