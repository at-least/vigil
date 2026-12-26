import Foundation
import Testing
import VigilWire

@testable import Domain

func json(_ value: some Encodable) throws -> String {
  String(decoding: try OneRPCWire.json(of: value, nameOfTheWhole: "the value"), as: UTF8.self)
}

let sha = CommitSHA(rawValue: "4c17d73f")
let token = TokenName(rawValue: "daily-agent")
let at = Timestamp(rawValue: 1_765_400_000_000_000)

/// An exposure is stored inside a deploy's verification and a finding's evidence: each count a number, beside its
/// estimate.
@Test func anExposureIsStoredAsThisJSON() throws {
  let exposure = Exposure(
    units: Counted(sampled: Sampled(records: 2), estimated: Estimated(weight: 5.5)),
    crashed: Counted(sampled: Sampled(records: 1), estimated: Estimated(weight: 4)))
  #expect(
    try json(exposure)
      == #"{"crashed":{"estimated":4,"sampled":1},"units":{"estimated":5.5,"sampled":2}}"#)
}

/// A finding's subject and state are columns of Codable JSON (server/SPEC.md section 4): their words are the stored format.
@Test func aFindingsSubjectAndStateAreStoredAsThisJSON() throws {
  #expect(
    try json(FindingSubject.group(id: GroupID(rawValue: 7), rule: .newError))
      == #"{"group":{"id":7,"rule":"newError"}}"#)
  #expect(
    try json(FindingSubject.crashRate(service: ServiceID(rawValue: 2)))
      == #"{"crashRate":{"service":2}}"#)
  #expect(try json(FindingState.open) == #"{"open":{}}"#)
  #expect(
    try json(FindingState.fixed(commit: sha, declaredAt: at, by: token))
      == #"{"fixed":{"by":"daily-agent","commit":"4c17d73f","declaredAt":1765400000000000}}"#)
  #expect(
    try json(FindingState.verified(byDeploy: DeployID(rawValue: 3), at: at))
      == #"{"verified":{"at":1765400000000000,"byDeploy":3}}"#)
  #expect(
    try json(FindingState.dismissed(reason: "a test device", by: token, at: at))
      == #"{"dismissed":{"at":1765400000000000,"by":"daily-agent","reason":"a test device"}}"#)
  #expect(
    try json(Verdict.inconclusive(reason: .baseline)) == #"{"inconclusive":{"reason":"baseline"}}"#)
}

/// What a report leaves out is summed as it is shown, so a stored count outside what a row holds is refused as its JSON is read,
/// with its place, and none ends the process there.
@Test(arguments: ["linesLeftOut", "methodsLeftOut", "framesLeftOut", "causesLeftOut"])
func aStoredCountPastWhatARowHoldsIsRefusedAsItIsRead(_ field: String) throws {
  func stored(_ count: Int) -> Data {
    let form =
      #"{"type":"a.E","framesLeftOut":0,"causesLeftOut":0,"frames":[{"javaChoice":{"_0":{"mayBeNone":false,"#
      + #""methodsLeftOut":0,"naming":{"asSent":{}},"methods":[{"className":"a.A","file":"A.java","#
      + #""lines":[7],"linesLeftOut":0,"method":"b"}]}}}]}"#
    return Data(form.replacing("\"\(field)\":0", with: "\"\(field)\":\(count)").utf8)
  }
  for count in [0, maxStoredCount] {
    let read = try JSONDecoder().decode(Thrown.self, from: stored(count))
    guard case .javaChoice(let choice) = read.frames.first else {
      Issue.record("\(read)")
      return
    }
    let counts = [
      "linesLeftOut": choice.methods.map(\.linesLeftOut), "methodsLeftOut": [choice.methodsLeftOut],
      "framesLeftOut": [read.framesLeftOut], "causesLeftOut": [read.causesLeftOut],
    ]
    #expect(counts[field] == [count])
    #expect(choice.words.contains("a.A.b"))
  }
  for count in [-1, maxStoredCount + 1, .max] {
    let error = #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(Thrown.self, from: stored(count))
    }
    guard case .dataCorrupted(let context) = error else {
      Issue.record("\(error.map { "\($0)" } ?? "none")")
      continue
    }
    #expect(context.codingPath.last?.stringValue == field)
    #expect(
      context.debugDescription
        == "\(count) is no count of a stored report, which is from 0 to \(maxStoredCount)")
  }
}

