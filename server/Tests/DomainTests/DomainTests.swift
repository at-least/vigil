import Foundation
import Testing
import VigilWire

@testable import Domain

func json(_ value: some Encodable) throws -> String {
  String(decoding: try OneRPCWire.json(of: value, nameOfTheWhole: "the value"), as: UTF8.self)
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

/// The stored histograms are keyed by a bucket's index, so a bound that moved would read every stored one wrong.
@Test func theDurationBucketsAreTwentyADecadeFromAMillisecond() {
  #expect(durationBuckets.count == 121)
  #expect(durationBuckets.first == 1_000)
  #expect(durationBuckets.last == 1_000_000_000)
  #expect(durationBuckets[20] == 10_000)
  #expect(durationBuckets[66] == 1_995_000)
  #expect(durationBucket(of: 0) == 0)
  #expect(durationBucket(of: 1_000) == 0)
  #expect(durationBucket(of: 1_001) == 1)
  #expect(durationBucket(of: 1_000_000_001) == 121)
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
