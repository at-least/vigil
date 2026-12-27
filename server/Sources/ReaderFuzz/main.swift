// Runs the crafted inputs, then random mutations of server/testdata's fixtures and recorded C++ and Swift names for a
// given number of seconds, through the reader entries the worker and the symbol upload call, each within its budget.
// A watchdog ends the run with a failure when one input takes more than its processor time or the process past its memory, and the
// input is left in the folder the first line names. Usage: SWIFT_DETERMINISTIC_HASHING=1 ReaderFuzz <seconds> <testdata
// folder> [<seed>], the seed a failed run's first line names, to repeat it, and a new one when it is left out.
import Budget
import CraftedInputs
import CxxDemangle
import DebugInfo
import Domain
import Foundation
import Reports
import Retrace
import SwiftDemangle
import Symbolicate
import Synchronization
import Tombstone
import VigilWire

/// One input may take this much processor time: a spent budget of the largest fixture takes well under it in a debug
/// build. A crafted input is made as small as shows its fault, but for those that say beside them which test holds
/// theirs, and takes a second or two of it there, as the same work takes more processor time on a busy machine, which one
/// near the bound would fail for. The clock's time would also count what other programs of a busy machine run meanwhile;
/// an input that waits for ever is ended by the gate's bound of the whole run.
let secondsPerInput: Double = 20
/// The process may grow this far: a budget's bytes, and room for what the readers keep beside them.
let maxResidentBytes = maxBytes + 512 << 20
#if os(Linux)
  /// An allocation past this fails at once, before the watchdog looks; macOS sets no such bound.
  let addressSpaceBytes: rlim_t = 2 << 30
#endif

/// Ends the process at once, the watchdog's thread not waiting for the input the main thread is reading.
@Sendable func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("ReaderFuzz: \(message)\n".utf8))
  _exit(1)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 2 || arguments.count == 3, let seconds = Double(arguments[0]),
  let seed = arguments.count == 3
    ? UInt64(arguments[2]) : UInt64(holding: Date().timeIntervalSince1970)
else {
  fail("usage: ReaderFuzz <seconds> <testdata folder> [<seed>]")
}
guard ProcessInfo.processInfo.environment["SWIFT_DETERMINISTIC_HASHING"] == "1" else {
  fail(
    "run it with SWIFT_DETERMINISTIC_HASHING=1, without which a failure does not repeat by its seed"
  )
}
let testdata = URL(filePath: arguments[1])
// the one TMPDIR names, which Foundation does not follow on macOS
let temporary =
  ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0) }
  ?? FileManager.default.temporaryDirectory
let output = temporary.appending(
  path: "vigil-fuzz-\(seed)-\(UUID().uuidString)")
do {
  try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
} catch {
  fail("cannot make \(output.path): \(error)")
}
let pending = output.appending(path: "input")

#if os(Linux)
  var addressSpace = rlimit(rlim_cur: addressSpaceBytes, rlim_max: addressSpaceBytes)
  let addressSpaceLimit = __rlimit_resource_t(RLIMIT_AS.rawValue)
  guard unsafe setrlimit(addressSpaceLimit, &addressSpace) == 0,
    unsafe getrlimit(addressSpaceLimit, &addressSpace) == 0
  else {
    fail("cannot bound the address space: errno \(errno)")
  }
  let bound = "its address space held to \(addressSpace.rlim_cur >> 20) MiB"
#else
  let bound = "its address space not held, as macOS holds none"
#endif

// said first, and to the file descriptor itself, as an input that ends the process leaves nothing said after it
FileHandle.standardOutput.write(
  Data(
    "ReaderFuzz: seed \(seed), \(bound); the input being read is \(pending.path)\n".utf8))

/// What an input is read as.
enum Kind: String {
  case symbolFile, mapping, tombstone, metricKit, javaStack
  /// Mangled names, one a line.
  case cxxNames, swiftNames
}