/// A Java frame that is known, and one that is one of several, as a report's column holds them. The first has the form that
/// each Java frame of a report had before there was a second, so such a report is read as it was.
@Test func aReportsJavaFramesAreStoredAsThisJSON() throws {
  let mapping = DebugID(kind: .r8Mapping, id: "7d1e")
  let known = Frame.java(
    JavaFrame(
      className: "a.A", method: "b", file: "A.java", line: 7, naming: .named(by: mapping)))
  let choice = Frame.javaChoice(
    JavaChoice(
      methods: [
        JavaChoice.Method(
          className: "a.A", method: "b", file: "A.java", lines: [7], linesLeftOut: 0)
      ], methodsLeftOut: 3, mayBeNone: true, naming: .named(by: mapping)))
  for (frame, form) in [
    (
      known,
      #"{"java":{"_0":{"className":"a.A","file":"A.java","line":7,"method":"b","naming":{"named":{"by":{"id":"7d1e","kind":"r8Mapping"}}}}}}"#
    ),
    (
      choice,
      #"{"javaChoice":{"_0":{"mayBeNone":true,"methods":[{"className":"a.A","file":"A.java","lines":[7],"linesLeftOut":0,"method":"b"}],"methodsLeftOut":3,"naming":{"named":{"by":{"id":"7d1e","kind":"r8Mapping"}}}}}}"#
    ),
  ] {
    let report = Symbolication.done(
      Resolved(
        outcome: .crash, unreadTrace: nil,
        exceptions: [Thrown(type: "a.E", message: "x", frames: [frame])]))
    let stored =
      #"{"done":{"_0":{"exceptions":[{"causesLeftOut":0,"frames":["# + form
      + #"],"framesLeftOut":0,"message":"x","type":"a.E"}],"outcome":"crash"}}}"#
    #expect(try json(report) == stored)
    #expect(try JSONDecoder().decode(Symbolication.self, from: Data(stored.utf8)) == report)
  }
}

/// A frame that is one of several methods, or may be no call, says so before all else, as a long one is cut at its end; one
/// of a single method names it first, and then its lines.
@Test func aFrameOfSeveralMethodsSaysThatItIsOneOfThem() {
  func method(_ name: String, _ lines: [Int], leftOut: Int = 0) -> JavaChoice.Method {
    JavaChoice.Method(
      className: "shop.Cart", method: name, file: "Cart.kt", lines: lines, linesLeftOut: leftOut)
  }
  func choice(_ methods: [JavaChoice.Method], leftOut: Int = 0, mayBeNone: Bool = false)
    -> JavaChoice
  {
    JavaChoice(
      methods: methods, methodsLeftOut: leftOut, mayBeNone: mayBeNone, naming: .asSent)
  }
  for (choice, words, methods) in [
    (
      choice([method("add", [7]), method("save", [9])]),
      "one of 2 methods: shop.Cart.add (Cart.kt:7) or shop.Cart.save (Cart.kt:9)",
      "one of 2 methods: shop.Cart.add or shop.Cart.save"
    ),
    (
      choice(["add", "clear", "load", "pay"].map { method($0, []) }, leftOut: 596),
      "one of 600 methods: shop.Cart.add (Cart.kt), shop.Cart.clear (Cart.kt), shop.Cart.load (Cart.kt), "
        + "shop.Cart.pay (Cart.kt) or 596 others",
      "one of 600 methods: shop.Cart.add, shop.Cart.clear, shop.Cart.load, shop.Cart.pay or 596 others"
    ),
    (
      choice([method("add", [1, 2, 3, 4], leftOut: 1)]),
      "shop.Cart.add (Cart.kt at one of 5 lines: 1, 2, 3, 4 or 1 other)", "shop.Cart.add"
    ),
    // which no reader makes, and a stored report's JSON may say
    (
      choice([method("add", [], leftOut: 1)]),
      "shop.Cart.add (Cart.kt at 1 line that is left out)", "shop.Cart.add"
    ),
    (
      choice([method("add", [], leftOut: 3)]),
      "shop.Cart.add (Cart.kt at one of 3 lines: 3 others)", "shop.Cart.add"
    ),
    (
      choice([method("add", [7, 8, 9]), method("save", [4])]),
      "one of 2 methods: shop.Cart.add (Cart.kt at one of 3 lines: 7, 8 or 9) or shop.Cart.save (Cart.kt:4)",
      "one of 2 methods: shop.Cart.add or shop.Cart.save"
    ),
    (
      choice([method("add", [7])], mayBeNone: true),
      "possibly also called here: shop.Cart.add (Cart.kt:7)",
      "possibly also called here: shop.Cart.add"
    ),
    (
      choice([method("add", [7]), method("save", [9])], mayBeNone: true),
      "possibly also called here: one of 2 methods: shop.Cart.add (Cart.kt:7) or shop.Cart.save (Cart.kt:9)",
      "possibly also called here: one of 2 methods: shop.Cart.add or shop.Cart.save"
    ),
    (
      choice([method("add", [7, 8, 9])], mayBeNone: true),
      "possibly also called here: shop.Cart.add (Cart.kt at one of 3 lines: 7, 8 or 9)",
      "possibly also called here: shop.Cart.add"
    ),
  ] {
    #expect(choice.words == words)
    #expect(choice.wordsOfItsMethods == methods)
  }
}

