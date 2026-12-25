import Domain
import Testing

@testable import HTTP

private let start = ContinuousClock.now

/// A body that began `spans` before `start` and has brought `lately` in the span before `start`, where that is long enough ago.
private func body(
  _ number: Int, holding bytes: Int = leastBytesHeld, spansAgo spans: Int, lately: Int
) -> HeldBody {
  let began = start - paceSpan * spans
  var pace = Pace(began: began)
  pace.count(lately, at: spans == 0 ? start : start - .milliseconds(1))
  return HeldBody(
    number: number, owner: .keyed, bytes: bytes, read: lately, pace: pace, isBeingRead: true)
}

/// Bodies of consecutive numbers.
private func bodies(_ numbers: ClosedRange<Int>, spansAgo: Int, lately: Int) -> [HeldBody] {
  numbers.map { body($0, spansAgo: spansAgo, lately: lately) }
}

@Test func aPaceIsWhatCameInTheSpanThatRunsAndTheOneBefore() {
  var pace = Pace(began: start)
  #expect(pace.lately(at: start) == headStart)
  pace.count(10, at: start + paceSpan * 0.9)
  #expect(pace.lately(at: start + paceSpan * 1.9) == headStart + 10)
  #expect(pace.lately(at: start + paceSpan * 2) == 0)
  pace.count(3, at: start + paceSpan * 2.5)
  pace.count(4, at: start + paceSpan * 3)
  #expect(pace.lately(at: start + paceSpan * 3.9) == 7)
  #expect(pace.lately(at: start + paceSpan * 4) == 4)
  #expect(pace.lately(at: start + paceSpan * 9) == 0)
}

@Test func thoseThatBringNextToNothingGiveWayFirstWhereTheyHoldHalf() {
  let stalled = bodies(10...13, spansAgo: 3, lately: 5)
  let others =
    bodies(1...2, spansAgo: 0, lately: 0) + bodies(3...4, spansAgo: 9, lately: headStart)
  #expect(givesWay(among: others + stalled, at: start)?.number == 10)
}

/// A burst of new ones holds the greater half: one of them gives way, though each brought more than those that have gone on.
@Test func newOnesGiveWayToEachOtherWhileTheyAreTheGreaterHalf() {
  let uploads = bodies(1...3, spansAgo: 9, lately: headStart)
  let burst = bodies(4...7, spansAgo: 0, lately: 1 << 20)
  #expect(givesWay(among: uploads + burst, at: start)?.number == 4)
}

/// A body begins to come some time after its head, and calls that brought a byte came before it.
@Test func ofNewOnesTheOldestGivesWayAndNotTheOneWhoseBodyIsYetToCome() {
  let burst = bodies(1...4, spansAgo: 0, lately: 1)
  #expect(givesWay(among: burst + [body(5, spansAgo: 0, lately: 0)], at: start)?.number == 1)
}

/// Whoever came first does not keep the room by it.
@Test func theSlowestOfAllGivesWayWhereThoseThatHaveGoneOnAreTheGreaterHalf() {
  let slow = bodies(1...4, spansAgo: 9, lately: 3 * headStart)
  let slowest = body(5, spansAgo: 9, lately: headStart)
  let new = bodies(6...8, spansAgo: 0, lately: 1_000)
  #expect(givesWay(among: slow + [slowest] + new, at: start)?.number == 5)
}

/// The halves are of the room held, not of how many hold it.
@Test func aLargeUploadWeighsAsMuchAsItHolds() {
  let upload = body(1, holding: 5 * leastBytesHeld, spansAgo: 9, lately: 1 << 20)
  let burst = bodies(2...5, spansAgo: 0, lately: 1 << 21)
  #expect(givesWay(among: [upload] + burst, at: start)?.number == 1)
}

@Test func ofNoBodyNoneGivesWay() {
  #expect(givesWay(among: [], at: start) == nil)
}
