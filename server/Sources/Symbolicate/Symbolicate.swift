public import Budget
import DebugInfo
public import Domain
import MarkRuns
public import Reports
import Retrace

/// The symbol files of the app's own a report's frames name: each R8 mapping a Java frame's file name carries, and
/// each native frame's binary that `isAppOwn` says the app ships; sorted.
public func debugIDs(of report: SentReport, isAppOwn: (_ binary: String) -> Bool) -> [DebugID] {
  Set(
    report.exceptions.flatMap(\.frames).compactMap { frame -> DebugID? in
      switch frame {
      case .java(let java): java.file.flatMap(MapID.init(sourceFile:)).map(r8)
      case .native(let native): isAppOwn(native.binary) ? native.debugID : nil
      case .source: nil
      }
    }
  ).sorted()
}

/// What `symbolicate` answers: what is stored of the report, and for the journal the symbol files that could not be
/// read and the names in the others that were refused.
public struct SymbolicatedReport: Equatable, Sendable {
  public var resolved: Resolved
  /// Each once, in the order the frames first named them.
  public var unreadableFiles: [UnreadableFile]
  /// Each symbol file with such a name once, in their ids' order.
  public var refusedNames: [RefusedNames]

  public init(resolved: Resolved, unreadableFiles: [UnreadableFile], refusedNames: [RefusedNames]) {
    self.resolved = resolved
    self.unreadableFiles = unreadableFiles
    self.refusedNames = refusedNames
  }
}

/// The mangled names of a symbol file that a report's frames asked for and that were past what is read of one name: their
/// frames show them as the file holds them.
public struct RefusedNames: Equatable, Sendable {
  public let file: DebugID
  /// Each name once, however many frames have it.
  public fileprivate(set) var count = 1
  /// The first that was asked for, of at most `maxQuotedBytes`, and why, in words.
  public let first: String
  public let why: String

  init(file: DebugID, first: String, why: String) {
    self.file = file
    self.first = cutForTheJournal(first)
    self.why = why
  }
}

/// A symbol file that was there and could not be read, or whose lookups took more than they may.
public struct UnreadableFile: Equatable, Sendable {
  public let file: DebugID
  /// In words, as the journal says it, of at most `maxQuotedBytes`, and for a mapping's broken line as many again, which are
  /// the line's.
  public let reason: String

  public init(file: DebugID, reason: String) {
    self.file = file
    self.reason = cutForTheJournal(reason)
  }

  /// The words of what is wrong are bounded by what they are, and leave the line all of its own bound.
  init(file: DebugID, brokenAt line: BrokenLine) {
    self.file = file
    let start = cutForTheJournal(line.start + (line.bytesLeftOut > 0 ? "…" : ""))
    reason = "\(SymbolFileError.malformed(line.words)): \(start)"
  }
}

/// What the journal quotes of a symbol file, such as a name in a reason, may have megabytes in a crafted one, and
/// journald splits a line past 48 KiB, which is no JSON then.
let maxQuotedBytes = 200

/// `text` in at most `maxQuotedBytes`, cut before a character that passes them, with "…" where it is cut.
private func cutForTheJournal(_ text: String) -> String {
  guard text.utf8.count > maxQuotedBytes else {
    return text
  }
  let ellipsis = "…"
  var cut = String.UnicodeScalarView()
  var bytes = ellipsis.utf8.count
  // bounded: at most maxQuotedBytes
  for scalar in text.unicodeScalars {
    bytes += scalar.utf8.count
    guard bytes <= maxQuotedBytes else {
      break
    }
    cut.append(scalar)
  }
  return String(cut) + ellipsis
}

