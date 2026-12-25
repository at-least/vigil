/// What a deploy's look or the daily pass finds of an operation.
public enum OperationRule: String, Hashable, Sendable, Codable, CaseIterable {
  case failureRate, duration, volume, untracked

  /// Whether it finds an operation's problems, and not how long its runs take or how many there are.
  public var isOfProblems: Bool {
    switch self {
    case .failureRate, .untracked: true
    case .duration, .volume: false
    }
  }

  /// The rules that find what this one does: an operation fails, slows or is reached less, each a fault with a cause
  /// and a fix of its own, so one has a finding beside another's. The daily pass finds its failures too.
  public var ofTheSameFault: [OperationRule] {
    switch self {
    case .failureRate, .untracked: [.failureRate, .untracked]
    case .duration: [.duration]
    case .volume: [.volume]
    }
  }
}

/// The most operation names a service has: past them an operation is counted as `otherOperations`, as a name that holds
/// an id or a path would grow the counts with traffic. A guess, measured on no app.
public let maxOperationNames = 200
/// The name the operations past `maxOperationNames` are stored and counted under.
public let otherOperations = "(other)"
/// The most values that a group's events are counted under of each dimension, the OS version and the device model: any copy of
/// an app sends any text as either, and each is a row of its group for as long as the group is kept. A brief lists the most
/// frequent of those held, which are the first that came, so one counted as `otherShares` may be more frequent. A guess, measured on no app.
public let maxShareValues = 100
/// The value the events past `maxShareValues` are counted under, and those of a copy that sends this word.
public let otherShares = "(other)"
/// The attribute an operation stored as `otherOperations` keeps its own name in.
public let ownNameAttribute = "vigil.operation"

/// The upper bounds of the buckets durations are counted in, in microseconds: twenty a decade from 1 ms to 1,000 s. A
/// p95 is read somewhere in its bucket, and two neighbours span less than `slowerRatio`, so one that moved over a bound
/// is no slower operation. A longer duration is in a last bucket past them.
public let durationBuckets: [Int64] = {
  // the twentieth root of 10, its powers rounded: the same bounds on every machine
  let steps = [
    1_000, 1_122, 1_259, 1_413, 1_585, 1_778, 1_995, 2_239, 2_512, 2_818, 3_162, 3_548, 3_981,
    4_467, 5_012, 5_623, 6_310, 7_079, 7_943, 8_913,
  ].map(Int64.init)
  var bounds: [Int64] = []
  var decade: Int64 = 1
  for _ in 0..<6 {
    bounds += steps.map { $0 * decade }
    decade *= 10
  }
  return bounds + [1_000 * decade]
}()

/// The bucket a duration is counted in: the first whose bound it does not pass, or the one past them all.
public func durationBucket(of microseconds: Int64) -> Int {
  durationBuckets.firstIndex { microseconds <= $0 } ?? durationBuckets.count
}

/// The weights of the durations in each of `durationBuckets` and the bucket past them.
public struct DurationHistogram: Equatable, Sendable {
  public private(set) var weights: [Double]

  public init() {
    weights = Array(repeating: 0, count: durationBuckets.count + 1)
  }

  /// Adds `weight` to a bucket by its index; an index no bucket has is refused, as the table holds none.
  public mutating func add(_ weight: Estimated, toBucket bucket: Int) {
    guard weights.indices.contains(bucket) else {
      fatalError(
        "a duration histogram has \(weights.count) buckets, and none of the index \(bucket)")
    }
    weights[bucket] += weight.weight
  }

  /// What the durations counted stand for together.
  public var total: Estimated { Estimated(weight: weights.reduce(0, +)) }

  /// The duration `share` of the weight is at or under, in microseconds, read along its bucket; nil of none. One in the
  /// last bucket reads as the last bound.
  public func percentile(_ share: Double) -> Int64? {
    let total = total.weight
    guard total > 0 else { return nil }
    let wanted = share * total
    var below = 0.0
    for (bucket, weight) in weights.enumerated() where weight > 0 {
      if below + weight >= wanted {
        guard bucket < durationBuckets.count else { break }
        let lower = bucket == 0 ? 0 : durationBuckets[bucket - 1]
        let width = Double(durationBuckets[bucket] - lower)
        return lower + Int64(holding: width * (wanted - below) / weight)
      }
      below += weight
    }
    return durationBuckets.last
  }
}

