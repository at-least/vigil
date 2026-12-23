import Foundation

/// A time as every answer writes it and every argument takes it: `2026-12-23T08:00:00Z`, with milliseconds where it has
/// any (`2026-12-23T08:00:00.120Z`), so a time an answer printed is the next call's argument as it stands.
public func shown(_ time: Timestamp) -> String {
  let second = time.milliseconds.floorDivided(by: 1_000)
  let milliseconds = time.milliseconds - second * 1_000
  // the whole second alone goes through Date, whose fraction of a second is a Double's and loses a millisecond
  let whole = Date(timeIntervalSince1970: Double(second)).formatted(.iso8601)
  guard milliseconds > 0 else { return whole }
  return whole.dropLast() + "." + String(String(1_000 + milliseconds).dropFirst()) + "Z"
}

/// The time `text` writes as `shown` does; nil for any other form, a day alone or an offset from UTC among them.
public func time(shown text: String) -> Timestamp? {
  var whole = text
  var milliseconds: Int64 = 0
  if let point = text.firstIndex(of: ".") {
    let fraction = text[text.index(after: point)...]
    guard fraction.utf8.count == 4, fraction.last == "Z", let given = Int64(fraction.dropLast())
    else { return nil }
    milliseconds = given
    whole = text[..<point] + "Z"
  }
  guard let date = try? Date.ISO8601FormatStyle().parse(whole) else { return nil }
  // a whole second times 1,000 is exact in a Double as far as a `Timestamp` reaches
  let time = Timestamp(clampingMilliseconds: Int64(holding: date.timeIntervalSince1970 * 1_000))
    .adding(milliseconds * 1_000)
  // what the parser takes and `shown` does not write is another form
  return shown(time) == text ? time : nil
}

/// The time a query reads, whole milliseconds as `shown` writes them, both ends among them.
public struct Window: Equatable, Sendable {
  public var from: Timestamp
  public var to: Timestamp
  /// Where the kept data starts, when the window reaches before it.
  public var keptFrom: Timestamp?

  public init(from: Timestamp, to: Timestamp, keptFrom: Timestamp?) {
    self.from = from
    self.to = to
    self.keptFrom = keptFrom
  }

  /// The first time of the window that is kept, by the server's clock, which counts and what arrived are kept by. Not of
  /// lines by their own time: that is their instance's clock's, so one is kept from its arrival however old it is.
  public var first: Timestamp { max(from, keptFrom ?? from) }
  /// The last microsecond of its last millisecond: what arrived within it is shown at it.
  public var last: Timestamp { to.adding(999) }
  /// The minutes it touches, by which counts are kept.
  public var minutes: ClosedRange<Int64> { first.minute...max(first, last).minute }
  /// The hours it touches, by which installs are kept.
  public var hours: ClosedRange<Int64> { first.hour...max(first, last).hour }
}