struct Input {
  var kind: Kind
  var name: String
  var bytes: [UInt8]
}

/// splitmix64: the same seed gives the same inputs on every machine.
struct Random {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9e37_79b9_7f4a_7c15
    var z = state
    z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
    z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
    return z ^ (z >> 31)
  }

  mutating func below(_ bound: Int) -> Int {
    Int(next() % UInt64(max(bound, 1)))
  }
}

func fixture(_ path: String) -> [UInt8] {
  guard let data = try? Data(contentsOf: testdata.appending(path: path)) else {
    fail("no fixture \(path) under \(testdata.path)")
  }
  return Array(data)
}

/// A tombstone whose frames are where `Crafted.elfFunctions` has its first function and the libraries of one unit theirs.
let crashInALibrary = Crafted.tombstone(
  at: [Int](repeating: 0x10, count: 10) + [Int](repeating: 0x1000, count: 10),
  buildID: Crafted.elfBuildID)

/// An exit record's body holding a Java crash's `javaStackTrace` or a native one's `trace`, as ingest keeps a crash the
/// SDK sent.
func exitBody(javaStackTrace: String? = nil, trace: [UInt8]? = nil) -> Data? {
  let exit = AndroidExit(
    releaseVersion: nil, releaseBuild: nil, reason: trace == nil ? 4 : 5, status: 0,
    importance: 100, pssKB: 0,
    rssKB: 0, atMilliseconds: 0, description: nil, processName: "app", pid: 1,
    trace: trace.map { Data($0) },
    javaStackTrace: javaStackTrace)
  return try? OneRPCWire.json(of: exit, nameOfTheWhole: "the exit record")
}