/// One name's operations in a window.
public struct OperationCounts: Equatable, Sendable {
  /// Those sampled, and what they stand for.
  public var count: Counted
  /// Of those sampled, the failed and those past their budget, each once.
  public var failed: Sampled
  /// Every failed one and every one past its budget, however it came, from installs outside the sample too.
  public var problems: WholeCount
  /// Those sampled, by duration.
  public var durations: DurationHistogram

  public init(
    count: Counted, failed: Sampled, problems: WholeCount, durations: DurationHistogram
  ) {
    self.count = count
    self.failed = failed
    self.problems = problems
    self.durations = durations
  }

  public static let none = OperationCounts(
    count: .whole(0), failed: .zero, problems: .zero,
    durations: DurationHistogram())
}

/// One origin's runs of an operation in a window: a population of its own, as each origin is sampled at its own rate
/// (6.3).
public struct OriginRuns: Equatable, Sendable, Codable {
  public var count: Counted
  /// Of those sampled, the failed and those past their budget, each once.
  public var failed: Sampled

  public init(count: Counted, failed: Sampled) {
    self.count = count
    self.failed = failed
  }

  public static let none = OriginRuns(count: .whole(0), failed: .zero)
}

/// One origin's runs of an operation in the window after a deploy.
public struct OriginSeen: Equatable, Sendable, Codable {
  public var origin: ServiceID
  public var runs: OriginRuns
  /// The least rate its runs may have been sampled at in the window (`ServiceSettings.leastRate`), which those that did
  /// not come are counted missing at: a higher one would find a fall where the rate alone changed.
  public var leastRate: SamplingRate

  public init(origin: ServiceID, runs: OriginRuns, leastRate: SamplingRate) {
    self.origin = origin
    self.runs = runs
    self.leastRate = leastRate
  }
}

/// One origin's runs of an operation in a look's windows.
public struct OriginWindow: Equatable, Sendable, Codable {
  public var before: OriginRuns
  public var after: OriginSeen

  public init(before: OriginRuns, after: OriginSeen) {
    self.before = before
    self.after = after
  }
}

/// An operation's runs of a day against those of an earlier one, as if each origin had sampled both at one rate.
public struct DayCompared: Equatable, Sendable {
  /// What the earlier day's runs predict.
  public var expected: Expected<Sampled>
  /// What each origin ran of that, and no more than that: one that grew stands in for none another lost.
  public var seen: Sampled
  /// The same of the window the origins' finding was opened at: what a fix that changed nothing leaves.
  public var unchanged: Expected<Sampled>
}

/// The runs of `window`, a whole day, against those of the earlier day `runs` answers. Each origin's are taken at the
/// lower of two rates: that of the earlier day's own runs, and the least its processes may have sampled `window` at
/// (`OriginSeen.leastRate`). A record sampled at a hundredth so shows one run and not a hundred, and a day whose rate
/// changed within it or just before it is held to what is sure to have been sampled. An origin with no run in the earlier
/// day predicts none, and its own are left out.
public func dayCompared(
  _ origins: [OriginWindow], _ runs: (OriginWindow) -> OriginRuns, in window: [OriginSeen]
) -> DayCompared {
  var expected = 0.0
  var seen = 0.0
  var unchanged = 0.0
  for origin in origins {
    let earlier = runs(origin).count
    guard earlier.sampled > .zero, earlier.estimated.weight > 0,
      let day = window.first(where: { $0.origin == origin.after.origin })
    else { continue }
    let rate = min(earlier.sampled.amount / earlier.estimated.weight, day.leastRate.rawValue)
    func atTheRate(_ ran: Estimated) -> Double {
      min(ran.weight, earlier.estimated.weight) * rate
    }
    expected += atTheRate(earlier.estimated)
    seen += atTheRate(day.runs.count.estimated)
    unchanged += atTheRate(origin.after.runs.count.estimated)
  }
  // 40 records of a rate of 0.03 are 40 runs at it, and not the 39.99999999999999 their weights come back as
  func withoutNoise(_ count: Double) -> Expected<Sampled> {
    Expected(count: (count * 1e6).rounded() / 1e6)
  }
  return DayCompared(
    expected: withoutNoise(expected), seen: Sampled(records: Int(holding: seen)),
    unchanged: withoutNoise(unchanged))
}