@Test func aStoredStateReadsBackAsItWasWritten() throws {
  let states: [FindingState] = [
    .open, .fixed(commit: sha, declaredAt: at, by: token),
    .verified(byDeploy: DeployID(rawValue: 3), at: at),
    .dismissed(reason: "a test device", by: token, at: at),
  ]
  let read = try JSONDecoder().decode(
    [FindingState].self, from: try OneRPCWire.json(of: states, nameOfTheWhole: "the value"))
  #expect(read == states)
}

@Test func timestampsOrderByTheirMicroseconds() {
  #expect(Timestamp(rawValue: 1) < Timestamp(rawValue: 2))
  #expect(!(Timestamp(rawValue: 2) < Timestamp(rawValue: 1)))
}

@Test func aFailedReadWaitsTwiceAsLongEachTimeUpToADay() {
  let now = Timestamp(rawValue: 1_000)
  let minute: Int64 = 60_000_000
  let waits = [0, 1, 2, 10, 11, 1_000].map {
    FailedRead(file: .body, earlierAttempts: $0, now: now).nextTryAt.rawValue - now.rawValue
  }
  #expect(
    waits == [minute, 2 * minute, 4 * minute, 1_024 * minute, 1_440 * minute, 1_440 * minute])
  #expect(FailedRead(file: .body, earlierAttempts: 0, now: now).attempts == 1)
  let late = Timestamp(rawValue: .max - 5)
  #expect(
    FailedRead(file: .body, earlierAttempts: 0, now: late).nextTryAt == Timestamp(rawValue: .max))
}

@Test func aSessionEndsCrashedByACrashAHangOrAVisibleKill() {
  #expect(Outcome.allCases.filter(\.crashesItsSession) == [.crash, .hang, .visibleKill])
}

@Test func aChangedRateJoinsTheReplacedRatesWithWhenItWasReplaced() throws {
  let tenth = try #require(SamplingRate(rawValue: 0.1))
  let changedAt = Timestamp(rawValue: 1_000_000_000)
  let settings = ServiceSettings.initial.settingRate(tenth, at: changedAt)
  #expect(settings.rate == tenth)
  #expect(settings.replacedRates == [ReplacedRate(rate: .whole, replacedAt: changedAt)])
  // the same rate set again changes nothing, so the one before keeps its time
  #expect(settings.settingRate(tenth, at: changedAt.adding(1)) == settings)
}

/// A record weighs one over its rate, so the least rate bounds each weight, and with it each sum of them.
@Test func noServiceSamplesUnderOneInAMillion() throws {
  for value in [0, -0.5, 1e-300, 1e-19, 0.000_000_999, 1.000_001, .infinity, .nan] {
    #expect(SamplingRate(rawValue: value) == nil, "\(value)")
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(SamplingRate.self, from: Data("\(value)".utf8))
    }
  }
  let least = try #require(SamplingRate(rawValue: 0.000_001))
  #expect(least.rawValue == SamplingRate.least)
  #expect(Estimated(sampledAt: least).weight == 1e6)
  #expect(SamplingRate(rawValue: 1) == .whole)
  #expect(SamplingRate.rangeWords == "from 0.000001 (one in 1000000) to 1")
}

/// A rate replaced twice within two days is still taken: an install that asked before both changes sends at the
/// first. Each is taken until two days past its own replacement, read at the record's arrival, set again or not.
@Test func everyRateReplacedInTheLastTwoDaysIsStillTaken() throws {
  let third = try #require(SamplingRate(rawValue: 0.3))
  let tenth = try #require(SamplingRate(rawValue: 0.1))
  let unheld = try #require(SamplingRate(rawValue: 0.7))
  let first = Timestamp(rawValue: 1_000_000_000)
  let second = first.adding(3_600_000_000)
  let settings = ServiceSettings.initial.settingRate(third, at: first).settingRate(
    tenth, at: second)
  #expect(settings.holds(.whole, at: second))
  #expect(settings.holds(third, at: second))
  #expect(settings.holds(tenth, at: second))
  #expect(!settings.holds(unheld, at: second))
  #expect(settings.holds(.whole, at: first.adding(rateHeldFor)))
  #expect(!settings.holds(.whole, at: first.adding(rateHeldFor + 1)))
  #expect(settings.holds(third, at: first.adding(rateHeldFor + 1)))
  // the rates a server is told to follow are those it holds, the current one first
  #expect(settings.heldRates(at: second) == [tenth, third, .whole])
  #expect(settings.heldRates(at: first.adding(rateHeldFor + 1)) == [tenth, third])
  #expect(
    settings.settingRate(third, at: second).heldRates(at: second) == [third, tenth, .whole])
  #expect(!settings.holds(third, at: second.adding(rateHeldFor + 1)))
  #expect(settings.holds(tenth, at: second.adding(rateHeldFor * 100)))
}