/// Each read as the worker or the upload reads it; a refusal is an answer like any other.
func read(_ input: Input) {
  switch input.kind {
  case .symbolFile:
    _ = try? identify(input.bytes, sharing: maxBytes)
    var budget = WorkBudget(reading: input.bytes.count)
    // a universal file is read for its first slice
    let slice = (try? SymbolFile.slices(of: input.bytes, budget: &budget))??.first
    guard
      let table = try? SymbolTable(
        reading: input.bytes, debugID: slice?.debugID ?? "", budget: &budget)
    else { return }
    var lookups = WorkBudget(reading: 0)
    for offset: UInt64 in [0, 0x1000, 0x5370, 0x6000, 0xffff_ffff] {
      _ = try? table.locations(at: offset, budget: &lookups)
      _ = try? table.locations(ofCallReturningTo: offset, budget: &lookups)
    }
    // a crash of 20 frames in the file's first function, symbolicated as the worker does
    guard let body = exitBody(trace: crashInALibrary) else { return }
    var report = WorkBudget(decodingJSON: body.count)
    guard let sent = try? Reports.read(.androidExit, body: body, budget: &report) else { return }
    // lookup: the file's bytes, found by the id the crash names
    _ = try? symbolicate(
      sent, files: [DebugID(kind: .elf, id: Crafted.elfBuildID): input.bytes], budget: &report,
      sharing: WorkBudget(bytes: maxBytes, steps: maxSteps))
  case .mapping:
    _ = try? identify(input.bytes, sharing: maxBytes)
    var budget = WorkBudget(reading: input.bytes.count)
    guard let mapping = try? Mapping(parsing: input.bytes, budget: &budget),
      let anID = MapID(rawValue: "ab")
    else { return }
    var lookups = WorkBudget(reading: 0)
    _ = try? originalClass(of: "a", in: [mapping], budget: &lookups)
    guard var remapper = try? Remapper(thrown: "a", budget: &lookups) else { return }
    for className in ["a", "b", "c", "a.a", "a.b.c"] {
      for (method, line) in [("a", nil), ("b", nil), ("c", nil), ("m", nil), ("a", 1)]
        as [(String, Int?)]
      {
        _ = try? remapper.remap(
          ObfuscatedFrame(className: className, method: method, line: line), by: mapping,
          named: anID, budget: &lookups)
      }
    }
    // a report of 64 causes, each a frame of the mapping, symbolicated as the worker does
    var header = WorkBudget(reading: input.bytes.count)
    guard let id = try? MapID(mapping: input.bytes, budget: &header),
      let body = exitBody(javaStackTrace: Crafted.stackOfCauses(64, mapID: id.rawValue))
    else { return }
    var report = WorkBudget(decodingJSON: body.count)
    guard let sent = try? Reports.read(.androidExit, body: body, budget: &report) else { return }
    // lookup: the mapping's bytes, found by its id
    _ = try? symbolicate(
      sent, files: [DebugID(kind: .r8Mapping, id: id.rawValue): input.bytes], budget: &report,
      sharing: WorkBudget(bytes: maxBytes, steps: maxSteps))
  case .tombstone:
    var budget = WorkBudget(reading: input.bytes.count)
    let crash = try? readTombstone(input.bytes, budget: &budget)
    // a tombstone the worker reads is kept, stripped
    var keeping = WorkBudget(reading: input.bytes.count)
    let kept = keptTombstone(input.bytes, budget: &keeping)
    if crash != nil && kept == nil {
      fail(
        "keptTombstone refused a tombstone readTombstone read, whose crash would be stored without its trace; the input is in \(output.path)"
      )
    }
  case .metricKit:
    var budget = WorkBudget(decodingJSON: input.bytes.count)
    _ = try? Reports.read(.metricKitDiagnostic, body: Data(input.bytes), budget: &budget)
  case .javaStack:
    guard let body = exitBody(javaStackTrace: String(decoding: input.bytes, as: UTF8.self)) else {
      return
    }
    var budget = WorkBudget(decodingJSON: body.count)
    _ = try? Reports.read(.androidExit, body: body, budget: &budget)
  case .cxxNames:
    for name in input.bytes.split(separator: UInt8(ascii: "\n")) {
      var budget = WorkBudget.ofAName
      _ = try? CxxDemangle.demangle(
        String(decoding: name, as: UTF8.self), includingReturnType: false, budget: &budget)
    }
  case .swiftNames:
    for name in input.bytes.split(separator: UInt8(ascii: "\n")) {
      var budget = WorkBudget.ofAName
      _ = try? SwiftDemangle.demangle(
        String(decoding: name, as: UTF8.self), options: .simplifiedUI, budget: &budget)
    }
  }
}

