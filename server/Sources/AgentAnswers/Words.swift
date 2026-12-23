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

/// A count of problems: `12`, or `>=1000000000` where a row may hold less than came (`isAtLeast`).
func shown(problems count: Int) -> String {
  (isAtLeast(count) ? ">=" : "") + String(count)
}

/// `share`, a rate of `count` problems, as a percentage: `>=12%` where a row may hold less than came.
func percent(_ share: Double, ofProblems count: Int) -> String {
  (isAtLeast(count) ? ">=" : "") + percent(share)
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
