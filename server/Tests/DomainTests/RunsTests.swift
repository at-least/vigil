import Domain
import Foundation
import Testing

/// Runs added one by one, or as sums of sums in any order, come to one value: by bucket, in the order of the buckets.
@Test func theRunsOfAnHourAddUpByTheirBucket() throws {
  let times: [Int64] = [900, 5_000_000, 900, 0, 2_000_000_000, 4_900_000]
  var one = RunDurations()
  var (even, odd) = (RunDurations(), RunDurations())
  for (place, time) in times.enumerated() {
    one.add(microseconds: time, databaseMicroseconds: 2, outsideMicroseconds: 3)
    if place.isMultiple(of: 2) {
      even.add(microseconds: time, databaseMicroseconds: 2, outsideMicroseconds: 3)
    } else {
      odd.add(microseconds: time, databaseMicroseconds: 2, outsideMicroseconds: 3)
    }
  }
  odd += even
  #expect(odd == one)
  #expect(one.runs == times.count)
  #expect(one.buckets.map(\.place) == Set(times.map(durationBucket)).sorted())
  #expect(one.buckets.first?.runs == 3)
  #expect(one.buckets.first?.databaseMicroseconds == 6)
  let read = try JSONDecoder().decode(RunDurations.self, from: JSONEncoder().encode(one))
  #expect(read == one)
}

/// A bucket's numbers stop at the most that a row holds.
@Test func aBucketHoldsAMost() throws {
  let full = try JSONDecoder().decode(
    RunDurations.self,
    from: Data(#"{"buckets":[[3,\#(maxStoredCount),\#(maxStoredMicroseconds),1]]}"#.utf8))
  var sum = full
  sum += full
  #expect(sum.runs == maxStoredCount)
  #expect(sum.buckets.first?.databaseMicroseconds == maxStoredMicroseconds)
  #expect(sum.buckets.first?.outsideMicroseconds == 2)
}

/// Three quarters of a sender's day are for everything and the last for problems, by its rows and by its bytes alike.
@Test func theLastQuarterOfASendersDayIsForProblems() {
  let now = Timestamp(rawValue: 1_765_400_000_000_000)
  for (rows, bytes) in [(rowsPerSenderDay / 4, 0), (0, bytesPerSenderDay / 4)] {
    var day = SenderDay(day: now.day)
    #expect(day.add(rows: 3 * rows - 1, bytes: 3 * bytes - 1, at: now) == [])
    #expect(day.room == .everything)
    #expect(day.add(rows: 1, bytes: 1, at: now) == [.problemsAlone])
    #expect(day.room == .problemsAlone)
    #expect(day.add(rows: rows, bytes: bytes, at: now) == [.countsAlone])
    #expect(day.room == .countsAlone)
    #expect(day.add(rows: 1, bytes: 1, at: now) == [], "each bound is reached once")
    #expect(day.add(rows: 0, bytes: -4 * bytes, at: now) == [])
    #expect(day.room == .countsAlone, "it stays so though bytes are given back")
  }
}
