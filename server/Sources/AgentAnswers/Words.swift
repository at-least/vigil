import Domain
import Foundation

/// An estimate with those sampled beside it, `1648/412`: the column's name says the two, as `sessions/sampled`.
func shown(_ count: Counted) -> String {
  "\(Int(holding: count.estimated.weight))/\(count.sampled.records)"
}

/// `1 report`, `2 reports`.
func counted(_ count: Int, _ noun: String) -> String {
  "\(count) \(noun)\(count == 1 ? "" : "s")"
}

/// What `atLeast` puts after a value, which the head line of each answer that can hold one says.
let atLeastLegend = "12+ is at least 12, where a count stopped at the most it holds"

/// `value`, `12+` where `isAtLeast`: the mark stands after it and is no `>`, which stands between two sides.
func atLeast(_ value: String, _ isAtLeast: Bool) -> String {
  value + (isAtLeast ? "+" : "")
}

/// A count of problems: `12`, or `1000000000+` where a row may hold less than came (`isAtLeast`).
func shown(problems count: Int) -> String {
  atLeast(String(count), isAtLeast(count))
}

/// `share`, a rate of `count` problems, as a percentage: `12%+` where a row may hold less than came.
func percent(_ share: Double, ofProblems count: Int) -> String {
  atLeast(percent(share), isAtLeast(count))
}

/// A share or a rate as a percentage, with one digit past the point under 10 and two under 1.
func percent(_ share: Double) -> String {
  let hundredths = (share * 10_000).rounded()
  let digits = hundredths >= 1_000 ? 0 : hundredths >= 100 ? 1 : 2
  return (share * 100).formatted(
    .number.precision(.fractionLength(0...digits)).grouping(.never)
      .locale(Locale(identifier: "en_US_POSIX"))) + "%"
}

/// A duration, or a percentile of some, in milliseconds with a tenth, `412.3ms`.
public func shownMilliseconds(_ microseconds: Int64) -> String {
  // a client's duration may be any number, and one added to the largest would stop the process
  let tenths = microseconds / 100 + (microseconds % 100 >= 50 ? 1 : 0)
  return tenths % 10 == 0 ? "\(tenths / 10)ms" : "\(tenths / 10).\(tenths % 10)ms"
}

/// Which releases no gap was read of, `count` of them; nil of none.
public func unreadReleasesWords(_ count: Int) -> String? {
  guard count > 0 else { return nil }
  return
    "gaps are read of the newest \(maxReleasesRead) releases of a service that are registered or a server's, and of "
    + "\(maxReleasesRead) that nobody registered, those with \(liveInstalls) installs or more first, then the newest: "
    + "\(count == 1 ? "1 other is" : "\(count) others are") not read, so what "
    + "\(count == 1 ? "it lacks" : "they lack") is in no gap, and no unregistered or tooManyDebugIDs line names \(count == 1 ? "it" : "them")"
}