/// Each crafted input, read by the reader it was crafted for.
func crafted() -> [Input] {
  let mapID = String(repeating: "ab", count: 32)
  return [
    Input(
      kind: .symbolFile, name: "machO-symbol-names",
      bytes: Crafted.machOSymbolNames(count: 20_000, length: 20_000)),
    Input(
      kind: .symbolFile, name: "elf-section-names",
      bytes: Crafted.elfSectionNames(count: 70_000, length: 20_000)),
    Input(
      kind: .symbolFile, name: "elf-debug-section-names",
      bytes: Crafted.elfSectionNames(count: 20_000, length: 20_000, debug: true)),
    Input(
      kind: .symbolFile, name: "elf-symbol-names",
      bytes: Crafted.elfSymbolNames(count: 20_000, length: 20_000)),
    Input(
      kind: .symbolFile, name: "elf-symbol-names-at-one-address",
      bytes: Crafted.elfSymbolNames(count: 20_000, length: 20_000, atOneAddress: true)),
    Input(
      kind: .symbolFile, name: "elf-shared-line",
      bytes: Crafted.elfSharedLineProgram(units: 5_000, rows: 20_000)),
    Input(
      kind: .symbolFile, name: "elf-ranges-of-a-long-named-unit",
      bytes: Crafted.elfRangesOfALongNamedUnit(size: 2_000_000)),
    Input(
      kind: .symbolFile, name: "elf-origins-with-strings-of-no-utf8",
      bytes: Crafted.elfOriginsWithStringsOfNoUTF8(length: 8_000_000)),
    Input(
      kind: .symbolFile, name: "elf-origins-of-many-attributes",
      bytes: Crafted.elfOriginsOfManyAttributes(count: 1_000_000)),
    Input(
      kind: .symbolFile, name: "elf-overlapping-inlined-calls",
      bytes: Crafted.elfOverlappingInlinedCalls(lengths: Array(1...20_000))),
    Input(
      kind: .symbolFile, name: "elf-inlined-calls-of-a-chain",
      bytes: Crafted.elfInlinedCallsOfAChain(calls: 100_000, hops: 32)),
    Input(
      kind: .symbolFile, name: "elf-name-of-one-mark-run",
      bytes: Crafted.elfFunctions(named: ["_Z" + Crafted.oneMarkRun(length: 1_000_000)])),
    Input(
      kind: .symbolFile, name: "elf-name-of-thirty-marks-a-letter",
      bytes: Crafted.elfFunctions(named: ["_Z" + Crafted.lettersOfThirtyMarks(length: 1_000_000)])),
    Input(
      kind: .symbolFile, name: "elf-inlined-calls-into-a-name-of-marks",
      bytes: Crafted.elfInlinedCalls(1_000, into: Crafted.lettersOfThirtyMarks(length: 1_000_000))),
    Input(
      kind: .symbolFile, name: "elf-symbol-names-of-one-beginning",
      bytes: Crafted.elfSymbolNamesOfOneBeginning(count: 5_000)),
    Input(
      kind: .symbolFile, name: "elf-of-a-long-build-id",
      bytes: Crafted.elfOfALongBuildID(length: 20_000_000)),
    Input(
      kind: .symbolFile, name: "elf-file-of-a-long-directory",
      bytes: Crafted.elfFileOfALongDirectory(length: 5_000_000)),
    // a list of its segments, of 32 bytes for each two of the path's, passes the process's bound
    Input(
      kind: .symbolFile, name: "elf-file-of-many-segments",
      bytes: Crafted.elfFileOfManySegments(count: 28_000_000)),
    // the directory read for each of its files is 4,000 million bytes
    Input(
      kind: .symbolFile, name: "elf-files-of-another-drive",
      bytes: Crafted.elfFilesOfAnotherDrive(
        files: 20_000, directory: "//" + String(repeating: "a", count: 200_000))),
    // a copy of the directory for each of its files, of which nothing is drawn, is 3,000 million bytes
    Input(
      kind: .symbolFile, name: "elf-files-of-an-empty-name",
      bytes: Crafted.elfFilesOfNoName(files: 15_000, areUnread: false, directoryLength: 200_000)),
    Input(
      kind: .symbolFile, name: "elf-files-of-an-unread-name",
      bytes: Crafted.elfFilesOfNoName(files: 15_000, areUnread: true, directoryLength: 200_000)),
    Input(
      kind: .symbolFile, name: "elf-compressed-symtab",
      bytes: Crafted.elfCompressedRelocations(count: 1, claim: 240_000_000)),
    // read whole within the base of its budget, whether or not a relocation is drawn: the test
    // `relocationsSharingTheirBytesAreRefused` holds that it is
    Input(
      kind: .symbolFile, name: "elf-relocations",
      bytes: Crafted.elfRelocations(count: 500, symbols: 1_000)),
    Input(
      kind: .symbolFile, name: "elf-compressed-relocations",
      bytes: Crafted.elfCompressedRelocations(count: 500, claim: 2_400_000)),
    Input(
      kind: .symbolFile, name: "elf-duplicate-debug",
      bytes: Crafted.elfDuplicateDebugSections(count: 2_000, size: 1_000_000)),
    Input(
      kind: .symbolFile, name: "machO-duplicate-debug",
      bytes: Crafted.machODuplicateDebugSections(count: 2_000, size: 1_000_000)),
    Input(
      kind: .mapping, name: "mapping-of-one-name",
      bytes: Crafted.mappingOfOneName(count: 50_000, mapID: mapID)),
    Input(
      kind: .mapping, name: "large-mapping",
      bytes: Crafted.largeMapping(classes: 5, members: 2_000, mapID: mapID)),
    Input(
      kind: .mapping, name: "mapping-of-a-long-name",
      bytes: Crafted.mappingOfLongName(length: 2_000_000, mapID: mapID)),
    Input(
      kind: .mapping, name: "mapping-of-a-long-name-and-methods",
      bytes: Crafted.mappingOfLongNameAndMethods(length: 500_000, methods: 20_000, mapID: mapID)),
    // read whole within its budget, whether or not a header's decoding is drawn: the test
    // `aHeaderIsDrawnForItsDecodingHoweverShortItIs` holds that it is
    Input(
      kind: .mapping, name: "mapping-of-empty-headers",
      bytes: Crafted.mappingOfEmptyHeaders(count: 200_000, mapID: mapID)),
    Input(
      kind: .mapping, name: "mapping-of-blank-lines",
      bytes: Crafted.mappingOfBlankLines(lines: 20_000, mapID: mapID)),
    // a decoder that reads one of these numbers as an integer ends the process at once, whatever the budget
    Input(
      kind: .mapping, name: "mapping-of-a-number-that-ends-a-decoder",
      bytes: Crafted.mappingOfAnOutlinesLine(Crafted.numberThatEndsADecoder, mapID: mapID)),
    Input(
      kind: .metricKit, name: "payload-of-an-offset-that-ends-a-decoder",
      bytes: Array(
        Crafted.metricKitPayload(frames: 1, offset: Crafted.numberThatEndsADecoder).utf8)),
    Input(
      kind: .metricKit, name: "payload-of-a-signal-that-ends-a-decoder",
      bytes: Array(
        Crafted.metricKitPayload(frames: 1, signal: Crafted.numberThatEndsADecoder).utf8)),
    Input(
      kind: .metricKit, name: "payload-of-an-exception-type-that-ends-a-decoder",
      bytes: Array(
        Crafted.metricKitPayload(frames: 1, exceptionType: Crafted.numberThatEndsADecoder).utf8)),
    Input(
      kind: .metricKit, name: "payload-of-the-deepest-frames",
      bytes: Array(Crafted.metricKitPayload(frames: 253).utf8)),
    Input(
      kind: .metricKit, name: "payload-of-frames-past-the-deepest",
      bytes: Array(Crafted.metricKitPayload(frames: 100_000).utf8)),
    Input(
      kind: .tombstone, name: "tombstone-frames-mappings",
      bytes: Crafted.tombstone(frames: 20_000, mappings: 20_000)),
    // read with no mapping, so it is the same whether a mapping is parsed once or once a cause: the test
    // `aMappingIsParsedOnceForAReport` holds that it is once
    Input(
      kind: .javaStack, name: "stack-of-causes",
      bytes: Array(Crafted.stackOfCauses(64, mapID: mapID).utf8)),
    Input(
      kind: .cxxNames, name: "cxx-name-of-shared-closures",
      bytes: Array(Crafted.cxxNameOfSharedClosures(levels: 60).utf8)),
    Input(
      kind: .cxxNames, name: "cxx-name-of-shared-empty-packs",
      bytes: Array(Crafted.cxxNameOfSharedEmptyPacks(levels: 60).utf8)),
    Input(
      kind: .cxxNames, name: "cxx-name-of-a-shared-long-literal",
      bytes: Array(Crafted.cxxNameOfASharedLongLiteral(digits: 4_000, uses: 1_900).utf8)),
    Input(
      kind: .cxxNames, name: "cxx-name-of-local-names-before-digits",
      bytes: Array(
        Crafted.cxxNameOfLocalNamesBeforeDigits(locals: 100, digits: 6_000, casts: 6).utf8)),
    Input(
      kind: .swiftNames, name: "swift-name-of-repeated-parameters",
      bytes: Array(Crafted.swiftNameOfRepeatedParameters(runs: 1_000).utf8)),
  ]
}

