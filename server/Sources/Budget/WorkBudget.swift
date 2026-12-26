/// What a reader may spend on input from outside: the bytes it holds of what it reads and makes of it (a section's copy,
/// a decoded name, a row of a table) and the steps of its loops. Each reader entry takes one, and every loop over input
/// draws from it, so a crafted input is refused once it costs more than an input of its size needs, rather than
/// aborting or stalling the process. A list or a table is drawn at the largest it is as it grows (`inArray`, `inTable`),
/// so the bytes drawn are those held or more.
public struct WorkBudget: Sendable {
  public let bytesLimit: Int
  public let stepsLimit: Int
  /// What was drawn and not let go.
  public private(set) var bytesSpent = 0
  public private(set) var stepsSpent = 0

  public init(bytes: Int, steps: Int) {
    bytesLimit = bytes
    stepsLimit = steps
  }

  /// The budget of reading `count` bytes: what the largest inputs seen need for each of their bytes, with room, and
  /// never more bytes than `maxBytes` nor more steps than `maxSteps`.
  public init(reading count: Int) {
    self.init(
      bytes: min(maxBytes, saturating(baseBytes, plus: count, times: bytesPerByteRead)),
      steps: min(maxSteps, saturating(baseSteps, plus: count, times: stepsPerByteRead)))
  }

  /// The budget of reading `count` bytes of JSON, as a report's body is, that JSONDecoder decodes whole: what it holds of
  /// them (`bytesPerJSONByteDecoded`) in place of `bytesPerByteRead`. The longest that a batch can bring, 5 MiB, takes 160
  /// MiB to decode, which the worker holds for one report at a time and before it reads a symbol file. Ingest decodes a
  /// MetricKit payload too, to read its release and to count it on a full day, one at a time of all that its calls bring
  /// (Service's `PayloadDecoder`).
  public init(decodingJSON count: Int) {
    self.init(
      bytes: min(maxBytes, saturating(baseBytes, plus: count, times: bytesPerJSONByteDecoded)),
      steps: WorkBudget(reading: count).stepsLimit)
  }

  /// The budget of reading `count` bytes that are held while they are read, as an upload's body is: they and what is made
  /// of them hold no more than `sharing` together.
  public init(readingHeld count: Int, sharing: Int) {
    let reading = WorkBudget(reading: count)
    self.init(
      bytes: min(reading.bytesLimit, max(0, sharing - count)), steps: reading.stepsLimit)
  }

  /// Draws `count` bytes before they are allocated.
  public mutating func allocate(_ count: Int) throws(TooMuchWork) {
    guard count >= 0, count <= bytesLimit - bytesSpent else {
      throw TooMuchWork(resource: .bytes, limit: bytesLimit)
    }
    bytesSpent += count
  }

  /// Gives back `count` bytes drawn for what is held no longer. The steps are never given back, so what is made and let
  /// go over and over is refused by them.
  public mutating func letGo(_ count: Int) {
    guard count >= 0 && count <= bytesSpent else {
      fatalError("more bytes let go than were drawn")
    }
    bytesSpent -= count
  }

  /// Draws `count` steps, and one at least: a turn of a loop, or a scan of `count` bytes. A count that comes to 0
  /// still draws, so a loop that opens with a draw ends whatever its counts are.
  public mutating func step(_ count: Int = 1) throws(TooMuchWork) {
    let drawn = max(count, 1)
    guard count >= 0, drawn <= stepsLimit - stepsSpent else {
      throw TooMuchWork(resource: .steps, limit: stepsLimit)
    }
    stepsSpent += drawn
  }
}

extension WorkBudget {
  /// The budget of one mangled name of a symbol file, C++'s or Swift's.
  public static var ofAName: WorkBudget { WorkBudget(bytes: bytesPerName, steps: stepsPerName) }

  /// Reads one name within a budget of its own, so that a name past it is refused alone, and draws the steps it took
  /// from this one, so that many costly names are refused together. The bytes are not drawn: they are let go with the
  /// name.
  public mutating func readingAName<Answer>(_ read: (inout WorkBudget) -> Answer)
    throws(TooMuchWork) -> Answer
  {
    var own = WorkBudget.ofAName
    let answer = read(&own)
    try step(own.stepsSpent)
    return answer
  }
}

/// The input took more work than its budget allows.
public struct TooMuchWork: Error, Equatable, Sendable, CustomStringConvertible {
  public enum Resource: String, Sendable {
    case bytes, steps
  }

  public var resource: Resource
  public var limit: Int

  public init(resource: Resource, limit: Int) {
    self.resource = resource
    self.limit = limit
  }

  public var description: String {
    "reading it takes more than \(limit) \(resource.rawValue), more than an input of its size needs"
  }
}

