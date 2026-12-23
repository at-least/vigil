import Domain
import Service
import Testing

private let day: Int64 = 86_400_000_000
/// 2026-12-22T12:00:00Z.
private let minute = Timestamp(rawValue: 1_797_940_800_000_000)

/// Counts are kept by the minute, so a window whose end was left out holds no minute still filling: asked again within
/// the minute, a list of groups or operations is in the same order, and its next page follows the first.
@Test func aWindowOfCountsLeftOutEndsAtTheLastWholeMinute() throws {
  for into in [0, 1, 59_999_999] as [Int64] {
    let read = try window(from: nil, to: nil, now: minute.adding(into), by: .servers)
    #expect(read.from == minute.adding(-day), "\(into)")
    #expect(read.to == minute.adding(-1_000), "\(into)")
    #expect(read.minutes == minute.minute - 1_440...minute.minute - 1, "\(into)")
  }
  let from = try window(from: minute.adding(-day / 2), to: nil, now: minute.adding(7), by: .servers)
  #expect(from.from == minute.adding(-day / 2))
  #expect(from.to == minute.adding(-1_000))
}

/// A line is read by its own time, so the last ones are those of now.
@Test func aWindowOfLinesLeftOutEndsNow() throws {
  let now = minute.adding(30_000_000)
  let read = try window(from: nil, to: nil, now: now, by: .instances)
  #expect(read.from == now.adding(-day))
  #expect(read.to == now)
}

/// A window that starts in the minute still filling holds no whole one, so it is refused, and as one whose end the call
/// did not name: the refusal says where that end is, and not that a `to` was given.
@Test func aWindowFromTheMinuteStillFillingIsRefusedByTheEndItLeftOut() {
  let now = minute.adding(30_000_000)
  let end = minute.adding(-1_000)
  #expect(
    throws: QueryRefusal.fromAfterTo(
      Window(from: minute, to: end, keptFrom: nil), isToLeftOut: true)
  ) { try window(from: minute, to: nil, now: now, by: .servers) }
  #expect(
    throws: QueryRefusal.fromAfterTo(
      Window(from: minute, to: end, keptFrom: nil), isToLeftOut: false)
  ) { try window(from: minute, to: end, now: now, by: .servers) }
}