@Test func aServicesKindIsToldByItsName() {
  #expect(ServiceKind(named: "ios") == .app)
  #expect(ServiceKind(named: "android") == .app)
  // a server's SDK is configured with any other name, letter case included
  #expect(ServiceKind(named: "iOS") == .server)
  #expect(ServiceKind(named: "api") == .server)
}

/// An expectation taken to another window is multiplied before it is divided, so a whole ratio stays whole: 7 over 100
/// sessions is 21 over 300, which `rose` compares 42 events with at its edge (42 ≥ 2 × 21). Divided first it is
/// 21.000000000000004, and 42 would no longer be a rise.
@Test func anExpectationRescaledByAWholeRatioStaysWhole() {
  let expected = Expected<Estimated>(count: 7)
    .rescaled(from: Estimated(weight: 100), to: Estimated(weight: 300))
  #expect(expected.count == 21)
  #expect(rose(WholeCount(problems: 42), expected: expected))
}

/// The crash rate's expectation is multiplied before it is divided too: 6 crashed of 100 sessions before predict
/// (6 + 1) × 300 / 100 = 21 of 300 after, which 42 crashes rose over at `rose`'s edge.
@Test func aCrashExpectationOverAWholeRatioStaysWhole() {
  let expected = smoothedExpectation(
    Sampled(records: 6), before: Sampled(records: 100), after: Sampled(records: 300))
  #expect(expected.count == 21)
  #expect(rose(Sampled(records: 42), expected: expected))
}

/// A percentile is where its share of the weight falls in its bucket, read along it.
@Test func aPercentileIsReadFromTheHistogram() {
  #expect(DurationHistogram().percentile(0.95) == nil)
  var durations = DurationHistogram()
  // 90 at 100 ms, and ten that each stand for one at 1 s
  durations.add(Estimated(weight: 90), toBucket: durationBucket(of: 100_000))
  durations.add(Estimated(weight: 10), toBucket: durationBucket(of: 1_000_000))
  // 50 of the 90 in (89.13, 100] ms
  #expect(durations.percentile(0.5) == 89_130 + Int64(holding: 10_870.0 * 50 / 90))
  // 5 of the 10 in (891.3, 1,000] ms
  #expect(durations.percentile(0.95) == 945_650)
  #expect(durations.percentile(1) == 1_000_000)
  // one past every bound reads as the last
  var long = DurationHistogram()
  long.add(Estimated(weight: 1), toBucket: durationBucket(of: .max))
  #expect(long.percentile(0.5) == 1_000_000_000)
}

/// The stored histograms are keyed by a bucket's index, so a bound that moved would read every stored one wrong.
@Test func theDurationBucketsAreTwentyADecadeFromAMillisecond() {
  #expect(durationBuckets.count == 121)
  #expect(durationBuckets.first == 1_000)
  #expect(durationBuckets.last == 1_000_000_000)
  #expect(durationBuckets[20] == 10_000)
  #expect(durationBuckets[66] == 1_995_000)
  // a p95 that moved into the next bucket, from the start of one to the end of the other, is no slower operation
  let neighbours = zip(durationBuckets, durationBuckets.dropFirst(2))
  #expect(neighbours.allSatisfy { !isSlower($1, than: $0) })
  #expect(durationBucket(of: 0) == 0)
  #expect(durationBucket(of: 1_000) == 0)
  #expect(durationBucket(of: 1_001) == 1)
  #expect(durationBucket(of: 1_000_000_001) == 121)
}

