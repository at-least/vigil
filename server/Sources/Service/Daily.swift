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
  /// It deleted the rows past their keeping, and this many days' directories of bodies.
  case swept(Swept, days: Int)
}

extension Service {
  /// Once a day: opens the untracked findings, in a write transaction, then sweeps what is past its keeping, the rows
  /// in a transaction of their own before their days' files. `did` is told each deed once it is committed, so where a
  /// later step throws, those before it are said all the same.
  public func dailyPass(now: Timestamp, did: (DailyDeed) -> Void) async throws {
    let weekFrom = now.adding(-untrackedWeek)
    let opened = try await store.write { tx in
      var opened: [(project: String, finding: FindingID, subject: Untracked.Subject)] = []
      for project in try tx.read.projects() {
        let groups = try tx.read.unnamedGroupWeeks(
          project: project.id, fromMinute: weekFrom.minute, toMinute: now.minute
        ).map {
          UntrackedCandidate(
            week: Untracked(
              subject: .group($0.group, installs: $0.installs), events: $0.events,
              exposure: $0.units, from: weekFrom, to: now),
            kind: $0.outcome == .loggedError ? .loggedError : .crashOrHang,
            isJudgedByAWatchingDeploy: $0.isJudgedByAWatchingDeploy)
        }
        let operations = try tx.read.unnamedOperationWeeks(
          project: project.id, fromMinute: weekFrom.minute, toMinute: now.minute
        ).map {
          UntrackedCandidate(
            week: Untracked(
              subject: .operation(service: $0.service, name: $0.name),
              events: $0.counts.problems.problems, exposure: $0.counts.count, from: weekFrom,
              to: now),
            kind: .operation, isJudgedByAWatchingDeploy: $0.isJudgedByAWatchingDeploy)
        }
        let toOpen = untrackedToOpen(
          groups + operations, openUntracked: try tx.read.openUntrackedCount(project: project.id))
        for week in toOpen {
          let finding = try tx.openUntracked(project: project.id, week, by: vigil, at: now)
          opened.append((project.slug, finding, week.subject))
        }
      }
      return opened
    }
    for one in opened {
      did(.opened(project: one.project, finding: one.finding, subject: one.subject))
    }
    let (eventsBefore, aggregatesBefore) = sweepBounds(
      now: now, watching: try await store.read { tx in try tx.watchingDeploys() })
    let swept = try await store.write { tx in
      try tx.sweep(eventsBefore: eventsBefore, aggregatesBefore: aggregatesBefore)
    }
    var days = 0
    // told however the deletion of the folders ends, with those it came to
    defer { did(.swept(swept, days: days)) }
    try blobs.deleteDays(before: eventsBefore.day) { days += 1 }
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
