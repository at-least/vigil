import Domain
import Foundation
import Journal
import Testing
import Tools

@testable import HTTP
@testable import Ingest
@testable import Service

// Which lines of calls are written in a second and which wait, with neither a clock nor a journal.

private let shop = CallersKind.ofProject("shop")

private func registered(commits: Int, of project: String = "shop") -> Registered {
  Registered(
    project: project, service: "android", version: CallersText("1"),
    build: CallersText("\(commits)"), commits: commits,
    deploy: nil)
}

/// Brings `shop` to its bound in `second`, and leaves `waiting` more lines of one commit each.
private func pastTheBound(_ lines: inout LinesOfASecond, at second: Int64, waiting: Int) {
  for _ in 0..<linesOfAKindPerSecond {
    let line = lines.take(registered(commits: 1), of: shop, at: second)
    #expect(line != nil && line?.calls == nil)
  }
  for _ in 0..<waiting {
    let line = lines.take(registered(commits: 1), of: shop, at: second)
    #expect(line == nil)
  }
}

@Test func aWaitingLineGoesWithTheNextCallOfItsKindInANewSecond() throws {
  var lines = LinesOfASecond()
  pastTheBound(&lines, at: 10, waiting: 3)
  // another kind's goes by itself, and takes nothing of what waits
  let ofAnother = lines.take(
    registered(commits: 7, of: "bank"), of: .ofProject("bank"), at: 10)
  #expect(ofAnother?.commits == 7)
  let taken = lines.take(registered(commits: 5), of: shop, at: 11)
  let next = try #require(taken)
  #expect(next.calls == 4)
  #expect(next.commits == 8)
  let due = lines.due(at: 12)
  #expect(due.isEmpty)
  let left = lines.takeAll()
  #expect(left.isEmpty)
}

@Test func aWaitingLineIsDueOnceItsSecondHasPassedAndIsOneOfTheNextOnes() throws {
  var lines = LinesOfASecond()
  pastTheBound(&lines, at: 10, waiting: 3)
  let early = lines.due(at: 10)
  #expect(early.isEmpty)
  let due = lines.due(at: 11)
  #expect(due.count == 1)
  #expect((due.first as? Registered)?.calls == 3)
  let again = lines.due(at: 11)
  #expect(again.isEmpty)
  let taken = (1...linesOfAKindPerSecond).map { _ in
    lines.take(registered(commits: 1), of: shop, at: 11) != nil
  }
  #expect(taken.count { $0 } == linesOfAKindPerSecond - 1 && taken.last == false)
  let left = [lines.takeAll().count, lines.takeAll().count]
  #expect(left == [1, 0])
}

/// Of callers that vigil does not know one line a second is written, of one path each.
@Test func aStrangersFailureHasOneLineASecondOfAPath() {
  var lines = LinesOfASecond()
  func failure() -> Unexpected {
    Unexpected(method: "POST", path: CallersText("/p"), error: "e", calls: 1)
  }
  for path in ["/v1/SendBatch", "/mcp", nil] {
    let first = lines.take(failure(), of: .strangersFailure(path: path), at: 10)
    #expect(first?.calls == 1)
    let second = lines.take(failure(), of: .strangersFailure(path: path), at: 10)
    #expect(second == nil)
  }
  let due = lines.due(at: 11)
  #expect(due.count == 3)
}

/// The numbers of a line, by their names.
private func numbers(_ line: some CallersLine) -> [(name: String, value: Int64)] {
  Mirror(reflecting: line).children.compactMap { child in
    guard let name = child.label else { return nil }
    // by the type of its place, as a nil of any type is taken for a nil of every other
    switch type(of: child.value) {
    case is Int.Type, is Int?.Type: return (name, Int64(child.value as? Int ?? 0))
    case is Int64.Type, is Int64?.Type: return (name, child.value as? Int64 ?? 0)
    default: return nil
    }
  }
}