/// Of one rate, each event falls in either exposure by its size: the chance that so few fall in the second is under a
/// hundredth from this exposure on.
@Test func anExposureShowsAFallWhenOneRateWouldSeldomDivideTheEventsSo() {
  func shows(_ count: Int, from opened: Int) -> Double {
    exposureThatShowsAFall(to: count, from: opened)
  }
  // none of n in the second: (1 / (1 + ratio))^n
  #expect(abs(shows(0, from: 1) - 99) < 0.001)
  #expect(abs(shows(0, from: 2) - 9) < 0.001)
  #expect(abs(shows(0, from: 4) - (pow(100, 0.25) - 1)) < 0.001)
  // one of two: 1 - (ratio / (1 + ratio))^2
  #expect(abs(shows(1, from: 1) - 1 / (1 / 0.99.squareRoot() - 1)) < 0.01)
  #expect(shows(3, from: 10) > shows(2, from: 10))
  #expect(abs(shows(1_000_000, from: 1_000_000) - 1.0033) < 0.0001)
}

/// Either tail is summed to the same chances: those of five tosses, and of a count far past the mean.
@Test func aBinomialChanceIsTheSameFromEitherSide() {
  let tosses = [1.0, 6, 16, 26, 31, 32].map { $0 / 32 }
  for (k, chance) in tosses.enumerated() {
    #expect(abs(binomialAtMost(k, of: 5, odds: 1).chance - chance) < 1e-12)
  }
  #expect(abs(binomialAtMost(0, of: 3, odds: 1.0 / 3).chance - 27.0 / 64) < 1e-12)
  #expect(binomialAtMost(1_000_000, of: 1_000_010, odds: 1e-9).chance == 1)
  #expect(binomialAtMost(10, of: 1_000_000, odds: 1).chance == 0)
}

/// The runs a verdict waits for: those whose half would show the fall, or as many as tell the return though it runs a
/// standard deviation under what is predicted. On one edge and on the next larger, the latter holds and it did not.
@Test func aReturnIsWaitedForUntilItShowsThoughItRunsALittleUnder() {
  #expect(predictedRunsThatShowAReturn(from: 0, of: 1_000) == 40)
  let runs = predictedRunsThatShowAReturn(from: 17, of: 35)
  func shows(_ runs: Double) -> Bool {
    binomialAtMost(
      17, of: 17 + Int(holding: (runs - runs.squareRoot()).rounded(.down)), odds: 35 / runs
    )
    .chance < 0.01
  }
  #expect(runs > 40)
  #expect(shows(runs))
  #expect(!shows(runs / 1.1))
}

/// A fall is under half and more than chance: 10 of 20 expected are half, and fall so one time in a hundred.
@Test func aFallIsHalfAndMoreThanChance() {
  func fell(_ count: Int, _ expected: Double) -> Bool {
    Domain.fell(Sampled(records: count), expected: Expected(count: expected))
  }
  #expect(!fell(10, 20))
  #expect(fell(5, 20))
  #expect(fell(50, 100))
  #expect(!fell(51, 100))
}

/// The rate an origin's missing runs are counted at: the lowest any of its processes or installs may still have sent by
/// since the window began, as they take a new rate over a day.
@Test func theLeastRateIsOfThoseHeldSinceThen() throws {
  let (tenth, half) = (
    try #require(SamplingRate(rawValue: 0.1)), try #require(SamplingRate(rawValue: 0.5))
  )
  let hour: Int64 = 3_600_000_000
  let settings = ServiceSettings.initial.settingRate(tenth, at: at).settingRate(
    half, at: at.adding(hour))
  #expect(settings.leastRate(since: at) == tenth)
  // raised an hour before the window, and still held by some
  #expect(settings.leastRate(since: at.adding(2 * hour)) == tenth)
  #expect(settings.leastRate(since: at.adding(hour + rateHeldFor)) == tenth)
  #expect(settings.leastRate(since: at.adding(hour + rateHeldFor + 1)) == half)
  // set once more inside the window, when what it replaced first is no longer taken, but was when the window began
  let again = settings.settingRate(.whole, at: at.adding(3 * hour + rateHeldFor))
  #expect(!again.holds(tenth, at: at.adding(3 * hour + rateHeldFor)))
  #expect(again.leastRate(since: at.adding(hour + rateHeldFor)) == tenth)
}

/// A count at one rate on both days is itself: 40 records' weights at 0.03 come back as 39.99999999999999 runs.
@Test func aDaysRunsAtOneRateAreTheirCount() throws {
  for hundredths in 1...99 {
    let rate = try #require(SamplingRate(rawValue: Double(hundredths) / 100))
    func runs(_ sampled: Int) -> OriginRuns {
      var weight = 0.0
      for _ in 0..<sampled { weight += 1 / rate.rawValue }
      return OriginRuns(
        count: Counted(sampled: Sampled(records: sampled), estimated: Estimated(weight: weight)),
        failed: .zero)
    }
    let origin = OriginWindow(
      before: runs(40),
      after: OriginSeen(origin: ServiceID(rawValue: 1), runs: runs(20), leastRate: rate))
    let day = dayCompared([origin], { $0.before }, in: [origin.after])
    #expect(day.expected.count == 40, "at \(rate.rawValue)")
    #expect(day.seen.records == 20, "at \(rate.rawValue)")
    #expect(day.unchanged.count == 20, "at \(rate.rawValue)")
  }
}

