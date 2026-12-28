import Foundation
import Testing

@testable import Domain

/// Either tail is summed to the same chances: those of five tosses, and of a count far past the mean.
@Test func theChanceOfACountIsTheBinomialOne() {
  for (k, ways) in [1.0, 6, 16, 26, 31, 32].enumerated() {
    #expect(abs(chanceOfAtMost(k, of: 5, odds: 1).chance - ways / 32) < 1e-12)
    #expect(abs(chanceOfAtLeast(5 - k, of: 5, odds: 1) - ways / 32) < 1e-12)
  }
  #expect(abs(chanceOfAtMost(0, of: 3, odds: 1.0 / 3).chance - 27.0 / 64) < 1e-12)
  #expect(chanceOfAtMost(10, of: 1_000_000, odds: 1).chance == 0)
  // far under what 1 less the other tail could say
  #expect(abs(chanceOfAtLeast(40, of: 40, odds: 1) / pow(0.5, 40) - 1) < 1e-9)
}

/// A look asks it of every name of a service, so its cost is the spread of a count, and past a spread nothing.
@Test func theCostOfAChanceDoesNotFollowTheCounts() {
  #expect(chanceOfAtMost(1_000_000, of: 2_000_100, odds: 1).terms < 20_000)
  #expect(chanceOfAtMost(maxStoredCount, of: 2 * maxStoredCount, odds: 1).terms == 0)
  #expect(chanceOfAtMost(maxStoredCount - 5, of: maxStoredCount, odds: 1e9).terms < 100)
  // far past the mean the side away from it is summed, as the terms on the way to it are too small for a number at k
  let past = chanceOfAtMost(300_000, of: 100_000_000, odds: 1e-3)
  #expect(past.chance == 1)
  #expect(past.terms < 100)
}

/// Where nothing is summed any more the chance is the sum's within some thousandths of it.
@Test func theChanceThatIsNotSummedIsTheSums() {
  let n = 3_990_000
  for spreads in [-3.0, -1, 0, 1] {
    let k = n / 2 + Int(holding: spreads * (Double(n) / 4).squareRoot())
    let summed = chanceOfAtMost(k, of: n, odds: 1)
    #expect(summed.terms > 0)
    let variance = Double(n) / 4
    let normal = erfc((Double(n) / 2 - Double(k) - 0.5) / (2 * variance).squareRoot()) / 2
    #expect(abs(summed.chance / normal - 1) < 0.006, "\(spreads)")
  }
}

@Test func aShareRoseWhereChanceWouldSeldomHaveItSo() {
  for (since, before, rose) in [
    (Share(11, of: 100), Share(0, of: 700), true),
    (Share(10, of: 10), Share(3, of: 70), true),
    // two in a hundred are a usual day of one
    (Share(2, of: 100), Share(7, of: 700), false),
    // of many runs chance never has it so, but it is under half as much again
    (Share(6_000, of: 100_000), Share(50_000, of: 1_000_000), false),
    (Share(8_000, of: 100_000), Share(50_000, of: 1_000_000), true),
    // with nothing before there is nothing to rise over
    (Share(5, of: 5), Share(0, of: 0), false), (Share(0, of: 0), Share(5, of: 5), false),
    // a group has more events than there are runs
    (Share(500, of: 100), Share(700, of: 700), true),
  ] {
    #expect(since.hasRisen(over: before) == rose, "\(since) over \(before)")
  }
  // the thousandth is of all that a look asks
  let (since, before) = (Share(8, of: 100), Share(7, of: 700))
  #expect(since.hasRisen(over: before))
  #expect(!since.hasRisen(over: before, asking: 100))
}

@Test func aFixIsToldByAFallAndByWhatIsLeft() {
  let none = Share(0, of: 700)
  // 11 of 100 before the fix
  #expect(
    isFixed(Share(0, of: 40), during: Share(11, of: 100), before: none) == .tooFew(runsThatTell: 52)
  )
  #expect(
    isFixed(Share(0, of: 51), during: Share(11, of: 100), before: none) == .tooFew(runsThatTell: 52)
  )
  #expect(isFixed(Share(0, of: 52), during: Share(11, of: 100), before: none) == .holds)
  // half of it is a fall, and no fix
  #expect(
    isFixed(Share(55, of: 1_000), during: Share(110, of: 1_000), before: none)
      == .tooFew(runsThatTell: 2_500))
  // what rose from 5 in 100 to 10 and is back at 5 is mended
  let usual = Share(500, of: 10_000)
  #expect(isFixed(Share(50, of: 1_000), during: Share(100, of: 1_000), before: usual) == .holds)
  #expect(isFixed(Share(75, of: 1_000), during: Share(100, of: 1_000), before: usual) != .holds)
  // of a rare one it takes long
  #expect(
    isFixed(Share(0, of: 1_000), during: Share(3, of: 1_000), before: none)
      == .tooFew(runsThatTell: 3_642))
  #expect(
    isFixed(Share(0, of: 0), during: Share(0, of: 0), before: none) == .tooFew(runsThatTell: nil))
}