/// Names a report's frames with the bytes of the symbol files of `debugIDs(of:isAppOwn:)` that were uploaded; each
/// file is parsed here once for the report, within a budget of its own size that the report's files share, so the
/// files' bytes and their parsing together stay within the bytes of `sharing` and the steps of their parsing within
/// its steps, and within those of one file as large as all (the server's are `maxBytes` and `maxSteps`): files past
/// its bytes together leave the report `tooMuchWork`, and one parsed once the others spent the rest is unreadable.
/// Looking the frames up draws from one budget of the report's steps, and of `baseBytes` at the most, as it holds them beside
/// the files: a file whose lookups pass it is unreadable
/// from that frame on, and what was named before stays. The report's `budget` is drawn for its frames alone.
// lookup: a symbol file's bytes, found by its id
public func symbolicate(
  _ report: SentReport, files: [DebugID: [UInt8]], budget: inout WorkBudget,
  sharing: WorkBudget
) throws(Unresolved) -> SymbolicatedReport {
  // bounded: a turn a symbol file, which the worker read whole
  let held = files.values.reduce(0) { $0 + $1.count }
  guard held <= sharing.bytesLimit else {
    throw .tooMuchWork
  }
  var parsed = ParsedFiles(
    files: files, held: held, sharing: sharing,
    lookups: WorkBudget(bytes: min(budget.bytesLimit, baseBytes), steps: budget.stepsLimit))
  let isJava = report.exceptions.flatMap(\.frames).contains {
    if case .java = $0 { true } else { false }
  }
  var exceptions: [Thrown] = []
  do throws(TooMuchWork) {
    for exception in report.exceptions {
      try budget.step()
      if isJava {
        exceptions.append(try retraced(exception, files: &parsed, budget: &budget))
        continue
      }
      var frames: [Frame] = []
      var leftOut = 0
      for frame in exception.frames {
        try budget.step()
        guard frames.count < maxFramesPerException else {
          leftOut += 1
          continue
        }
        switch frame {
        case .java:
          continue
        case .source(let source):
          frames.append(.source(source))
        case .native(let native):
          let all = named(native, files: &parsed)
          let kept = all.prefix(maxFramesPerException - frames.count)
          frames += kept
          leftOut += all.count - kept.count
        }
      }
      exceptions.append(thrown(exception, type: exception.type, frames, leftOut: leftOut))
    }
  } catch {
    throw .tooMuchWork
  }
  return SymbolicatedReport(
    resolved: Resolved(
      outcome: report.outcome, unreadTrace: report.unreadTrace, exceptions: exceptions),
    unreadableFiles: parsed.unreadable, refusedNames: parsed.refusedNames)
}

/// `exception` with the frames that it is named with, and how many are left out: `leftOut` of them here, as an inlined call is
/// a frame of its own, beside those that its reader did.
private func thrown(_ exception: SentException, type: String, _ frames: [Frame], leftOut: Int)
  -> Thrown
{
  var thrown = Thrown(type: type, message: exception.message, frames: frames)
  thrown.framesLeftOut = exception.framesLeftOut + leftOut
  thrown.causesLeftOut = exception.causesLeftOut
  return thrown
}

/// Each symbol file, parsed when a frame first asks for it.
private struct ParsedFiles {
  enum File<Parsed> {
    case notUploaded
    /// `ParsedFiles.unreadable` has it in words.
    case unreadable(Unreadable)
    case read(Parsed)
  }

  // lookup: a symbol file's bytes, found by its id
  let files: [DebugID: [UInt8]]
  /// The bytes the files and what is made of them may hold together, and the most steps their parsing may take together.
  let sharing: WorkBudget
  /// The steps it may: those of a file as large as all of them, and no more than `sharing` has.
  let sharedSteps: Int
  /// The bytes the files and what is made of those parsed hold, and the steps their parsing took.
  private var held: Int
  private var taken = 0
  /// What looking up the report's frames may still spend, in all its files.
  var lookups: WorkBudget
  // lookup: a parsed native file, found by its id
  private var tables: [DebugID: File<SymbolTable>] = [:]
  // lookup: a parsed mapping, found by its id
  private var mappings: [DebugID: File<Mapping>] = [:]
  private(set) var unreadable: [UnreadableFile] = []
  // lookup: what is said of a file's refused names, found by its id
  private var refused: [DebugID: RefusedNames] = [:]
  /// The names counted in `refused`, by their file.
  // lookup: whether a name was counted already
  private var counted: [DebugID: Set<TextByItsBytes>] = [:]