/// The two days of an origin that stayed at half its runs, or fell to it, are told apart however few runs its least rate
/// leaves of them: fewer than one, a count of whole records says neither.
@Test func anOriginFallsByItsShareAndNotByWholeRecords() throws {
  func fell(_ before: Int, to after: Int, sampledAt rate: Double) throws -> Bool {
    let origin = OriginWindow(
      before: OriginRuns(count: .whole(before), failed: .zero),
      after: OriginSeen(
        origin: ServiceID(rawValue: 1), runs: OriginRuns(count: .whole(after), failed: .zero),
        leastRate: try #require(SamplingRate(rawValue: rate))))
    return !fallenOrigins([origin]).isEmpty
  }
  #expect(try fell(15, to: 6, sampledAt: 0.1), "to 0.4 of its runs")
  #expect(try !fell(10, to: 6, sampledAt: 0.08), "to 0.6 of its runs")
  for rate in [1, 0.1, 0.03, 0.000_001] {
    #expect(try fell(40, to: 20, sampledAt: rate), "to half, at \(rate)")
    #expect(try !fell(40, to: 21, sampledAt: rate), "to more than half, at \(rate)")
    #expect(try !fell(0, to: 0, sampledAt: rate), "from none, at \(rate)")
  }
}

/// The weights of a day's records come back a hair off their sum, which moves no origin that fell to half over it.
@Test func anOriginThatFellToHalfItsRecordsFell() throws {
  for hundredths in 1...99 {
    let rate = try #require(SamplingRate(rawValue: Double(hundredths) / 100))
    func runs(_ sampled: Int) -> OriginRuns {
      let weight = (0..<sampled).reduce(0.0) { sum, _ in sum + 1 / rate.rawValue }
      return OriginRuns(
        count: Counted(sampled: Sampled(records: sampled), estimated: Estimated(weight: weight)),
        failed: .zero)
    }
    let origin = OriginWindow(
      before: runs(40),
      after: OriginSeen(origin: ServiceID(rawValue: 1), runs: runs(20), leastRate: rate))
    #expect(fallenOrigins([origin]) == [origin], "at \(rate.rawValue)")
  }
}

/// A weight is one over a rate a caller gave, and no process ends by one that is past every Int.
@Test func aWeightPastEveryIntEndsNoProcess() async {
  await #expect(processExitsWith: .success) {
    var durations = DurationHistogram()
    durations.add(Estimated(weight: .infinity), toBucket: 1)
    #expect(durations.percentile(0.95) != nil)

    let runs = OriginRuns(
      count: Counted(sampled: Sampled(records: 40), estimated: Estimated(weight: .infinity)),
      failed: .zero)
    let origin = OriginWindow(
      before: runs, after: OriginSeen(origin: ServiceID(rawValue: 1), runs: runs, leastRate: .whole)
    )
    let day = dayCompared([origin], { $0.before }, in: [origin.after])
    #expect(day.seen.records == 0)
  }
}

/// The tail is asked inside a write: past ten spreads no term is left that adds to it, on either side of the mean.
@Test func aPoissonTailCostsItsSpreadAndNotItsCount() {
  let mean = 1e6
  for count in [997_000, 1_000_000] {
    let terms = poissonAtMost(count, mean).terms
    #expect(terms > 0, "\(count)")
    #expect(Double(terms) < 10 * mean.squareRoot(), "\(count)")
  }
}

/// A sum of the counts servers say may be of trillions, whose spread alone is millions, and a write is held while its chances
/// are asked: no term is summed at their own spread, nor at the odds that an exposure which shows a fall is looked for by, and at
/// each of the runs that show a return are looked for by, no more than ten spreads of the most variance that is.
@Test func aChanceOfTrillionsSumsFewTerms() {
  let trillions = 10_000_000_000_000
  #expect(poissonAtMost(trillions, 1e13).terms == 0)
  #expect(binomialAtMost(trillions, of: 2 * trillions, odds: 1).terms == 0)
  var runs = 40.0
  while runs < 1e9 {
    let seen = Int(holding: (runs - runs.squareRoot()).rounded(.down))
    let terms = binomialAtMost(trillions, of: trillions + seen, odds: 1e13 / runs).terms
    #expect(Double(terms) <= 10 * maxSummedVariance.squareRoot(), "\(terms) for \(runs) runs")
    runs *= 1.1
  }
  #expect(abs(exposureThatShowsAFall(to: trillions, from: trillions) - 1) < 1e-5)
  #expect(predictedRunsThatShowAReturn(from: trillions, of: 1e13) > 0)
}

/// Where a tail is no longer summed, on either side of the mean and as far out as the least chance a rule asks for, its
/// chance is the sum's within six thousandths of it.
@Test func aChanceIsTheSummedOneWhereItIsNoLongerSummed() {
  /// The chance of at most `k`, and of more, of events whose likelihood each `next` gives from the one before.
  func summed(_ k: Int, mean: Double, first: Double, next: (Int) -> Double, before: (Int) -> Double)
    -> Double
  {
    var (tail, term) = (0.0, first)
    let isUnder = Double(k) < mean
    var i = k
    while term > tail * 1e-17 {
      if isUnder {
        tail += term
        term *= before(i)
        i -= 1
      } else {
        term *= next(i)
        tail += term
        i += 1
      }
    }
    return tail
  }
  let mean = 1_000_001.0
  for spreads in [-3.1, -2.3, -1.6, -0.5, 0.5, 1.6, 2.3, 3.1] {
    let k = Int(holding: mean + spreads * mean.squareRoot())
    let chance = poissonAtMost(k, mean)
    #expect(chance.terms == 0)
    let tail = summed(
      k, mean: mean, first: exp(Double(k) * log(mean) - mean - lgamma(Double(k) + 1)),
      next: { mean / Double($0 + 1) }, before: { Double($0) / mean })
    let found = spreads < 0 ? chance.chance : 1 - chance.chance
    #expect(abs(found / tail - 1) < 0.006, "\(spreads) spreads: \(found) for \(tail)")
  }
  for (n, odds) in [(4_000_001, 1.0), (103_000_000, 0.01), (103_000_000, 100)] {
    let mean = Double(n) * odds / (1 + odds)
    for spreads in [-3.1, -2.3, -1.6, -0.5, 0.5, 1.6, 2.3, 3.1] {
      let k = Int(holding: mean + spreads * (mean / (1 + odds)).squareRoot())
      let first = exp(
        lgamma(Double(n) + 1) - lgamma(Double(k) + 1) - lgamma(Double(n - k) + 1)
          + Double(k) * log(odds) - Double(n) * log1p(odds))
      let tail = summed(
        k, mean: mean, first: first, next: { Double(n - $0) * odds / Double($0 + 1) },
        before: { Double($0) / (Double(n - $0 + 1) * odds) })
      let chance = binomialAtMost(k, of: n, odds: odds).chance
      let found = spreads < 0 ? chance : 1 - chance
      #expect(abs(found / tail - 1) < 0.006, "\(k) of \(n): \(found) for \(tail)")
    }
  }
  // so many that the digits of their factorials are lost, few of which are on one side
  let trillions = 100_000_000_000_000
  let atMostThree = exp(-1) * (1 + 1 + 1 / 2.0 + 1 / 6.0)
  #expect(abs(binomialAtMost(3, of: trillions, odds: 1e-14).chance - atMostThree) < 1e-9)
  let allButThree = binomialAtMost(trillions - 4, of: trillions, odds: 1e14).chance
  #expect(abs(allButThree - (1 - atMostThree)) < 1e-9)
}

/// A time an answer wrote is the next call's argument as it stands, and no other form is taken for another time.
@Test func aTimeIsReadInTheFormAnAnswerWritesAlone() {
  let whole = Timestamp(rawValue: 1_797_940_800_000_000)
  for milliseconds: Int64 in [0, 1, 120, 999] {
    let time = whole.adding(milliseconds * 1_000)
    #expect(Domain.time(shown: shown(time)) == time)
  }
  #expect(shown(whole.adding(120_000)) == "2026-12-22T12:00:00.120Z")
  let before = Timestamp(rawValue: -1_000)
  #expect(time(shown: shown(before)) == before, "\(shown(before))")
  for other in [
    "", "now", "2026-12-22", "2026-12-22T12:00:00", "2026-12-22T12:00:00+08:00",
    "2026-12-22T12:00:00.1Z", "2026-12-22T12:00:00.000Z", "2026-12-22T12:00:00.-12Z",
    "2026-12-22T12:00:00.9223372036854775807Z", "2026-13-22T12:00:00Z", "2026-02-30T12:00:00Z",
    " 2026-12-22T12:00:00Z", "2026-12-22T12:00:00.120Z.120Z", "1797940800000",
  ] {
    #expect(time(shown: other) == nil, "\(other)")
  }
}

/// A year of nine digits and more is past what a `Timestamp` holds, and one that is no time a call can name ends no
/// server.
@Test func aYearPastEveryTimestampIsNoTime() async {
  await #expect(processExitsWith: .success) {
    for year in ["294248", "292278994", "292278995", "999999999", "9999999999"] {
      for rest in ["-01-01T00:00:00Z", "-12-31T23:59:59.999Z"] {
        #expect(time(shown: year + rest) == nil, "\(year)\(rest)")
      }
    }
    // the last whole second and millisecond that one holds
    for last in ["294247-01-10T04:00:54Z", "294247-01-10T04:00:54.775Z"] {
      #expect(time(shown: last).map(shown) == last)
    }
  }
}