let fixtures: [Input] = [
  ("debuginfo/libnames.so", Kind.symbolFile), ("debuginfo/libnames-zlib.so", .symbolFile),
  ("debuginfo/libnames-zstd.so", .symbolFile), ("debuginfo/relocated-arm64.o", .symbolFile),
  ("debuginfo/relocated-arm.o", .symbolFile), ("debuginfo/relocated-x86.o", .symbolFile),
  ("debuginfo/relocated-x86_64.o", .symbolFile), ("debuginfo/libshapes-dwarf4.so", .symbolFile),
  ("debuginfo/libshapes-dwarf5.so", .symbolFile), ("debuginfo/libnames-thumb.so", .symbolFile),
  ("debuginfo/libandroidx.graphics.path.so", .symbolFile), ("debuginfo/names.dSYM", .symbolFile),
  ("debuginfo/SwiftApp.dSYM", .symbolFile), ("debuginfo/SwiftShapes.dSYM", .symbolFile),
  ("symbolicate/libcrasher.so", .symbolFile), ("symbolicate/app-arm64.dwarf", .symbolFile),
  ("symbolicate/mapping.txt", .mapping), ("retrace/two-mappings/first.txt", .mapping),
  ("retrace/cases/choices/mapping.txt", .mapping),
  ("android/tombstone.pb", .tombstone), ("ios/crash-diagnostic.json", .metricKit),
].map { Input(kind: $1, name: $0, bytes: fixture($0)) }

