import Blobs
public import Domain
import Findings
import Foundation
public import Store
import Verify

/// One thing a daily pass did, which stands whatever comes after it.
public enum DailyDeed: Sendable {
  /// It opened an untracked finding.
  case opened(project: String, finding: FindingID, subject: Untracked.Subject)
  /// It deleted the rows past their keeping and the days' directories of bodies, all of them or, where it was stopped,
  /// some.
  case swept(Sweep)
}

/// What a sweep deleted and how long it took.
public struct Sweep: Sendable {
  public var rows = Swept()
  /// The transactions that deleted `rows`.
  public var pages = 0
  /// Days' directories of bodies.
  public var days = 0
  public var duration = Duration.zero
  /// The longest it went without a word to its caller: a page, with its wait for the writer, a day's directory, or what came
  /// after the last of them.
  public var longestStep = Duration.zero
}

extension Service {
  /// Once a day: opens the untracked findings, a project's in a transaction, then sweeps what is past its keeping, the
  /// rows `rowsAPage` at a time before their days' files, so what a stop leaves is the next pass's. `did` is told each deed
  /// once it is committed, so where a later step throws, those before it are said all the same; `wentOn` is called after
  /// each step, so the caller can tell a long pass from a stuck one.
  public func dailyPass(now: Timestamp, did: (DailyDeed) -> Void, wentOn: () -> Void) async throws {
    for project in try await store.read({ tx in try tx.projects() }) {
      let weeks = try await store.read { tx in
        try tx.untracked(
          of: project.id, from: now.adding(-untrackedWeek), to: now, mostOpen: untrackedPerProject)
      }
      if !weeks.isEmpty {
        let opened = try await store.write { tx in
          try tx.openUntracked(weeks, of: project.id, mostOpen: untrackedPerProject, by: vigil)
        }
        for one in opened {
          did(.opened(project: project.slug, finding: one.finding, subject: one.subject))
        }
      }
      wentOn()
    }
    let (eventsBefore, aggregatesBefore) = sweepBounds(
      now: now, watching: try await store.read { tx in try tx.watchingDeploys() })
    let clock = ContinuousClock()
    let began = clock.now
    var stepBegan = began
    var sweep = Sweep()
    func stepped() {
      let ended = clock.now
      sweep.longestStep = max(sweep.longestStep, ended - stepBegan)
      stepBegan = ended
      wentOn()
    }
    // told however the sweep ends, with what it came to, once a transaction of it was committed
    var isBegun = false
    defer {
      if isBegun {
        sweep.longestStep = max(sweep.longestStep, clock.now - stepBegan)
        sweep.duration = clock.now - began
        did(.swept(sweep))
      }
    }
    let keeping = TimedKeeping(at: now)
    func took(_ page: Swept) {
      sweep.rows += page
      // a page of the walk over the ends may find nothing to take
      if page != Swept() { sweep.pages += 1 }
      stepped()
    }
    // the runs go before the releases that they are of, and the hours of a group before the group
    var place = TimedSweepPlace.start
    while true {
      let page = try await store.write { [place] tx in
        try tx.sweepTimedPage(keeping, from: place, rows: rowsAPage)
      }
      isBegun = true
      guard let page else { break }
      place = page.next
      took(page.swept)
    }
    while true {
      let page = try await store.write { tx in
        try tx.sweepPage(
          eventsBefore: eventsBefore, aggregatesBefore: aggregatesBefore, rows: rowsAPage)
      }
      guard let page else { break }
      took(page)
    }
    try blobs.deleteDays(before: eventsBefore.day) {
      sweep.days += 1
      stepped()
    }
  }
}

/// Reports, lines and batches are kept from the start of the day `keptDays` ago, so a day's bodies go as one
/// directory; the counts as long, and back to the first minute a deploy still watching reads.
func sweepBounds(now: Timestamp, watching: [WatchedDeploy]) -> (
  eventsBefore: Timestamp, aggregatesBefore: Timestamp
) {
  let day: Int64 = 86_400_000_000
  let events = Timestamp(rawValue: (now.day - Int64(keptDays)) * day)
  let aggregates =
    ([now.minute - Int64(keptDays) * 1_440] + watching.map(\.earliestMinuteRead))
    .min() ?? now.minute
  return (events, Timestamp(rawValue: aggregates * 60_000_000))
}