/// Every number of a line is the sum of the two that it stands for, but those of `newest`. A new one that `takeIn` leaves out fails this,
/// and so does one that the test gives no value.
private func expectSums<Line: CallersLine>(_ line: Line, _ earlier: Line, newest: [String] = []) {
  var together = line
  together.takeIn(earlier)
  let (ofLine, ofEarlier, ofBoth) = (numbers(line), numbers(earlier), numbers(together))
  #expect(!ofLine.isEmpty)
  for (place, one) in ofBoth.enumerated() {
    #expect(ofLine[place].value > 0 && ofEarlier[place].value > 0, "\(one.name) has no value here")
    #expect(
      one.value
        == (newest.contains(one.name)
          ? ofLine[place].value : ofLine[place].value + ofEarlier[place].value),
      "\(one.name)")
  }
}

@Test func eachNumberOfABatchsLineIsAddedUp() {
  func line(_ one: Int) -> TimedBatchStored {
    var stored = StoredTimedBatch()
    stored.runs = one
    stored.reports = 2 * one
    stored.isLaunchCounted = true
    stored.duplicateReports = 3 * one
    stored.pastDay = 4 * one
    stored.pastDayUnread = Array(repeating: .neverEnded, count: 5 * one)
    stored.inNoGroup = 6 * one
    stored.runsPastTheCounts = 7 * one
    stored.newReleasesLeftOut = 8 * one
    stored.keptLinesLeftOut = 9 * one
    stored.debugIDsLeftOut = 10 * one
    var leftOut = TimedLeftOut()
    leftOut.unreadable = 11 * one
    leftOut.tooOld = 12 * one
    leftOut.linesBefore = 13 * one
    leftOut.attributes = 14 * one
    leftOut.rules = 15 * one
    leftOut.droppedBatches = 16 * one
    leftOut.droppedRecords = 17 * one
    leftOut.droppedLines = 18 * one
    let batch = TimedBatch(
      batchID: "b", service: "ios", release: ReleaseName(version: "1", build: "1"), counts: true,
      instance: "i",
      sender: .server(
        TimedProcess(
          host: "web-1", startedAt: Timestamp(rawValue: 0), stoppedAt: nil)), runs: [],
      reports: [], moreErrors: [], rules: [], leftOut: leftOut)
    var line = TimedBatchStored(stored, of: batch, project: "shop")
    line.calls = one
    return line
  }
  expectSums(line(1), line(100))
}

@Test func eachNumberOfARegistrationsLineIsAddedUpButItsDeploy() {
  func line(_ one: Int) -> Registered {
    var line = registered(commits: one)
    line.deploy = Int64(one)
    line.calls = one
    return line
  }
  expectSums(line(1), line(100), newest: ["deploy"])
  var without = line(1)
  without.deploy = nil
  without.takeIn(line(100))
  #expect(without.deploy == 100)
}

@Test func eachNumberOfAToolsLineIsAddedUp() throws {
  let tool = try #require(tools.first)
  func line(_ one: Int) -> ToolCalled {
    var line = ToolCalled(
      tool, Arguments([]), token: TokenName(rawValue: "daily-agent"), took: .milliseconds(one),
      refused: nil, bytes: 2 * one)
    line.calls = one
    return line
  }
  expectSums(line(1), line(100))
}

@Test func eachNumberOfALeftFilesLineIsAddedUp() {
  func line(_ one: Int) -> ReplacedSymbolFileLeft {
    ReplacedSymbolFileLeft(project: "shop", file: "f", error: "e", files: one)
  }
  expectSums(line(1), line(100))
}

/// A line that stands for an upload near the limit says so, whatever came after that one.
@Test func aStoredFilesLineKeepsWhatOneOfItsCallsWasToldOfTheLimit() {
  let told = nearLimit(bytes: symbolFileLimitBytes)
  var line = SymbolFileStored(project: "shop", symbolFiles: [], nearLimit: nil)
  line.takeIn(SymbolFileStored(project: "shop", symbolFiles: [], nearLimit: told))
  #expect(line.nearLimit == told)
  #expect(line.nearLimit != nil)
  #expect(line.calls == 2)
}