/// The names of a recorded file: its runs of a mangled name's characters that start with one of `prefixes`.
func recordedNames(_ path: String, as kind: Kind, prefixes: [String]) -> [Input] {
  let prefixes = prefixes.map { Array($0.utf8) }
  let names = fixture(path).split { byte in
    let c = Unicode.Scalar(byte)
    return
      !(c.properties.isASCIIHexDigit || ("G"..."Z").contains(c) || ("g"..."z").contains(c)
      || c == "_" || c == "$" || c == ".")
  }
  return names.filter { name in prefixes.contains { name.starts(with: $0) } }
    .map { Input(kind: kind, name: path, bytes: Array($0)) }
}

/// A kind's names: the recorded ones, which hold few parts named twice, and those crafted to name one part twice at each
/// of three levels, which a mutation makes more of.
struct Names {
  var recorded: [Input]
  var crafted: [Input]

  init(_ kind: Kind, recorded: [Input], crafted: [String]) {
    self.recorded = recorded
    self.crafted = crafted.map {
      Input(kind: kind, name: "crafted names", bytes: Array($0.utf8))
    }
  }

  func one(random: inout Random) -> Input {
    let names = random.below(4) == 0 ? crafted : recorded
    return names[random.below(names.count)]
  }
}

let cxxNames = Names(
  .cxxNames,
  recorded: recordedNames("cxxdemangle/DemangleTestCases.inc", as: .cxxNames, prefixes: ["_Z"])
    + recordedNames("cxxdemangle/demangle-expected", as: .cxxNames, prefixes: ["_Z"]),
  crafted: [
    Crafted.cxxNameOfSharedClosures(levels: 3), Crafted.cxxNameOfSharedEmptyPacks(levels: 3),
  ])
let swiftNames = Names(
  .swiftNames,
  recorded: recordedNames(
    "swiftdemangle/names.txt", as: .swiftNames, prefixes: ["$s", "$S", "_$s", "_$S", "_T"]),
  crafted: [Crafted.swiftNameOfRepeatedParameters(runs: 3)])

