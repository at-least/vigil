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
