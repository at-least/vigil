import Foundation

/// Below this many sessions on a side, a crash rate is not compared, a release waits for at least this many, and a
/// fix is not judged on fewer: sessions sampled, as a test's power is in what was sampled (6.4).
public let minSessions = Sampled(records: 100)

/// `rose`'s thresholds: at least this many, at least `roseRatio` times the expected, and less likely than `roseP` by
/// chance.
public let roseMinCount = 5
public let roseRatio = 2.0
public let roseP = 0.001

/// Crashes sampled rose over what the sessions sampled predict.
public func rose(_ count: Sampled, expected: Expected<Sampled>) -> Bool {
  rose(count.records, expected.count)
}

/// A group's events rose over what the estimated units predict.
public func rose(_ count: WholeCount, expected: Expected<Estimated>) -> Bool {
  rose(count.problems, expected.count)
}

/// A p95 past this many times the one before is a slower operation, on at least `minOperationsForAP95` sampled on each
/// side: fewer read a percentile from a handful. Both are guesses, measured on no app.
public let slowerRatio = 1.5
public let minOperationsForAP95 = Sampled(records: 200)
/// A p95 found this many times the one before is told from a fixed one on `minOperationsForAP95`; one nearer it, on
/// `minOperationsToTellAP95`. Of latencies that spread widely, an unchanged p95 1.5 times the one before reads as a
/// fixed one 13 times in a hundred on 200 runs and under once on 1,000 (simulated).
public let clearlySlowerRatio = 2.0
public let minOperationsToTellAP95 = Sampled(records: 1_000)

/// Whether a p95 is past `slowerRatio` times `before`, both in microseconds.
public func isSlower(_ p95: Int64, than before: Int64) -> Bool {
  Double(p95) > slowerRatio * Double(before)
}

/// `fell`'s thresholds: an expectation of at least this many, at most this share of it left, and less likely than
/// `roseP` by chance. The first two are guesses, measured on no app.
public let fellMinExpected = 20.0
public let fellShare = 0.5

/// Operations sampled fell under what the window before predicts: by an app's sessions sampled, by a server's day before.
public func fell(_ count: Sampled, expected: Expected<Sampled>) -> Bool {
  expected.count >= fellMinExpected && count.amount <= fellShare * expected.count
    && poissonAtMost(count.records, expected.count).chance < roseP
}

/// The share of the opened rate a fixed rate is under.
public let fixedShareOfOpenedRate = 0.2
/// A count above the bound of a fixed rate is a recurrence when it is this unlikely at the bound: a rate back at its
/// level is above that level half the time. Of a verdict alone, which judges once.
public let aboveP = 0.05
/// Events after a fix show a lower rate than those before it when a rate that never changed divides them so less often
/// than this. A rate read off one or two events may be many times the true one, so a share of it alone shows nothing.
let fallenP = 0.01

/// How many times the exposure `opened` events were seen in another must hold, for `count` events in it to show that
/// the rate fell: of one rate, each event is in either exposure by its size, so the share of `count` is binomial.
public func exposureThatShowsAFall(to count: Int, from opened: Int) -> Double {
  // the chance falls as the exposure grows: the edge, by halves of its logarithm
  var (low, high) = (log(1e-9), log(1e9))
  for _ in 0..<60 {
    let middle = (low + high) / 2
    if binomialAtMost(count, of: opened + count, odds: exp(middle)) < fallenP {
      high = middle
    } else {
      low = middle
    }
  }
  return exp(high)
}

/// Whether an operation whose runs of a day fell to `opened` from `predicted` would be told back by a day at the level
/// before, though that day ran a standard deviation under it. A server's volume is found of no other: no later day holds
/// more, so no verdict could be counted on to settle its fix.
public func isToldBack(from opened: Int, to predicted: Expected<Sampled>) -> Bool {
  predictedRunsThatShowAReturn(from: opened, of: predicted.count) <= predicted.count
}

/// Whether `count` events over `exposure` show a lower rate than `opened` over `openedOver`, by the same test.
public func showsAFall<Population: Exposed>(
  to count: Int, over exposure: Population, from opened: Int, over openedOver: Population
) -> Bool {
  guard openedOver.amount > 0 else { return false }
  return binomialAtMost(count, of: opened + count, odds: exposure.amount / openedOver.amount)
    < fallenP
}

/// How many runs the level before a fall must predict of a window for an operation back at it to be told from the
/// `opened` of `predicted` it had fallen to, though it runs a standard deviation under what is predicted: a fall found
/// on few runs needs more of them. At least the count whose half is still `fellMinExpected`, so that a window which
/// shows no return can show the fall.
public func predictedRunsThatShowAReturn(from opened: Int, of predicted: Double) -> Double {
  var runs = fellMinExpected / fellShare
  while runs < 1e9 {
    let seen = Int(holding: (runs - runs.squareRoot()).rounded(.down))
    if binomialAtMost(opened, of: opened + seen, odds: predicted / runs) < fallenP { return runs }
    runs *= 1.1
  }
  return runs
}