/// The values that most often reach past a check: all ones, a sign bit, a page past a 32-bit size.
let large: [UInt64] = [
  .max, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff, 0x7fff_ffff, 0x8000_0000,
  0x1_0000_0000, 0x4000_0000, 0x10000, 0,
]

func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }

/// A few of the edits a corrupt or crafted file holds: a bit, a byte, a large integer, an inflated LEB128, a cut, a
/// repeated run, and in a JSON a number that ends a decoder.
func mutated(_ input: Input, random: inout Random) -> Input {
  var bytes = input.bytes
  if bytes.isEmpty || random.below(12) == 0 {
    return Input(
      kind: input.kind, name: input.name + " cut",
      bytes: Array(bytes.prefix(random.below(bytes.count + 1))))
  }
  // a number of a JSON, or of a mapping, is at times one that ends a decoder
  if [.metricKit, .mapping].contains(input.kind), random.below(4) == 0 {
    let from = random.below(bytes.count)
    if let start = bytes[from...].firstIndex(where: isDigit) {
      let end = bytes[start...].firstIndex { !isDigit($0) } ?? bytes.endIndex
      bytes.replaceSubrange(start..<end, with: Crafted.numberThatEndsADecoder.utf8)
    }
  }
  for _ in 0..<(1 + random.below(6)) {
    let at = random.below(bytes.count)
    switch random.below(6) {
    case 0:
      bytes[at] ^= 1 << UInt8(random.below(8))
    case 1:
      bytes[at] = UInt8(truncatingIfNeeded: random.next())
    case 2:
      let value = large[random.below(large.count)]
      let width = [2, 4, 8][random.below(3)]
      for i in 0..<min(width, bytes.count - at) {
        bytes[at + i] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(i)))
      }
    case 3:
      bytes[at] |= 0x80
      bytes.insert(
        contentsOf: [UInt8](repeating: 0xff, count: 1 + random.below(12)) + [0x7f], at: at + 1)
    case 4:
      let length = min(1 + random.below(256), bytes.count - at)
      let run = Array(bytes[at..<(at + length)])
      bytes.insert(
        contentsOf: Array([[UInt8]](repeating: run, count: 1 + random.below(64)).joined()), at: at)
    default:
      bytes.remove(at: at)
    }
    if bytes.isEmpty { break }
  }
  return Input(kind: input.kind, name: input.name + " mutated", bytes: bytes)
}

/// `piece` with each substitution in it naming the one of `index`, `S_` the first: a chain of such copies, each naming
/// what the one before it added, is what doubles with each.
func naming(_ index: Int, in piece: ArraySlice<UInt8>) -> [UInt8] {
  let substitution = Array(
    (index == 0 ? "S_" : "S\(String(index - 1, radix: 36).uppercased())_").utf8)
  var out: [UInt8] = []
  var at = piece.startIndex
  while at < piece.endIndex {
    if piece[at] == UInt8(ascii: "S"),
      let end = piece[at...].prefix(5).firstIndex(of: UInt8(ascii: "_"))
    {
      out += substitution
      at = end + 1
    } else {
      out.append(piece[at])
      at += 1
    }
  }
  return out
}

/// A name with a piece of it repeated, at times each copy naming what the one before it added, and at times an edit of
/// a file's: a name costs more than its length by naming again what it named before.
func mutatedName(_ input: Input, random: inout Random) -> Input {
  var bytes = input.bytes
  let at = random.below(bytes.count)
  // a production begins at a capital letter and most end with an E
  let start = bytes[at...].firstIndex { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) } ?? at
  let ends = bytes[start...].prefix(24).indices.filter { bytes[$0] == UInt8(ascii: "E") }
  let end =
    ends.isEmpty
    ? min(bytes.count, start + 1 + random.below(24)) : ends[random.below(ends.count)] + 1
  let piece = bytes[start..<end]
  let copies = 1 + random.below(64)
  if random.below(2) == 0 {
    bytes.insert(contentsOf: repeatElement(Array(piece), count: copies).joined(), at: end)
  } else {
    let (first, step) = (random.below(4), 1 + random.below(3))
    bytes =
      Array((input.kind == .cxxNames ? "_Z1f" : "$s").utf8) + piece
      + (0..<copies).flatMap { naming(first + $0 * step, in: piece) }
  }
  let repeated = Input(kind: input.kind, name: input.name, bytes: bytes)
  return random.below(4) == 0 ? mutated(repeated, random: &random) : repeated
}