/// The origins a volume's fix is judged on: those that ran at most `fellShare` of what the day before predicts, as the
/// others ran on and would only hide whether these are back. Each by its share alone, however few its runs, as a small
/// origin that stopped is a part of the fall too: that the fall is no chance is asked of their sum (`fell`). The share is of
/// what the origin is estimated to have run in each day, whatever the rate: the whole records that `dayCompared` counts are
/// too few to say the share of one origin at a low one.
public func fallenOrigins(_ origins: [OriginWindow]) -> [OriginWindow] {
  origins.filter { origin in
    let before = origin.before.count.estimated.weight
    // a sum of weights comes back a hair off, which no origin at just the share is left out for
    let most = fellShare * before * (1 + 1e-9)
    return before > 0 && origin.after.runs.count.estimated.weight <= most
  }
}

/// How many runs of the whole operation stand beside an origin's own in its failed share: one read off fewer is more the
/// operation's than its own, as none of five failed says little of an origin. The cost: one with fewer that always failed
/// more often than the operation is predicted less than it fails, which can read as a rise (server/SPEC.md 6.4). A guess,
/// measured on no server.
let runsDrawnFromTheWhole = 10.0

/// What the failed share of an origin's runs, as `runs` answers them, predicts of its runs `seen`: the origin's own, drawn
/// toward that of all `origins` by `runsDrawnFromTheWhole`. One not among `origins` has the operation's.
public func expectedFailures(
  of origins: [OriginWindow], _ runs: (OriginWindow) -> OriginRuns, in seen: OriginSeen
) -> Expected<Sampled> {
  expectedFailures(of: origins, runs, in: seen, andOfTheWhole: 0)
}

/// `expectedFailures` with one failure more among all the runs of `origins`, so an operation that had none still shows a
/// doubling: over a window's origins it adds one, scaled as the operation's runs are, and not one an origin.
public func smoothedExpectedFailures(
  of origins: [OriginWindow], _ runs: (OriginWindow) -> OriginRuns, in seen: OriginSeen
) -> Expected<Sampled> {
  expectedFailures(of: origins, runs, in: seen, andOfTheWhole: 1)
}

private func expectedFailures(
  of origins: [OriginWindow], _ runs: (OriginWindow) -> OriginRuns, in seen: OriginSeen,
  andOfTheWhole added: Double
) -> Expected<Sampled> {
  let all = origins.map(runs)
  let whole = all.reduce(0) { $0 + $1.count.sampled.amount }
  let failed = all.reduce(0) { $0 + $1.failed.amount }
  guard whole > 0 else { return Expected(count: 0) }
  let own = origins.first { $0.after.origin == seen.origin }.map(runs) ?? .none
  // whole numbers up to the one division, so that an operation of one origin has that origin's share to the last digit
  return Expected(
    count: seen.runs.count.sampled.amount
      * (own.failed.amount * whole + runsDrawnFromTheWhole * failed
        + added * (own.count.sampled.amount + runsDrawnFromTheWhole))
      / (whole * (own.count.sampled.amount + runsDrawnFromTheWhole)))
}

/// One name's operations in a look's windows: in the service's other releases before, in the deployed release after.
public struct OperationWindow: Equatable, Sendable {
  public var name: String
  public var before: OperationCounts
  public var after: OperationCounts
  /// By origin's id.
  public var origins: [OriginWindow]

  public init(
    name: String, before: OperationCounts, after: OperationCounts, origins: [OriginWindow]
  ) {
    self.name = name
    self.before = before
    self.after = after
    self.origins = origins
  }
}
