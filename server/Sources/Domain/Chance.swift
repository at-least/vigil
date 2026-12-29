import Foundation

/// How many of so many: the events of a group among launches or requests, the runs of an end among those of its name.
public struct Share: Equatable, Sendable, Codable {
  /// Of one group there may be more events than there are runs.
  public var count: Int
  public var of: Int

  /// Each held to what one row of counts holds, so that no sum of theirs passes what the test of chance reckons with.
  public init(_ count: Int, of whole: Int) {
    self.count = min(max(0, count), maxStoredCount)
    of = min(max(0, whole), maxStoredCount)
  }

  /// 0 of none.
  public var rate: Double { of == 0 ? 0 : Double(count) / Double(of) }

  public static func + (a: Share, b: Share) -> Share { Share(a.count + b.count, of: a.of + b.of) }
}

/// An unchanged rate divides the events so between the runs before and since less often than this: then a share rose. It is of all
/// that one look asks together (`hasRisen(asking:)`).
public let riseChance = 0.001

/// The same of a share that fell, which a fix is judged by: it is asked of one problem that somebody marked.
public let fallChance = 0.01

/// How many times the share before one is at the least that rose: of many runs the test tells the smallest difference too, which is
/// no fault to mend. A p95 is slower by the same. A guess, measured on no app.
public let leastRise = 1.5

/// How much of what a share had risen by may be left where a fix holds.
public let leftOfAFixedRise = 0.2

extension Share {
  /// How often an unchanged rate would divide the events so between the runs `before` and these, where the share is `least` times
  /// that one at the least: nil where it is not. Of the events of an unchanged rate each is before or since by the runs of either, so
  /// the count since is binomial.
  public func chanceOfRise(over before: Share, least: Double = leastRise) -> Double? {
    guard count > 0, of > 0, before.of > 0, rate >= least * before.rate else { return nil }
    return chanceOfAtLeast(count, of: count + before.count, odds: Double(of) / Double(before.of))
  }

  /// The same of a share that is held against one that stands. `before` may be low by chance, of so few runs as there were, or of days on which
  /// it was, and is asked again and again. The runs that came between the two, `earlier`, say what the share is too, with it while they are fewer
  /// and better alone from then on (`isUsual`): the rise has to be none that chance explains over that either. Alone they are held against
  /// `later`, which is this share, or what of its runs is of the kind that `earlier` counts.
  public func chanceOfRise(over before: Share, and earlier: Share, holding later: Share) -> Double?
  {
    guard let alone = chanceOfRise(over: before) else { return nil }
    let chance =
      earlier.isUsual(beside: before)
      ? later.chanceOfRise(over: earlier, least: 1)
      : chanceOfRise(over: before + earlier, least: 1)
    return chance.map { max(alone, $0) }
  }

  /// Whether these runs say alone what a share is, as they are no fewer than those of `before`.
  public func isUsual(beside before: Share) -> Bool { of >= before.of }

  /// Whether the share rose over `before`, where a look asks this of so many (`asking`).
  public func hasRisen(over before: Share, least: Double = leastRise, asking: Int = 1) -> Bool {
    chanceOfRise(over: before, least: least).map { isARise($0, asking: asking) } ?? false
  }

  /// Whether the share fell under `before`.
  public func hasFallen(under before: Share) -> Bool {
    guard of > 0, before.of > 0 else { return false }
    return chanceOfAtMost(count, of: count + before.count, odds: Double(of) / Double(before.of))
      .chance
      < fallChance
  }
}

/// Whether a rise that would come so often by chance is told by a look that asks of so many.
public func isARise(_ chance: Double, asking: Int) -> Bool {
  chance < riseChance / Double(max(1, asking))
}

/// What the counts since a fix say of a share that had risen.
public enum FixTold: Equatable, Sendable {
  case holds
  /// Too little to judge: so many runs in all would tell, were there no other event. Nil where no number that a row holds would.
  case tooFew(runsThatTell: Int?)
}

/// Whether the share fell from `during` the problem, and under a fifth is left of what it had risen by over the one `before` it.
public func isFixed(_ since: Share, during: Share, before: Share) -> FixTold {
  let most = before.rate + (during.rate - before.rate) * leftOfAFixedRise
  func holds(_ runs: Int) -> Bool {
    let since = Share(since.count, of: runs)
    return since.of > 0 && since.rate <= most && since.hasFallen(under: during)
  }
  if holds(since.of) { return .holds }
  guard during.rate > before.rate, holds(maxStoredCount) else { return .tooFew(runsThatTell: nil) }
  // both conditions hold of more runs once they hold of some
  var (low, high) = (since.of, maxStoredCount)
  while high - low > 1 {
    let middle = (low + high) / 2
    if holds(middle) { high = middle } else { low = middle }
  }
  return .tooFew(runsThatTell: high)
}

/// P(X ≥ k) of n events that are each counted with `odds` to 1, as `chanceOfAtMost` of the others.
func chanceOfAtLeast(_ k: Int, of n: Int, odds: Double) -> Double {
  odds > 0 ? chanceOfAtMost(n - k, of: n, odds: 1 / odds).chance : (k > 0 ? 0 : 1)
}

/// The most variance of a count whose tail is summed term by term, some ten spreads of it: ten thousand terms at this one. Past it
/// `chanceOfAtMost` answers at once by the normal distribution, whose edge is off by about one event there.
let maxSummedVariance = 1e6

/// P(X ≤ k) of n events that are each counted with `odds` to 1. The tail on k's side of the mean is summed, from k outwards, where
/// each term is smaller than the last, so its cost is the spread of X and never k, and past `maxSummedVariance` nothing is summed.
/// `terms` is how many it summed. No count is past two of `Share`'s, whose factorials' logarithms are exact enough.
func chanceOfAtMost(_ k: Int, of n: Int, odds: Double) -> (chance: Double, terms: Int) {
  guard k < n, odds > 0 else { return (1, 0) }
  guard k >= 0 else { return (0, 0) }
  let mean = Double(n) * odds / (1 + odds)
  let variance = mean / (1 + odds)
  guard variance <= maxSummedVariance else {
    return (erfc((mean - Double(k) - 0.5) / (2 * variance).squareRoot()) / 2, 0)
  }
  func term(_ i: Int) -> Double {
    func logFactorial(_ n: Int) -> Double { lgamma(Double(n) + 1) }
    return exp(
      logFactorial(n) - logFactorial(i) - logFactorial(n - i) + Double(i) * log(odds)
        - Double(n) * log1p(odds))
  }
  let isUnderTheMean = Double(k) < mean
  var i = isUnderTheMean ? k : k + 1
  var next = term(i)
  var (tail, terms) = (0.0, 0)
  while next > tail * 1e-17 {
    tail += next
    terms += 1
    if isUnderTheMean {
      guard i > 0 else { break }
      next *= Double(i) / (Double(n - i + 1) * odds)
      i -= 1
    } else {
      guard i < n else { break }
      next *= Double(n - i) * odds / Double(i + 1)
      i += 1
    }
  }
  return (min(1, max(0, isUnderTheMean ? tail : 1 - tail)), terms)
}
