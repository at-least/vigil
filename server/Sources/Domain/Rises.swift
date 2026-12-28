/// A share, by the releases in the order in which they were first named, that rose since one of them.
public struct Risen: Equatable, Sendable {
  public var since: Share
  public var before: Share
  public var release: ReleaseID
  /// How often an unchanged rate would have it so.
  public var chance: Double

  public init(since: Share, before: Share, release: ReleaseID, chance: Double) {
    self.since = since
    self.before = before
    self.release = release
    self.chance = chance
  }
}

/// The least likely rise of the share: each release is asked whether it and all after it have more than all before it. So a fault
/// that a release brought is told by every run since, though releases came after it, and of the release that brought it. Nil where
/// no one look would tell any.
public func risen(_ shares: [(release: ReleaseID, share: Share)]) -> Risen? {
  var before = Share(0, of: 0)
  var since = shares.reduce(Share(0, of: 0)) { $0 + $1.share }
  var least: Risen?
  for (release, share) in shares {
    if let chance = since.chanceOfRise(over: before), chance < min(riseChance, least?.chance ?? 1) {
      least = Risen(since: since, before: before, release: release, chance: chance)
    }
    before = before + share
    since = Share(since.count - share.count, of: since.of - share.of)
  }
  return least
}

/// Each release of `shares` since which on the share rose over `before`, a share that stands whatever these are: it with all after it, so that no
/// good one before it hides it. `before` of each is what came earlier among `shares`, over which it is not asked yet: the runs are counted here
/// whoever had them, and counted once a caller what came earlier may be less, while no rise over `before` comes of it that is none now.
public func rises(_ shares: [(release: ReleaseID, share: Share)], over before: Share) -> [Risen] {
  var earlier = Share(0, of: 0)
  var since = shares.reduce(Share(0, of: 0)) { $0 + $1.share }
  var rises: [Risen] = []
  for (release, share) in shares {
    if let chance = since.chanceOfRise(over: before), chance < riseChance {
      rises.append(Risen(since: since, before: earlier, release: release, chance: chance))
    }
    earlier = earlier + share
    since = Share(since.count - share.count, of: since.of - share.of)
  }
  return rises
}

/// A name that became slower since a release.
public struct Slowed: Equatable, Sendable {
  public var facts: ProblemFacts.Slowdown
  public var release: ReleaseID
  public var chance: Double
}

extension RunDurations {
  /// The bucket that holds the 95th of a hundred runs, nil of none.
  public var p95: Int? {
    let runs = buckets.reduce(0) { $0 + $1.runs }
    var passed = 0
    for bucket in buckets {
      passed += bucket.runs
      if passed * 100 >= runs * 95 { return bucket.place }
    }
    return nil
  }

  /// How many of the runs took longer than those of the bucket.
  public func longer(than place: Int) -> Share {
    var (longer, runs) = (0, 0)
    for bucket in buckets {
      runs += bucket.runs
      if bucket.place > place { longer += bucket.runs }
    }
    return Share(longer, of: runs)
  }
}

extension Share {
  /// Whether so few of the runs are longer than a bucket that this one holds their p95, or one before it does.
  public var isPastTheP95: Bool { (of - count) * 100 >= of * 95 }
}

/// The least a duration of the bucket may be past which a p95 is slower: that of the one past them all is the last bound.
private func bound(of place: Int) -> Double {
  Double(durationBuckets[min(place, durationBuckets.count - 1)])
}

/// Whether a p95 in the bucket is worth a look beside one that was in the bucket `before`: `leastRise` times that at the least.
public func isSlower(_ p95: Int, than before: Int) -> Bool {
  bound(of: p95) >= leastRise * bound(of: before)
}

/// The least likely slowdown of a name, asked as `risen` asks: of more runs than before longer than the p95 of before, and a p95
/// that is `leastRise` times that one. The share says that it is no chance, and the p95 that it is worth a look.
public func slowed(_ durations: [(release: ReleaseID, durations: RunDurations)]) -> Slowed? {
  var least: Slowed?
  var before = RunDurations()
  var suffixes: [RunDurations] = []
  for (_, durations) in durations.reversed() {
    var sum = durations
    if let last = suffixes.last { sum += last }
    suffixes.append(sum)
  }
  for ((release, durations), since) in zip(durations, suffixes.reversed()) {
    if let p95Before = before.p95, let p95 = since.p95, isSlower(p95, than: p95Before) {
      let (longer, longerBefore) = (since.longer(than: p95Before), before.longer(than: p95Before))
      if let chance = longer.chanceOfRise(over: longerBefore),
        chance < min(riseChance, least?.chance ?? 1)
      {
        least = Slowed(
          facts: ProblemFacts.Slowdown(
            longer: longer, longerBefore: longerBefore, p95: p95, p95Before: p95Before),
          release: release, chance: chance)
      }
    }
    before += durations
  }
  return least
}