/// What is left out is counted, no scalar is cut in two, and the whole with its count is within the bound.
@Test func aTextPastItsBoundSaysHowMuchOfItWent() {
  #expect(bounded("購物車", to: 9) == "購物車")
  let long = String(repeating: "購", count: 100)
  #expect(bounded(long, to: 30) == String(repeating: "購", count: 6) + "+282_bytes")
  // one Character of any length is many scalars
  let joined = "e" + String(repeating: "\u{301}", count: 1_000)
  #expect(bounded(joined, to: 64).utf8.count <= 64)
  #expect(bounded(joined, to: 64).hasSuffix("+1948_bytes"))
}

/// What vigil cuts of a text ends as what each SDK cuts of one, to the byte, so it is said in one way whoever cut it:
/// sdk/testdata/cuts.json, which Python wrote apart from both.
@Test func aTextIsCutAsTheSDKsCutIt() throws {
  struct Vectors: Decodable {
    struct Case: Decodable {
      var text: String
      var limit: Int
      var cut: String
    }
    var cases: [Case]
  }
  let file = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../../sdk/testdata/cuts.json")
  let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
  #expect(vectors.cases.count >= 9)
  for vector in vectors.cases {
    #expect(Array(bounded(vector.text, to: vector.limit).utf8) == Array(vector.cut.utf8))
  }
}