  var refusedNames: [RefusedNames] {
    refused.values.sorted { $0.file < $1.file }
  }

  // lookup: a symbol file's bytes, found by its id
  init(files: [DebugID: [UInt8]], held: Int, sharing: WorkBudget, lookups: WorkBudget) {
    self.files = files
    self.held = held
    self.sharing = sharing
    sharedSteps = min(WorkBudget(reading: held).stepsLimit, sharing.stepsLimit)
    self.lookups = lookups
  }

  mutating func table(_ id: DebugID) -> File<SymbolTable> {
    if let file = tables[id] {
      return file
    }
    let file = parse(id) { (bytes, budget) throws(NotRead) in
      do throws(SymbolFileError) {
        return try SymbolTable(reading: bytes, debugID: id.id, budget: &budget)
      } catch {
        throw .symbolFile(error)
      }
    }
    tables[id] = file
    return file
  }

  mutating func mapping(_ id: DebugID) -> File<Mapping> {
    if let file = mappings[id] {
      return file
    }
    let file = parse(id) { (bytes, budget) throws(NotRead) in
      do throws(MappingError) {
        return try Mapping(parsing: bytes, budget: &budget)
      } catch {
        throw .mapping(error)
      }
    }
    mappings[id] = file
    return file
  }

  private enum NotRead: Error {
    case symbolFile(SymbolFileError)
    case mapping(MappingError)
  }

  /// Parses the file of `id` within a budget of its size, no more than the files still share. What it holds once it is
  /// parsed is what the others may not, and the steps of its parse are spent, read or refused.
  private mutating func parse<Parsed>(
    _ id: DebugID, _ read: ([UInt8], inout WorkBudget) throws(NotRead) -> Parsed
  ) -> File<Parsed> {
    guard let bytes = files[id] else {
      return .notUploaded
    }
    let own = WorkBudget(reading: bytes.count)
    var budget = WorkBudget(
      bytes: min(own.bytesLimit, sharing.bytesLimit - held),
      steps: min(own.stepsLimit, sharedSteps - taken))
    let file: File<Parsed>
    do throws(NotRead) {
      file = .read(try read(bytes, &budget))
      // what the others may not hold; of a file that is refused, nothing is
      held += budget.bytesSpent
    } catch {
      let (why, said): (Unreadable, UnreadableFile) =
        switch error {
        case .symbolFile(.tooMuchWork(let spent)), .mapping(.tooMuchWork(let spent)):
          (
            .pastItsBudget,
            UnreadableFile(
              file: id,
              reason: "past its budget: \(whatItPassed(spent, own: own, count: bytes.count))")
          )
        case .symbolFile(let error):
          (
            error == .noSlice ? .noSliceOfItsID : .malformed,
            UnreadableFile(file: id, reason: error.description)
          )
        case .mapping(.broken(let line)): (.malformed, UnreadableFile(file: id, brokenAt: line))
        }
      unreadable.append(said)
      file = .unreadable(why)
    }
    taken += budget.stepsSpent
    return file
  }

  /// Which bound the parse of a file of `count` bytes passed: the one its size gives it, or what the report's other symbol
  /// files leave of what all share, said with how much of it is theirs, so that a file too large by itself is told from
  /// files too large together.
  private func whatItPassed(_ spent: TooMuchWork, own: WorkBudget, count: Int) -> String {
    let isOwn =
      switch spent.resource {
      case .bytes: spent.limit == own.bytesLimit
      // a file so large that its size alone gives it all the steps there are met those, and not what its size gives
      case .steps: spent.limit == own.stepsLimit && own.stepsLimit < sharing.stepsLimit
      }
    if isOwn {
      return spent.description
    }
    return switch spent.resource {
    case .bytes:
      "this file's \(count) bytes and what is made of them pass the \(sharing.bytesLimit) bytes a report's symbol files share, of which the others hold \(held - count)"
    case .steps:
      "reading this file's \(count) bytes passes the \(sharedSteps) steps a report's symbol files share, of which the others took \(taken)"
    }
  }

