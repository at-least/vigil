import Budget
import CraftedInputs
import Domain
import Testing

@testable import Tombstone

/// The most frames that are kept and 100,000 mappings of other build ids: a scan of the mappings for each frame would draw a
/// step for each mapping it passes.
@Test func aFramesBiasIsFoundWithoutAScanOfTheMappings() throws {
  let trace = Crafted.tombstone(frames: maxFramesPerException, mappings: 100_000)
  var budget = WorkBudget(reading: trace.count)
  #expect(try readTombstone(trace, budget: &budget).frames.count == maxFramesPerException)
  // a field a step (the frames', their fields', the mappings' and theirs): a scan would be 10^8
  #expect(budget.stepsSpent < 1_000_000)
}

/// A thread's frames past the most that are kept are counted, and neither read nor held, however many a crafted one has.
@Test func aThreadIsReadToTheMostFramesThatAreKept() throws {
  func spent(frames: Int) throws -> (crash: NativeCrash, bytes: Int) {
    let trace = Crafted.tombstone(frames: frames, mappings: 0)
    var budget = WorkBudget(reading: trace.count)
    return (try readTombstone(trace, budget: &budget), budget.bytesSpent)
  }
  let most = try spent(frames: maxFramesPerException)
  let past = try spent(frames: 100_000)
  #expect(most.crash.frames.count == maxFramesPerException)
  #expect(most.crash.framesLeftOut == 0)
  #expect(past.crash.frames.count == maxFramesPerException)
  #expect(past.crash.framesLeftOut == 100_000 - maxFramesPerException)
  #expect(past.bytes == most.bytes)
}

/// The tombstones that hold the most for each of their bytes, each of one part over and over.
enum Heaviest: CaseIterable {
  case mappings, mappingsWithABuildID, threads, threadsOfNoValue, oneThreadAgain, oneThreadInParts

  func part(_ place: Int) -> [UInt8] {
    func entry(_ tid: Int, parts: Int) -> [UInt8] {
      let empty = Protobuf.message(2, [])
      return Protobuf.message(
        16, Protobuf.varint(1, UInt64(tid)) + Array(repeating: empty, count: parts).flatMap { $0 })
    }
    return switch self {
    case .mappings: Protobuf.message(17, [])
    case .mappingsWithABuildID:
      Protobuf.message(17, Protobuf.message(8, Array(String(place, radix: 36).utf8)))
    case .threads: entry(place + 8, parts: 1)
    case .threadsOfNoValue: entry(place + 8, parts: 0)
    case .oneThreadAgain: entry(8, parts: 1)
    case .oneThreadInParts: entry(8, parts: 1_000)
    }
  }

  /// The least that `readTombstone` holds of each part at its end, in its lists and tables.
  var heldOfAPart: Int {
    let range = MemoryLayout<Range<Int>>.stride
    let word = MemoryLayout<UInt64>.stride
    return switch self {
    case .mappings: range
    case .mappingsWithABuildID: range + MemoryLayout<String>.stride + word
    case .threads: word + MemoryLayout<[Range<Int>]>.stride + range
    case .threadsOfNoValue: word + MemoryLayout<[Range<Int>]>.stride
    case .oneThreadAgain, .oneThreadInParts: 0
    }
  }
}

/// What is held of a tombstone is drawn, and is within its budget for the greatest that a batch brings, 5 MiB of base64: past
/// it the one read throws and the other gives nil.
@Test(arguments: Heaviest.allCases)
func noTombstoneOfABatchSpendsItsBudget(_ heaviest: Heaviest) throws {
  var trace =
    Protobuf.varint(6, 8) + Protobuf.message(10, Protobuf.message(2, Array("SIGSEGV".utf8)))
    + Heaviest.oneThreadAgain.part(0)
  var parts = 0
  while trace.count < 5 << 20 / 4 * 3 {
    trace += heaviest.part(parts)
    parts += 1
  }
  var reading = WorkBudget(reading: trace.count)
  _ = try readTombstone(trace, budget: &reading)
  #expect(reading.bytesSpent >= parts * heaviest.heldOfAPart)
  var keeping = WorkBudget(reading: trace.count)
  let kept = try #require(keptTombstone(trace, budget: &keeping))
  #expect(keeping.bytesSpent >= kept.count)
}