@Test func anIDHasTheFormOfItsKind() {
  let uuid = "1c7f4b6f-7d2e-4f60-8b8c-3d4e5f6a7b8c"
  #expect(SymbolFileKind.machO.isAnID(uuid))
  for none in [
    uuid.uppercased(), String(uuid.dropLast()), uuid + "0", String(uuid.dropLast()) + "g",
    uuid.replacing("-", with: ""), "", "1c7f4b6f7-d2e-4f60-8b8c-3d4e5f6a7b8c",
  ] {
    #expect(!SymbolFileKind.machO.isAnID(none), "\(none)")
  }
  #expect(SymbolFileKind.elf.isAnID("ebd996d6f8168c0919d9d8c41867b9bf28f72a65"))
  #expect(!SymbolFileKind.elf.isAnID("ebd996d6 "))
  #expect(!SymbolFileKind.elf.isAnID(String(repeating: "a", count: 129)))
}

/// Files that were taken away with no other in their place nobody has opened there. Another file at the path a program may have
/// opened, whatever became of the log, and so it may have where the log's index went alone or either is another's.
@Test(
  arguments: [
    ([("vigil.db", .missing)], nil),
    ([("vigil.db", .missing), ("vigil.db-wal", .missing), ("vigil.db-shm", .missing)], nil),
    ([("vigil.db", .missing), ("vigil.db-wal", .missing)], nil),
    ([("vigil.db", .missing), ("vigil.db-shm", .missing)], "the database's -shm file went"),
    ([("vigil.db", .missing), ("vigil.db-wal", .replaced)], "another log or -shm file"),
    (
      [("vigil.db", .missing), ("vigil.db-wal", .missing), ("vigil.db-shm", .replaced)],
      "another log or -shm file"
    ),
    ([("vigil.db", .replaced)], "another file"),
    ([("vigil.db", .replaced), ("vigil.db-wal", .missing)], "another file"),
    ([("vigil.db", .emptied)], "the database's file is still"),
    ([("vigil.db-wal", .missing)], "the database's file is still"),
    ([], "the database's file is still"),
  ] as [([(String, DatabaseLost.LostFile.Loss)], String?)])
func aCopyIsInDoubtWhereTheLogsRowsMayBeGone(
  _ lost: [(String, DatabaseLost.LostFile.Loss)], _ doubt: String?
) {
  let found = DatabaseLost(files: lost.map { .init(name: $0.0, loss: $0.1) }, error: nil).doubt
  #expect(found?.hasPrefix(doubt ?? "") == doubt.map { _ in true }, "\(found ?? "none")")
}