  /// Counts a name of the file that was refused, once. The look for it reads its bytes, for each of which the lookup that
  /// found the name drew a step (`SymbolTable.locations`), and nothing bounds how many a name past the demanglers' has.
  mutating func count(refusedName name: String, why: String, in id: DebugID) {
    guard counted[id, default: []].insert(TextByItsBytes(name)).inserted else {
      return
    }
    if refused[id] == nil {
      refused[id] = RefusedNames(file: id, first: name, why: why)
    } else {
      refused[id]?.count += 1
    }
  }

  /// Takes a file that parsed as unreadable from here on: looking frames up in it took more than the lookups may.
  mutating func refuse(_ id: DebugID, _ spent: TooMuchWork) {
    if case .read? = tables[id] {
      tables[id] = .unreadable(.pastItsBudget)
    } else if case .read? = mappings[id] {
      mappings[id] = .unreadable(.pastItsBudget)
    } else {
      return
    }
    let why =
      switch spent.resource {
      case .bytes: "more than the lookups of any report may hold"
      case .steps: "more than a report of its size needs"
      }
    unreadable.append(
      UnreadableFile(
        file: id,
        reason:
          "past its budget: looking up the report's frames takes more than \(spent.limit) \(spent.resource.rawValue), \(why)"
      ))
  }
}

private func r8(_ id: MapID) -> DebugID {
  DebugID(kind: .r8Mapping, id: id.rawValue)
}

private func named(_ frame: SentNativeFrame, files: inout ParsedFiles) -> [Frame] {
  func asSent(_ naming: Naming) -> [Frame] {
    [
      .native(
        NativeFrame(
          binary: frame.binary, offset: frame.offset, function: frame.function, file: nil,
          line: nil, naming: naming))
    ]
  }
  guard let id = frame.debugID else {
    return asSent(.asSent)
  }
  let table: SymbolTable
  switch files.table(id) {
  case .notUploaded: return asSent(.noSymbolFile(id))
  case .unreadable(let why): return asSent(.unreadable(id, why: why))
  case .read(let read): table = read
  }
  let locations: [Location]
  do throws(TooMuchWork) {
    locations =
      frame.isReturnAddress
      ? try table.locations(ofCallReturningTo: frame.offset, budget: &files.lookups)
      : try table.locations(at: frame.offset, budget: &files.lookups)
  } catch {
    files.refuse(id, error)
    return asSent(.unreadable(id, why: .pastItsBudget))
  }
  // bounded: a turn a location the lookup drew
  for location in locations {
    if let name = location.function, let why = location.nameRefused {
      files.count(refusedName: name, why: why, in: id)
    }
  }
  let named = locations.filter { $0.function != nil }
  guard !named.isEmpty else {
    return asSent(.unnamed(id))
  }
  return named.map {
    .native(
      NativeFrame(
        binary: frame.binary, offset: frame.offset, function: $0.function, file: $0.path,
        line: $0.line, naming: .named(by: id)))
  }
}