/// The most variance of a count whose tail is summed term by term, some ten spreads of it: ten thousand terms at this one.
/// A sum of the counts servers say may be of trillions, and a look asks its tail sixty times inside a write, so past it
/// `chanceAtMost` answers at once, within a thousandth of the sum as far out as any rule asks.
let maxSummedVariance = 1e6

/// Past this many events the digits of their factorial no longer hold its difference from the next one's.
private let mostWithAFactorial = 1e12

/// How far `seen` is from the mean `expected` of a Poisson count: half its deviance, `seen·ln(seen/expected) − (seen −
/// expected)`.
private func halfDeviance(of seen: Double, from expected: Double) -> Double {
  let share = (seen - expected) / expected
  guard abs(share) < 0.01 else { return seen * log(seen / expected) - (seen - expected) }
  // so near the mean the two parts take each other's digits, and the first terms of their series are all there is
  let series =
    1.0 / 2 - share * (1.0 / 6 - share * (1.0 / 12 - share * (1.0 / 20 - share * (1.0 / 30))))
  return expected * share * share * series
}

/// P(X ≤ k) of a count of a large variance around `mean`, by `halfDeviance`, that of `k` and a half: the root of twice a
/// deviance is a normal deviate, on k's side of the mean.
private func chanceAtMost(_ k: Int, mean: Double, halfDeviance: Double) -> Double {
  let root = halfDeviance.squareRoot()
  return erfc(Double(k) + 0.5 < mean ? root : -root) / 2
}

/// P(X ≤ k) of n events that are each counted with `odds` to 1. The tail on k's side of the mean is summed, from k
/// outwards, where each term is smaller than the last, so its cost is the spread of X and never k: a fix of a group
/// with a million events asks this at each hourly look, inside a write. Past `maxSummedVariance` nothing is summed.
func binomialAtMost(_ k: Int, of n: Int, odds: Double) -> Double {
  guard k < n, odds > 0 else { return 1 }
  let mean = Double(n) * odds / (1 + odds)
  let meanOfOthers = Double(n) / (1 + odds)
  guard mean / (1 + odds) <= maxSummedVariance else {
    let seen = Double(k) + 0.5
    return chanceAtMost(
      k, mean: mean,
      halfDeviance: halfDeviance(of: seen, from: mean)
        + halfDeviance(of: Double(n) - seen, from: meanOfOthers))
  }
  // so many with so small a variance are nearly all on one side, and the few on the other are a Poisson count
  guard Double(n) <= mostWithAFactorial else {
    return odds < 1
      ? poissonAtMost(k, mean).chance : 1 - poissonAtMost(n - k - 1, meanOfOthers).chance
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
  var tail = 0.0
  while next > tail * 1e-17 {
    tail += next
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
  return isUnderTheMean ? tail : 1 - tail
}

/// `count` is at least `roseMinCount`, at least `roseRatio` times `expected`, and its Poisson tail is below `roseP`;
/// called by the typed `rose`s alone, which hold a count to its own population's expectation.
private func rose(_ count: Int, _ expected: Double) -> Bool {
  count >= roseMinCount && Double(count) >= roseRatio * expected
    && poissonTail(count, expected) < roseP
}

/// P(X ≥ k) for X ~ Poisson(lambda).
public func poissonTail(_ k: Int, _ lambda: Double) -> Double {
  max(0, 1 - poissonAtMost(k - 1, lambda).chance)
}

/// P(X ≤ k) for X ~ Poisson(lambda), summed as `binomialAtMost` is, so its cost is the spread of X and never k, and past
/// `maxSummedVariance` nothing is. `terms` is how many it summed.
func poissonAtMost(_ k: Int, _ lambda: Double) -> (chance: Double, terms: Int) {
  guard k >= 0 else { return (0, 0) }
  guard lambda > 0 else { return (1, 0) }
  guard lambda <= maxSummedVariance else {
    return (
      chanceAtMost(
        k, mean: lambda, halfDeviance: halfDeviance(of: Double(k) + 0.5, from: lambda)), 0
    )
  }
  let isUnderTheMean = Double(k) < lambda
  var i = isUnderTheMean ? k : k + 1
  // in log space, as lambda^i and i! overflow a Double
  var next = exp(Double(i) * log(lambda) - lambda - lgamma(Double(i) + 1))
  var tail = 0.0
  var terms = 0
  while next > tail * 1e-17 {
    tail += next
    terms += 1
    if isUnderTheMean {
      guard i > 0 else { break }
      next *= Double(i) / lambda
      i -= 1
    } else {
      i += 1
      next *= lambda / Double(i)
    }
  }
  return (min(1, isUnderTheMean ? tail : 1 - tail), terms)
}
