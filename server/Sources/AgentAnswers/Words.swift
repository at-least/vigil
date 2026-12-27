import Domain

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