/// A hundred names, each mutated, as one input: an input is a file written, which takes the time of reading a hundred
/// names.
func mutated(_ names: Names, random: inout Random) -> Input {
  let mutations = (0..<100).map { _ in mutatedName(names.one(random: &random), random: &random) }
  return Input(
    kind: mutations[0].kind, name: "of a hundred mutated names",
    bytes: Array(mutations.map(\.bytes).joined(separator: [UInt8(ascii: "\n")])))
}

/// The processor time the process has taken, in seconds.
@Sendable func processorSeconds() -> Double {
  Double(clock()) / Double(CLOCKS_PER_SEC)
}

/// The input being read and the processor time taken when it began, which the watchdog reads.
final class Running: Sendable {
  private let input = Mutex((name: "", began: processorSeconds()))

  func start(_ name: String) {
    input.withLock { $0 = (name, processorSeconds()) }
  }

  var current: (name: String, seconds: Double) {
    input.withLock { ($0.name, processorSeconds() - $0.began) }
  }
}

/// The process's peak resident size: getrusage counts it in KiB on Linux and in bytes on macOS.
@Sendable func residentBytes() -> Int {
  var usage = rusage()
  #if os(Linux)
    unsafe getrusage(Int32(RUSAGE_SELF.rawValue), &usage)
    return usage.ru_maxrss * 1024
  #else
    unsafe getrusage(RUSAGE_SELF, &usage)
    return usage.ru_maxrss
  #endif
}

let running = Running()
let watchdog = Thread {
  while true {
    Thread.sleep(forTimeInterval: 0.1)
    let (name, seconds) = running.current
    if seconds > secondsPerInput {
      fail(
        "\(name) took more than \(Int(holding: secondsPerInput)) s of processor time; the input is \(pending.path)"
      )
    }
    if residentBytes() > maxResidentBytes {
      fail(
        "\(name) grew the process past \(maxResidentBytes >> 20) MiB; the input is \(pending.path)")
    }
  }
}
watchdog.start()

func run(_ input: Input) {
  do {
    try Data(input.bytes).write(to: pending)
  } catch {
    fail("cannot write \(pending.path): \(error)")
  }
  let name = "\(input.kind.rawValue) \(input.name)"
  running.start(name)
  read(input)
  // the watchdog looks every 0.1 s: an input whose peak passed in between is named here, with its bytes still kept
  if residentBytes() > maxResidentBytes {
    fail(
      "\(name) grew the process past \(maxResidentBytes >> 20) MiB; the input is \(pending.path)")
  }
}

var random = Random(state: seed)
var count = 0
for input in crafted() {
  run(input)
  count += 1
}
let deadline = Date().addingTimeInterval(seconds)
while Date() < deadline {
  let input =
    switch random.below(8) {
    case 0: mutated(cxxNames, random: &random)
    case 1: mutated(swiftNames, random: &random)
    default: mutated(fixtures[random.below(fixtures.count)], random: &random)
    }
  run(input)
  count += 1
}
do {
  try FileManager.default.removeItem(at: output)
} catch {
  fail("cannot remove \(output.path): \(error)")
}
print("ReaderFuzz: \(count) inputs, seed \(seed): none aborted, hung or grew past its bounds")