/// Each frame is remapped by the mapping that its file names. The exception's class, which names none, is given its name by the
/// first that knows it, in their ids' order, of those that its frames name. A mapping is unreadable from the frame on
/// whose lookup takes more than the lookups may, and each of them where the look for the class does.
private func retraced(
  _ exception: SentException, files: inout ParsedFiles, budget: inout WorkBudget
)
  throws(TooMuchWork) -> Thrown
{
  var sent: [(frame: SentJavaFrame, id: MapID?)] = []
  for frame in exception.frames {
    try budget.step()
    if case .java(let java) = frame {
      sent.append((java, java.file.flatMap(MapID.init(sourceFile:))))
    }
  }
  let ids = Set(sent.compactMap(\.id)).sorted { $0.rawValue < $1.rawValue }
  var mappings: [Mapping] = []
  for id in ids {
    try budget.step()
    if case .read(let mapping) = files.mapping(r8(id)) {
      mappings.append(mapping)
    }
  }
  var type = exception.type
  // nil where every mapping is refused, so that none is asked
  var remapper: Remapper?
  do throws(TooMuchWork) {
    type = try originalClass(of: type, in: mappings, budget: &files.lookups) ?? type
    remapper = try Remapper(thrown: type, budget: &files.lookups)
  } catch {
    for id in ids {
      try budget.step()
      files.refuse(r8(id), error)
    }
  }
  var frames: [Frame] = []
  var leftOut = 0
  for (frame, mapID) in sent {
    try budget.step()
    guard frames.count < maxFramesPerException else {
      leftOut += 1
      continue
    }
    guard let mapID else {
      remapper?.passOver()
      frames.append(.java(JavaFrame(frame, naming: .asSent)))
      continue
    }
    let id = r8(mapID)
    let mapping: Mapping
    switch files.mapping(id) {
    case .notUploaded:
      remapper?.passOver()
      frames.append(.java(JavaFrame(frame, naming: .noSymbolFile(id))))
      continue
    case .unreadable(let why):
      remapper?.passOver()
      frames.append(.java(JavaFrame(frame, naming: .unreadable(id, why: why))))
      continue
    case .read(let read):
      mapping = read
    }
    var answer = Remapped.unknown
    do throws(TooMuchWork) {
      answer =
        try remapper?.remap(
          ObfuscatedFrame(className: frame.className, method: frame.method, line: frame.line),
          by: mapping, named: mapID, budget: &files.lookups) ?? .unknown
    } catch {
      files.refuse(id, error)
      frames.append(.java(JavaFrame(frame, naming: .unreadable(id, why: .pastItsBudget))))
      continue
    }
    switch answer {
    case .unknown:
      frames.append(.java(JavaFrame(frame, naming: .unnamed(id))))
    case .leftOut:
      break
    case .calls(let calls, let past):
      let kept = calls.prefix(maxFramesPerException - frames.count)
      leftOut += past + calls.count - kept.count
      frames += kept.map { named($0, by: id) }
    }
  }
  if let remapper {
    remapper.letGo(budget: &files.lookups)
  }
  return thrown(exception, type: type, frames, leftOut: leftOut)
}

/// A frame of the one method at the one line that the call was, or of what it may have been.
private func named(_ call: OriginalCall, by id: DebugID) -> Frame {
  if let method = call.methods.first, call.methods.count + call.methodsLeftOut == 1,
    !call.mayBeNone, method.lines.count + method.linesLeftOut <= 1
  {
    return .java(
      JavaFrame(
        className: method.className, method: method.name, file: method.file,
        line: method.lines.first, naming: .named(by: id)))
  }
  return .javaChoice(
    JavaChoice(
      methods: call.methods.map {
        JavaChoice.Method(
          className: $0.className, method: $0.name, file: $0.file, lines: $0.lines,
          linesLeftOut: $0.linesLeftOut)
      }, methodsLeftOut: call.methodsLeftOut, mayBeNone: call.mayBeNone, naming: .named(by: id)))
}

extension JavaFrame {
  fileprivate init(_ frame: SentJavaFrame, naming: Naming) {
    self.init(
      className: frame.className, method: frame.method, file: frame.file, line: frame.line,
      naming: naming)
  }
}

/// How many of a report's frames each naming but as sent has, as the worker's journal line says them: `unnamed` counts
/// the frames whose symbol file was there and named nothing, so a reader's gap shows in production.
public struct Namings: Equatable, Sendable {
  public var named = 0
  public var unnamed = 0
  public var unreadable = 0
  public var noSymbolFile = 0

  public init(_ resolved: Resolved) {
    // bounded: the exceptions symbolicate drew, each keeping at most maxFramesPerException frames
    for frame in resolved.exceptions.flatMap(\.frames) {
      switch frame.naming {
      case .asSent: break
      case .named: named += 1
      case .unnamed: unnamed += 1
      case .unreadable: unreadable += 1
      case .noSymbolFile: noSymbolFile += 1
      }
    }
  }
}
