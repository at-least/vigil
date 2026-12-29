import Domain

// Whether any process lived past a time is asked beside any number that did not, so each life is kept under one node of a fixed binary tree over
// all times: the relational interval tree. The root is 0; the nodes below it are, of each length of 1 to 2^62 microseconds, the odd multiples of that
// length; a life stands under the highest node that it holds, which its two ends alone give. So the lives that can hold a time stand under the nodes
// on the way down to that time, 64 of them whatever is kept.

/// The node that a life stands under: the highest one after its start and at its end or before it. A life of no length has its start for one, where
/// no question comes to it, as nothing lived past a time by it.
func lifeNode(from start: Timestamp, to end: Timestamp) -> Int64 {
  let differing = start.rawValue ^ end.rawValue
  guard differing != 0 else { return end.rawValue }
  // the end, with all below its first digit that differs from the start's set to 0: where the signs differ that leaves the root
  return end.rawValue & ~(Int64.max >> differing.leadingZeroBitCount)
}

/// The nodes under which a life may stand that began at `time` or before and ended after it.
func lifeNodes(thatMayHold time: Timestamp) -> [Int64] {
  [0] + (0..<63).map { digit in ((time.rawValue >> digit) | 1) << digit }
}
