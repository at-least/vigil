/// The upper bounds of the buckets durations are counted in, in microseconds: twenty a decade from 1 ms to 1,000 s. A
/// p95 is read somewhere in its bucket, and two neighbours span an eighth. A longer duration is in a last bucket past them.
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
