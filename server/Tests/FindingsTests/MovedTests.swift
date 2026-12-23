import Domain
import Findings
import Testing

/// An operation's runs on each side of a deploy: how many, how many failed, and how long each took.
private func operation(
  _ name: String, before: (runs: Int, failed: Int, milliseconds: Int64),
  after: (runs: Int, failed: Int, milliseconds: Int64)
) -> OperationWindow {
  func counts(_ side: (runs: Int, failed: Int, milliseconds: Int64)) -> OperationCounts {
    var durations = DurationHistogram()
    if side.runs > 0 {
      durations.add(
        Estimated(weight: Double(side.runs)),
        toBucket: durationBucket(of: side.milliseconds * 1_000)
      )
    }
    return OperationCounts(
      count: .whole(side.runs), failed: Sampled(records: side.failed),
      problems: WholeCount(problems: side.failed), durations: durations)
  }
  func runs(_ side: (runs: Int, failed: Int, milliseconds: Int64)) -> OriginRuns {
    OriginRuns(count: .whole(side.runs), failed: Sampled(records: side.failed))
  }
  return OperationWindow(
    name: name, before: counts(before), after: counts(after),
    origins: [
      OriginWindow(
        before: runs(before),
        after: OriginSeen(
          origin: ServiceID(rawValue: 1), runs: runs(after), leastRate: .whole))
    ])
}

@Test func theOperationsMovedMostAreThoseMoreThanNoiseMoved() {
  let operations = [
    // one failure of a rare operation is half its runs, and says less than a tenth of a busy one's
    operation("rare", before: (2, 0, 100), after: (2, 1, 100)),
    operation("busy", before: (1_000, 0, 100), after: (1_000, 100, 100)),
    operation("slower", before: (1_000, 0, 100), after: (1_000, 0, 900)),
    // a p95 is read somewhere in its bucket: one no rule calls slower did not move
    operation("still", before: (1_000, 10, 100), after: (1_000, 10, 140)),
    operation("gone", before: (1_000, 900, 100), after: (0, 0, 0)),
  ]
  #expect(movedMost(operations, limit: 5).map(\.name) == ["slower", "busy", "rare"])
  #expect(movedMost(operations, limit: 1).map(\.name) == ["slower"])
  let busy = movedMost(operations, limit: 2).last
  #expect(busy?.before.failed == 0)
  #expect(busy?.after.failed == 0.1)
}

/// An operation new in the release is told by its failures: nothing before is what they are compared with.
@Test func anOperationNewInTheReleaseMovedByItsFailures() {
  let moved = movedMost(
    [
      operation("new and failing", before: (0, 0, 0), after: (100, 50, 100)),
      operation("new and well", before: (0, 0, 0), after: (100, 0, 100)),
    ], limit: 5)
  #expect(moved.map(\.name) == ["new and failing"])
  #expect(moved.first?.before.failed == nil)
}

/// The share is over what the runs stand for: each origin's failures sampled weigh as its runs do, or an app sampled at
/// a tenth would count for a tenth of its failures.
@Test func aShareOfFailuresWeighsEachOriginByItsOwnRuns() {
  func runs(_ sampled: Int, _ estimated: Double, failed: Int) -> OriginRuns {
    OriginRuns(
      count: Counted(
        sampled: Sampled(records: sampled), estimated: Estimated(weight: estimated)),
      failed: Sampled(records: failed))
  }
  // 100 of 1,000 fail in the one, none of the other's 1,000
  #expect(failureShare(of: [runs(100, 1_000, failed: 10), runs(1_000, 1_000, failed: 0)]) == 0.05)
  #expect(failureShare(of: [runs(0, 0, failed: 0)]) == nil)
  #expect(failureShare(of: []) == nil)
}
