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