/// What any input may spend, whatever its size: the work a reader does once, and all the bytes that a report's lookups may.
public let baseBytes = 64 << 20
public let baseSteps = 16 << 20
/// What each byte read may spend beyond the base. The native fixtures under server/testdata hold at most 6.1 bytes and
/// take 2.8 steps a byte (a dSYM of a small Swift app); this package's own test build, 231 MB with its debug info,
/// takes 1.3 steps a byte, 297 of the 1,867 million it has, and draws 880 MiB at its most, 4.0 bytes a byte, where the
/// process grew by 670, and the table it leaves 198, of which it holds 197. A release build of the same tests, 126 MB of
/// debug sections and symbols without the code and the sections that are not read, takes 4.1 steps a byte for its inlined
/// calls, 514 million, draws 824 MiB at its most, 6.9 bytes a byte, and leaves a table of 249 MiB, of which it holds 238.
/// An R8 mapping of 64 MB, synthesized as R8 writes one and no real app's: its
/// 32,540 classes and 390,480 methods, with their names, types, lines and headers, spend 1.8 bytes and 1.9 steps a byte,
/// 109 of the 1,044 MiB, where the process grew by 67, and 125 million of the 531 million steps it has.
public let bytesPerByteRead = 16
public let stepsPerByteRead = 8
/// The most any input may hold, whatever its size, and a report's symbol files with what is made of them: the server's
/// worker and upload must fit beside each other in a few GiB. A native file at 6.9 bytes a byte passes it past some
/// 200 MB, and one as this package's test build past some 320 MB; a mapping at 1.8 past some 570 MB.
public let maxBytes = 1_536 << 20
/// The most steps any input may take, whatever its size, and a report's symbol files together, so that crafted ones
/// hold the worker half a minute at the most however large they are: in a release build the files crafted to make a
/// step dear took 1 to 12 ns for each, and 26 ns in a mapping of nothing but short class lines, which passes `maxBytes`
/// first. So does one file at any rate above, and so do the files of a report together that a release build wrote: four
/// of 107 MB at 3.3 steps a byte, three of 165 MB at 2.7, and those at 4.1 from some 420 MB together, as each 126 MB of
/// them leave 249 MiB of table. A file that was read gives back the bytes of its reading and none of its steps, so files
/// together come to the steps first only where their tables hold little: at 4.1 steps a byte from some 520 MB, at 2.8
/// from some 760 MB. Three files of 107.5 MB at 4.1, 1,324 million steps, are read in one report, in 10 s.
public let maxSteps = 1 << 31

/// What an array holds for one element: twice its size, as it grows by doubling.
public func inArray<Element>(_: Element.Type) -> Int {
  2 * MemoryLayout<Element>.stride
}

/// What sorting an array into a new one holds for one element: the new array's, and half of one the sort merges with.
public func inSort<Element>(_: Element.Type) -> Int {
  MemoryLayout<Element>.stride + (MemoryLayout<Element>.stride + 1) / 2
}

/// What a dictionary holds for one entry: three times its size, as it grows by doubling and is at most three quarters
/// full.
public func inTable<Key, Value>(_: Key.Type, _: Value.Type) -> Int {
  3 * (MemoryLayout<Key>.stride + MemoryLayout<Value>.stride)
}

/// What a string or an array holds on the heap beside its elements.
public let bytesPerObject = 32

/// What a string of `count` bytes holds: up to 15 bytes lie in the string itself, and are drawn as they are scanned.
public func inString(_ count: Int) -> Int {
  count > 15 ? bytesPerObject + count : count
}

/// What JSONDecoder holds at its most for each byte of the JSON it decodes: measured on 10 MB of one header of a mapping,
/// 28 bytes where it is an object of numbers, 25 an array of them, 15 an array of arrays or of strings.
public let bytesPerJSONByteDecoded = 32

// What a turn of a loop does once, whatever its input's bytes are, and that costs a processor as much as many turns over
// bytes: each is so many steps that a file full of it takes no more time a step than the others, some 10 ns.

/// Reading a debug entry, beside its attributes: a look in the abbreviations, and a list made. Finding one by its offset
/// takes as much again.
public let stepsPerEntry = 8
/// Reading a string, an offset or an address that an attribute names by where it lies in another section.
public let stepsPerLookup = 2
/// Reading a relocation of a section and applying it: many sections of them may lie over the same bytes, so a file may be
/// full of them. In a release build, on an Intel Core Ultra 7 270K Plus under Linux with other work beside it, where a
/// step of a file full of inlined calls took 6 ns, one that is applied took 17 ns where the symbols fit the processor's
/// cache, 43 where each names one of a million symbols at random, and 90 where one of four million, as it then waits for
/// the memory; one that names no symbol and is skipped took 13.
public let stepsPerRelocation = 8
/// Decoding a header of a mapping as JSON, however short it is.
public let stepsPerJSONDecoded = 96

/// What one mangled name may spend. Of the names recorded under server/testdata, the 1,000 of Swift's spend at most 6,151
/// steps and 395 KB, 2 steps and 128 bytes a byte of the largest: at that rate one of the 8 KiB the demanglers take would
/// spend 16,000 steps and 1 MiB. The 29,766 of C++'s spend at most 2,873 steps and 13 KB, and a name may take 91 times
/// the steps of the costliest. Neither language's cost is bounded by a name's length: a repeat count or a substitution
/// names a part again in a few bytes, so a crafted name of either passes these, a Swift one the bytes first.
let stepsPerName = 1 << 18
let bytesPerName = 4 << 20

private func saturating(_ base: Int, plus count: Int, times factor: Int) -> Int {
  let (product, overflow) = max(count, 0).multipliedReportingOverflow(by: factor)
  let (sum, overflowSum) = base.addingReportingOverflow(product)
  return overflow || overflowSum ? .max : sum
}
