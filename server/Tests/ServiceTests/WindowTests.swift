import Domain
import Service
import Testing

private let day: Int64 = 86_400_000_000
/// 2026-12-22T12:00:00Z.
private let minute = Timestamp(rawValue: 1_797_940_800_000_000)

/// A window that is not named is the day before now, and one of which an end is named ends now or begins a day before its end.
@Test func aWindowLeftOutIsTheDayBeforeNow() throws {
  let now = minute.adding(30_000_000)
  let whole = try askedWindow(from: nil, to: nil, now: now.adding(999))
  #expect(whole == Window(from: now.adding(-day), to: now, keptFrom: nil), "in whole milliseconds")
  let from = try askedWindow(from: now.adding(-day / 2), to: nil, now: now)
  #expect(from == Window(from: now.adding(-day / 2), to: now, keptFrom: nil))
  let to = try askedWindow(from: nil, to: minute, now: now)
  #expect(to == Window(from: minute.adding(-day), to: minute, keptFrom: nil))
}

/// The refusal of a window that begins after it ends says whether the call named that end.
@Test func aWindowThatBeginsAfterItsEndIsRefusedByTheEndItHas() {
  let later = minute.adding(1_000)
  for isToLeftOut in [true, false] {
    #expect(
      throws: QueryRefusal.fromAfterTo(
        Window(from: later, to: minute, keptFrom: nil), isToLeftOut: isToLeftOut)
    ) { try askedWindow(from: later, to: isToLeftOut ? nil : minute, now: minute) }
  }
}
