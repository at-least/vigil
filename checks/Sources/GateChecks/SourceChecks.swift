import SwiftParser
import SwiftSyntax

public struct SourceFile: Sendable {
  /// Relative to the repository, as findings print it.
  public var path: String
  public var target: String
  public var isTest: Bool
  public var text: String

  public init(path: String, target: String, isTest: Bool, text: String) {
    self.path = path
    self.target = target
    self.isTest = isTest
    self.text = text
  }
}

/// The syntax checks of server/SPEC.md section 7: imports, the transaction escapes, a for-in over a FileManager
/// enumerator, a closure in a macro's argument inside a closure and a program run outside the harness in every file;
/// Dictionary types and the name JSONEncoder in sources; clock reads and a network call in a decision target's sources;
/// a loop that does not draw from its budget in a budgeted reader's sources; a request's body read in HTTP outside its
/// one reader, and its JSON outside its own. `manifest` is the package's that declares
/// the file's target, read from `manifestPath`, which a refused import names.
public func check(_ file: SourceFile, in manifest: Manifest, at manifestPath: String) -> [Finding] {
  guard !isOneRPCGenerated(file) else { return [] }
  let tree = Parser.parse(source: file.text)
  let checker = Checker(file: file, manifest: manifest, manifestPath: manifestPath, tree: tree)
  checker.walk(tree)
  return checker.findings
}

/// The check of JSONDecoder, over all the files at once: the name stands in the server's sources only where `mayStand`,
/// which is `decodersMayStand` in the gate, names the place, and there as many times as it says, so that an entry whose
/// file or function is gone is refused too.
// lookup: a place's by its name, sorted where all are read
public func checkDecoders(
  _ files: [SourceFile], mayStand: [String: (times: Int, why: String)]
) -> [Finding] {
  let list = "decodersMayStand of checks/Sources/GateChecks/SourceChecks.swift"
  var findings: [Finding] = []
  // lookup: a place's by its name, as the list is read
  var met: [String: [String]] = [:]
  for file in files
  where !file.isTest && !decodeForTheTests.contains(file.target) && !isOneRPCGenerated(file)
    && file.text.contains("JSONDecoder")
  {
    let tree = Parser.parse(source: file.text)
    let converter = SourceLocationConverter(fileName: file.path, tree: tree)
    let source = "\(file.target)/\(file.path.split(separator: "/").last ?? "")"
    for token in tree.tokens(viewMode: .sourceAccurate)
    where token.identifier?.name == "JSONDecoder" {
      let location = token.startLocation(converter: converter)
      let at = "\(file.path):\(location.line):\(location.column)"
      let refusal: String
      if let function = functionAround(token) {
        let place = "\(source) \(function)"
        if mayStand[place] != nil {
          met[place, default: []].append(at)
          continue
        }
        refusal =
          "JSONDecoder stands in \(place), which \(list) does not name. \(howToDecode); only where a "
          + "JSONDecoder still stands, add \"\(place)\" to the list with how many times it names JSONDecoder and why it "
          + "may stand"
      } else {
        refusal =
          "JSONDecoder stands in \(source) in no function: \(list) admits one by the function that names it, and what "
          + "stands in none cannot be told from any other of its file. Move it into a function of its own, which makes the "
          + "decoder and decodes with it, and see that one's refusal. \(howToDecode)"
      }
      findings.append(Finding(place: at, message: refusal))
    }
  }
  for (place, listed) in mayStand.sorted(by: { $0.key < $1.key }) {
    let places = met[place] ?? []
    let fix: String
    if places.count < listed.times {
      fix =
        "where the file or the function was renamed, write its new name; where a decoder is gone, "
        + (places.isEmpty ? "remove the entry" : "write \(places.count)")
    } else if places.count > listed.times {
      fix =
        "\(places.joined(separator: ", ")): where the entry's reason (\(listed.why)) holds for each, write "
        + "\(places.count); where it does not for one, take that one out. \(howToDecode)"
    } else {
      continue
    }
    findings.append(
      Finding(
        place: "checks/Sources/GateChecks/SourceChecks.swift",
        message:
          "decodersMayStand lists \"\(place)\" with JSONDecoder named \(listed.times)x, and it is named \(places.count)x "
          + "there: \(fix)"))
  }
  return findings
}

private let howToDecode =
  "Foundation's ends the process at some numbers where an Int goes and at JSON nested deep. Write try "
  + "\(howToReadABody) of a caller's body in HTTP, and elsewhere try OneRPCWire.read(T.self, from: json, nameOfTheWhole: "
  + "\"the file\"), and name no JSONDecoder: that needs no entry. No decoder and no read counts the combining marks of a "
  + "value, so cut a stranger's JSON by withoutLongMarkRuns(inJSON:) of MarkRuns before either. Of a stranger's that nests "
  + "deeper than OneRPCWire.read takes, or that is read within a budget, give each whole number the type WholeNumber of Domain, and let no "
  + "type hold itself; JSON that vigil itself wrote, or of which texts alone are read, is decoded as it is"

/// HTTP's one call that reads a caller's JSON.
private let howToReadABody = "readCallersJSON(T.self, of: sent) { why in <the refusal> }"

/// The name of the function that holds `node`, the innermost.
private func functionAround(_ node: some SyntaxProtocol) -> String? {
  var parent = node.parent
  while let current = parent {
    if let function = current.as(FunctionDeclSyntax.self) { return function.name.text }
    parent = current.parent
  }
  return nil
}

/// OneRPC's output from sdk/swift/Schema, held by OneRPC's own tests and by GenerateAPITests, which fails while a
/// file differs from what the schema generates: no check of the server's own code reads it.
func isOneRPCGenerated(_ file: SourceFile) -> Bool {
  file.path.hasSuffix(".generated.swift")
    && file.text.hasPrefix("// Code generated by OneRPC from ")
}

/// The comment that lets a Dictionary stand: on the declaration or statement that holds it, with the reason its order
/// never reaches output.
public let lookupMarker = "// lookup: "

/// The comment that lets a reader's loop stand without drawing from its budget: on the line before the loop (its
/// label's line for a labeled one), with the reason its bound is a constant or already drawn.
public let boundedMarker = "// bounded: "

/// The Objective-C runtime's types as Swift names them, which Foundation brings into every file on macOS alone: a
/// top-level type of the same name builds on Linux and is ambiguous on macOS in a module that imports both. `SEL`,
/// `BOOL`, `Class` and `id` are not among them, as Swift imports those as `Selector`, `ObjCBool`, `AnyClass` and `Any`.
private let objectiveCRuntimeTypes: Set<String> = [
  "Method", "Ivar", "Category", "Protocol", "IMP", "Selector", "ObjCBool", "objc_property_t",
]

/// Apple's prefixes, under which macOS's Foundation declares more such types (`objc_super`, `mach_header`, `NSZone`):
/// a type of ours never needs one.
private let applePrefixes = ["objc_", "mach_", "NS"]

/// Calls that block their thread until something else happens.
private let blockingCalls: Set<String> = ["wait", "sleep", "usleep", "nanosleep"]

/// The name of the call that blocks its thread, nil for any other call: `.wait(…)` with no base is an enum's case, as in
/// `case .wait(let next):`, and `Task.sleep` suspends its task and blocks no thread.
private func blockingCall(_ node: FunctionCallExprSyntax) -> String? {
  let name: String
  if let member = node.calledExpression.as(MemberAccessExprSyntax.self) {
    guard let base = member.base, base.trimmedDescription != "Task" else { return nil }
    name = member.declName.baseName.text
  } else if let reference = node.calledExpression.as(DeclReferenceExprSyntax.self) {
    name = reference.baseName.text
  } else {
    return nil
  }
  return blockingCalls.contains(name) ? name : nil
}

/// Hazard 17 of server/SPEC.md, as far as a call's name shows it: a call of `blockingCalls`, or of a queue's `sync` or
/// `asyncAndWait`, anywhere in the apps' Swift SDK. The compiler refuses an `await` on the recorder's queue, and not a
/// semaphore waited for there, which a Task signals. Not known here, and so not refused, are the other calls that
/// block: `pthread_cond_wait`, a lock, a read to a file's end.
func swiftSDKWaits(_ files: [RepositoryFile]) -> [Finding] {
  files.filter { $0.path.hasPrefix(swiftSDKFolder) && $0.fileExtension == ".swift" }.flatMap {
    let tree = Parser.parse(source: $0.text)
    let waits = BlockingCalls(path: $0.path, tree: tree)
    waits.walk(tree)
    return waits.findings
  }
}

/// A text cut by a number of Characters in the Swift sources of the SDKs, as far as the constant's name tells it: one
/// Character is a letter with any number of marks, so such a cut bounds no bytes.
func cutsByCharacters(_ files: [RepositoryFile]) -> [Finding] {
  files.filter {
    ($0.path.hasPrefix(swiftSDKFolder) || $0.path.hasPrefix(serverSDKFolder))
      && $0.fileExtension == ".swift"
  }.flatMap {
    let tree = Parser.parse(source: $0.text)
    let cuts = CharacterCuts(path: $0.path, tree: tree)
    cuts.walk(tree)
    return cuts.findings
  }
}

/// A read of the wall clock in the apps' SDKs but where their `start` hands it on: what stands in Vigil.swift's `start`,
/// and the text `System::currentTimeMillis` in Vigil.kt. A class that reads one for itself has a time that no test can
/// set, as a device's owner does. A read is known by the names below alone, and any other API passes: `gettimeofday`, a
/// `Date` made by `.init()`, java.time's `Clock.systemUTC()`, a file's date.
func wallClocksInTheSDKs(_ files: [RepositoryFile]) -> [Finding] {
  let fix =
    "reads the wall clock where no test can set it: take `now` as Recorder does, which start hands over; for a duration "
    + "or a wait take elapsedMs, as a device's date may be set back meanwhile"
  let swift = files.filter { $0.path.hasPrefix(swiftSDKFolder) && $0.fileExtension == ".swift" }
    .flatMap { file in
      let tree = Parser.parse(source: file.text)
      let reads = WallClockReads(mayStandInStart: file.name == "Vigil.swift", tree: tree)
      reads.walk(tree)
      return reads.lines.map { finding(file.path, $0, fix) }
    }
  let read =
    #/\bcurrentTimeMillis\b|\bClock\.System\b|\b(Instant|LocalDateTime)\.now\b|\bCalendar\.getInstance\b|\bDate\(\)/#
    .wordBoundaryKind(.simple)
  let kotlin = files.filter {
    $0.path.hasPrefix(kotlinSDKFolder) && $0.fileExtension == ".kt"
      && !$0.path.hasSuffix(".generated.kt")
  }.flatMap { file in
    numberedLines(kotlinCodeOf(file.text)).filter { line in
      let handedOver = file.name == "Vigil.kt" ? "System::currentTimeMillis" : ""
      return line.text.replacing(handedOver, with: "").contains(read)
    }.map { finding(file.path, $0.number, fix) }
  }
  return swift + kotlin
}

private final class WallClockReads: SyntaxVisitor {
  let mayStandInStart: Bool
  let converter: SourceLocationConverter
  var lines: [Int] = []

  init(mayStandInStart: Bool, tree: SourceFileSyntax) {
    self.mayStandInStart = mayStandInStart
    converter = SourceLocationConverter(fileName: "", tree: tree)
    super.init(viewMode: .all)
  }

  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    let first = node.arguments.first
    let isADateOfNow =
      switch withoutModule(node.calledExpression) {
      case "Date", "Date.init", "NSDate", "NSDate.init":
        first == nil || first?.label?.text == "timeIntervalSinceNow"
      default: false
      }
    let isACRead =
      switch cName(node.calledExpression) {
      case "CFAbsoluteTimeGetCurrent": true
      case "time": first != nil && first?.label == nil
      default: false
      }
    if isADateOfNow || isACRead { refuse(node) }
    return .visitChildren
  }

  /// `.now` with no type before it is a `Date`'s where it is no call, as DispatchTime's is (`.now()`), and no case that a
  /// pattern matches (`case .now:`, `case (.now, _):`, `case .some(.now):`).
  override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
    let isCalled = node.parent?.as(FunctionCallExprSyntax.self)?.calledExpression.id == node.id
    let reads = [
      "Date.now", "Date.timeIntervalSinceReferenceDate", "NSDate.timeIntervalSinceReferenceDate",
    ]
    if reads.contains(withoutModule(node))
      || (node.trimmedDescription == ".now" && !isCalled && !isMatched(node))
    {
      refuse(node)
    }
    return .visitChildren
  }

  override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
    if node.baseName.text == "CLOCK_REALTIME" { refuse(node) }
    return .visitChildren
  }

  private func withoutModule(_ node: some ExprSyntaxProtocol) -> String {
    let text = node.trimmedDescription
    for module in ["Foundation.", "CoreFoundation."] where text.hasPrefix(module) {
      return String(text.dropFirst(module.count))
    }
    return text
  }

  private func refuse(_ node: some SyntaxProtocol) {
    if mayStandInStart, functionAround(node) == "start" { return }
    lines.append(node.startLocation(converter: converter).line)
  }
}

private final class CharacterCuts: SyntaxVisitor {
  let path: String
  let converter: SourceLocationConverter
  var findings: [Finding] = []

  init(path: String, tree: SourceFileSyntax) {
    self.path = path
    converter = SourceLocationConverter(fileName: path, tree: tree)
    super.init(viewMode: .all)
  }

  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
      member.declName.baseName.text == "prefix",
      let limit = node.arguments.first?.expression.trimmedDescription, limit.hasSuffix("Characters")
    {
      let location = member.declName.startLocation(converter: converter)
      findings.append(
        Finding(
          place: "\(path):\(location.line):\(location.column)",
          message:
            "a text cut to \(limit) has no bound in bytes, as one Character is a letter with any number of marks: write "
            + "cutBytes(text, to: a constant named …Bytes)"))
    }
    return .visitChildren
  }
}

/// The recorder's methods that the refusals of `BlockingCalls` name as what to do instead of a wait: the one that awaits an
/// answer in a Task beside the queue, and the one that awaits what the queue has done.
let recorderAwaitsInATask = "send"
let recorderAwaitsItsQueue = "settleWrites"

private final class BlockingCalls: SyntaxVisitor {
  let path: String
  let converter: SourceLocationConverter
  var findings: [Finding] = []

  init(path: String, tree: SourceFileSyntax) {
    self.path = path
    converter = SourceLocationConverter(fileName: path, tree: tree)
    super.init(viewMode: .all)
  }

  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    if let called = blockingCall(node) {
      refuse(
        node,
        "\(called) blocks its thread, and nothing in the apps' SDK waits for another: on the recorder's queue it "
          + "keeps what the app logs meanwhile off the disk, and an app that dies then loses it. Make what it waits "
          + "for `async`, `await` it in a Task beside the queue and give the answer to the queue, as Recorder's "
          + "\(recorderAwaitsInATask) does; for a delay, take a timer on the queue or `Task.sleep`")
    } else if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
      member.base != nil,
      ["sync", "asyncAndWait"].contains(member.declName.baseName.text)
    {
      refuse(
        node,
        "\(member.declName.baseName.text) holds its caller's thread until the queue has done all it was given "
          + "before, and nothing in the apps' SDK waits for another: the app's own thread would stand still through a trim's deletes, and on the "
          + "recorder's queue itself it never ends. Give the queue the work with `async`; where its answer is "
          + "wanted, `await` it by `withCheckedContinuation`, as Recorder's \(recorderAwaitsItsQueue) does"
      )
    }
    return .visitChildren
  }

  func refuse(_ node: FunctionCallExprSyntax, _ message: String) {
    let location = node.startLocation(converter: converter)
    findings.append(
      Finding(place: "\(path):\(location.line):\(location.column)", message: message))
  }
}

/// The C library's and Core Foundation's clock reads, which Foundation brings into Swift.
private let cClockCalls: Set<String> = [
  "time", "clock_gettime", "gettimeofday", "clock", "mach_absolute_time", "mach_continuous_time",
  "CFAbsoluteTimeGetCurrent",
]

/// The modules that bring the C library's and Core Foundation's functions into Swift.
private let cModules: Set<String> = ["Glibc", "Darwin", "Foundation", "CoreFoundation"]

/// The name a function of C is called by, alone or behind the module that brings it: nil for a method of anything else.
private func cName(_ called: ExprSyntax) -> String? {
  if let reference = called.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
  guard let member = called.as(MemberAccessExprSyntax.self),
    let module = member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text,
    cModules.contains(module)
  else { return nil }
  return member.declName.baseName.text
}

/// Whether a pattern matches `node`, alone or as a part of what it is built of: a tuple, an optional's `?` and a case's
/// values.
private func isMatched(_ node: some SyntaxProtocol) -> Bool {
  var part = Syntax(node)
  while let parent = part.parent {
    if parent.is(ExpressionPatternSyntax.self) { return true }
    guard
      parent.is(LabeledExprSyntax.self) || parent.is(LabeledExprListSyntax.self)
        || parent.is(TupleExprSyntax.self) || parent.is(OptionalChainingExprSyntax.self)
        || parent.as(FunctionCallExprSyntax.self).map(isCase) == true
    else { return false }
    part = parent
  }
  return false
}

/// A case is a member of no base (`.some(…)`) or of a chain of names whose last is a type's (`Turn.later(…)`), generic or
/// not, is not `init` and has no closure after it. Any other call is a function's, which is given a value.
private func isCase(_ call: FunctionCallExprSyntax) -> Bool {
  guard call.trailingClosure == nil,
    let member = call.calledExpression.as(MemberAccessExprSyntax.self),
    member.declName.baseName.text != "init"
  else { return false }
  guard let base = member.base else { return true }
  return lastName(ofChain: base)?.first?.isUppercase == true
}

/// The last name of `expression` where it is names alone, each a member of the one before, generic or not.
private func lastName(ofChain expression: ExprSyntax) -> String? {
  if let generic = expression.as(GenericSpecializationExprSyntax.self) {
    return lastName(ofChain: generic.expression)
  }
  if let reference = expression.as(DeclReferenceExprSyntax.self) { return reference.baseName.text }
  guard let member = expression.as(MemberAccessExprSyntax.self), let base = member.base,
    lastName(ofChain: base) != nil
  else { return nil }
  return member.declName.baseName.text
}

/// The C library's environment calls: the environment is read only at an executable's entry.
private let environmentCalls: Set<String> = ["getenv", "setenv", "unsetenv", "putenv"]

/// The C library's calls that start a program or another process.
private let programCalls: Set<String> = [
  "posix_spawn", "posix_spawnp", "system", "popen", "fork", "vfork", "execl", "execlp", "execle",
  "execv", "execvp", "execve", "execvpe", "fexecve",
]

/// Foundation's type that runs a program, by its name on each platform.
private let programTypes: Set<String> = ["Process", "NSTask"]

/// The one file of HTTP that reads a request's body.
private let bodiesFile = "Bodies.swift"

/// The one file of HTTP that reads a caller's JSON.
private let callersFile = "Callers.swift"

/// Where a source of the server names JSONDecoder, as a type or in an expression, by its target and file and the function
/// it stands in: how many times, and why Foundation's decoder does not end the process there (server/SPEC.md section 7,
/// hazard 19). What a caller sent is read by readCallersJSON or by OneRPC itself, and is none of these.
// lookup: a place's by its name, sorted where all are read
public let decodersMayStand: [String: (times: Int, why: String)] = [
  "Reports/MetricKit.swift decoded": (
    1,
    "each number is a WholeNumber, a loop goes down the frames, which nest deeper than OneRPCWire.read takes, and ingest "
      + "cut the payload's runs of combining marks"
  ),
  "Reports/Report.swift read": (
    2, "ingest wrote the body by OneRPCWire.json, from values it had read"
  ),
  "Retrace/Mapping.swift r8Header": (
    1, "each number of a header is a WholeNumber, and its types nest a few levels"
  ),
  "Store/Records.swift decoded": (
    1, "Store wrote the column by OneRPCWire.json, from values it had read"
  ),
]

/// The targets that read what the tests' own server and tools wrote, and are no part of the server.
private let decodeForTheTests: Set<String> = [Role.acceptanceFixtures, Role.harness]

/// What reaches the network with no import the import check refuses: Foundation's own client on macOS, and the C
/// library's sockets.
private let networkTypes: Set<String> = ["URLSession"]
private let networkCalls: Set<String> = ["socket", "getaddrinfo"]

/// The types a `.now` of reads the clock.
private let clockTypes: Set<String> = [
  "Date", "ContinuousClock", "SuspendingClock", "DispatchTime", "DispatchWallTime",
]

private final class Checker: SyntaxVisitor {
  let file: SourceFile
  let manifestPath: String
  let declared: Set<String>
  let known: Set<String>
  let converter: SourceLocationConverter
  var findings: [Finding] = []
  var markedHolders: Set<SyntaxIdentifier> = []
  /// The names of a request: the parameters of that type so far in the file, and the name they mostly have.
  var requestNames: Set<String> = ["request"]
  /// The names bound to a FileManager enumerator so far in the file.
  var enumeratorNames: Set<String> = []

  init(file: SourceFile, manifest: Manifest, manifestPath: String, tree: SourceFileSyntax) {
    self.file = file
    self.manifestPath = manifestPath
    declared = Set(manifest.target(named: file.target)?.dependencies.map(\.name) ?? [])
    known = Set(
      manifest.targets.map(\.name) + manifest.targets.flatMap { $0.dependencies.map(\.name) })
    converter = SourceLocationConverter(fileName: file.path, tree: tree)
    super.init(viewMode: .all)
  }

  var isSource: Bool { !file.isTest }
  var isDecision: Bool { isSource && Role.decisionTargets.contains(file.target) }
  /// swift-log is the libraries' (Hummingbird's, NIO's): Journal writes their records, HTTP hands Hummingbird its
  /// Logger, and the executable's entry bootstraps it; TracedServer is a user's server, which logs through it; the
  /// servers' SDK is a handler of its records, in a user's server; the server's own lines are journal(_:)'s typed events.
  var mayLog: Bool {
    file.isTest || [Role.http, Role.tracedServer, Role.serversSDK, "Journal"].contains(file.target)
      || (file.target == "vigil" && file.path.hasSuffix("/Main.swift"))
  }
  var loggingWords: String {
    "\(file.target) logs through swift-log: write a typed Encodable event with journal(_:), the one way the "
      + "server's own code writes a line"
  }

  func refuse(_ node: some SyntaxProtocol, _ message: String) {
    let location = node.startLocation(converter: converter)
    findings.append(
      Finding(place: "\(file.path):\(location.line):\(location.column)", message: message))
  }

  override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
    guard let module = node.path.first?.name.text else { return .skipChildren }
    let isExported = node.attributes.contains {
      $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "_exported"
    }
    if isExported {
      refuse(
        node,
        "@_exported hands \(module) to every target that imports \(file.target), past the import check: "
          + "import it plainly")
    }
    if module == "Logging", !mayLog {
      refuse(node, loggingWords)
    }
    if module == "FoundationNetworking" {
      refuse(
        node,
        "FoundationNetworking is refused in every server target: send outbound HTTP with the Outbound "
          + "target's send(_:)")
    } else if file.target == Role.tracedServer, module != file.target,
      known.contains(module) || Library(module: module) != nil,
      !Role.tracedServerMayTake.contains(module)
    {
      refuse(node, "TracedServer imports \(module): \(Role.tracedServerTakesNoOther)")
    } else if let library = Library(module: module), !library.mayBeTaken(by: file.target) {
      refuse(
        node,
        "\(file.target) imports \(module): \(library.refusal)")
    } else if known.contains(module), !declared.contains(module), module != file.target {
      refuse(
        node,
        "\(file.target) imports \(module) without depending on it: add \"\(module)\" to \(file.target)'s "
          + "dependencies in \(manifestPath), or remove the import")
    }
    return .skipChildren
  }

  override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
    refuseObjectiveCName(node.name, of: node)
    return .visitChildren
  }

  override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
    refuseObjectiveCName(node.name, of: node)
    return .visitChildren
  }

  override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
    refuseObjectiveCName(node.name, of: node)
    return .visitChildren
  }

  override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
    refuseObjectiveCName(node.name, of: node)
    return .visitChildren
  }

  override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
    refuseObjectiveCName(node.name, of: node)
    return .visitChildren
  }

  override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
    refuseObjectiveCName(node.name, of: node)
    return .visitChildren
  }

  /// A top-level type only, inside `#if` clauses or not: a nested one is named through its parent and meets no runtime
  /// type.
  func refuseObjectiveCName(_ name: TokenSyntax, of node: some SyntaxProtocol) {
    guard isTopLevel(node) else { return }
    if objectiveCRuntimeTypes.contains(name.text) {
      refuse(
        name,
        "\(name.text) is a type of the Objective-C runtime, which Foundation brings in on macOS: a top-level "
          + "\(name.text) builds on Linux and is ambiguous there, so name the type for its role")
    } else if let prefix = applePrefixes.first(where: { name.text.hasPrefix($0) }) {
      refuse(
        name,
        "\(name.text) starts with \(prefix), a prefix of Apple's, under which Foundation declares types on macOS: "
          + "a top-level \(name.text) may build on Linux and be ambiguous there, so name the type for its role"
      )
    }
  }

  /// Whether `node` is a statement of the file, or of an `#if` clause that is one, at any depth of `#if`s.
  func isTopLevel(_ node: some SyntaxProtocol) -> Bool {
    var parent = node.parent
    while let current = parent {
      if current.is(SourceFileSyntax.self) {
        return true
      }
      let isAStatementOrAnIf =
        current.is(CodeBlockItemSyntax.self) || current.is(CodeBlockItemListSyntax.self)
        || current.is(IfConfigClauseSyntax.self) || current.is(IfConfigClauseListSyntax.self)
        || current.is(IfConfigDeclSyntax.self)
      guard isAStatementOrAnIf else { return false }
      parent = current.parent
    }
    return false
  }

  override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
    refuseType(named: node.baseName.text, at: node)
    return .visitChildren
  }

  override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
    refuseType(named: node.name.text, at: node)
    return .visitChildren
  }

  override func visit(_ node: MemberTypeSyntax) -> SyntaxVisitorContinueKind {
    refuseType(named: node.name.text, at: node)
    return .visitChildren
  }

  /// A Dictionary type in any spelling, and a clock type in a decision.
  func refuseType(named name: String, at node: some SyntaxProtocol) {
    if isSource, name == "Dictionary" {
      refuseUnordered(node)
    }
    if isSource, name == "Set", !isSortedAtOnce(node) {
      refuseUnordered(node, kind: "Set")
    }
    if isDecision, name == "ContinuousClock" || name == "SuspendingClock" {
      refuseClock(node, name)
    }
    if programTypes.contains(name) {
      refuseProgram(node, name)
    }
    if isDecision, networkTypes.contains(name) {
      refuseNetwork(node, name)
    }
  }

  override func visit(_ node: DictionaryTypeSyntax) -> SyntaxVisitorContinueKind {
    if isSource { refuseUnordered(node) }
    return .visitChildren
  }

  // an empty `[:]` takes the type its context declares, which is checked there, but for `reduce(into:)`'s, inferred
  override func visit(_ node: DictionaryExprSyntax) -> SyntaxVisitorContinueKind {
    let isFilled = node.content.is(DictionaryElementListSyntax.self)
    let isInto = node.parent?.as(LabeledExprSyntax.self)?.label?.text == "into"
    if isSource, isFilled || isInto { refuseUnordered(node) }
    return .visitChildren
  }

  override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
    let name = node.declName.baseName.text
    if isSource, !isEntry, name == "environment",
      node.base?.trimmedDescription.hasSuffix("processInfo") == true
    {
      refuseEnvironment(node, "ProcessInfo.processInfo.environment")
    }
    refuseANamesBudget(node)
    if node.base == nil {
      return .visitChildren
    }
    let base = node.base?.trimmedDescription ?? ""
    let isARequestsBody =
      name == "body" && (requestNames.contains(base) || base.hasSuffix(".request"))
    // Hummingbird's own reads of a request's body: `collectBody(upTo:)`, and `decode(as:context:)`, which no decoder has
    let isHummingbirdsRead =
      name == "collectBody"
      || (name == "decode"
        && node.parent?.as(FunctionCallExprSyntax.self)?.arguments.compactMap(\.label?.text)
          == ["as", "context"])
    if isSource, file.target == Role.http,
      isARequestsBody || name == "collect" || isHummingbirdsRead,
      !file.path.hasSuffix("/\(bodiesFile)")
    {
      refuse(
        node,
        "\(node.trimmedDescription) reads a request's body beside \(bodiesFile), whose one reader bounds its bytes, its "
          + "time and the room it takes, and tells one cut off from a whole one: take it by "
          + "withBody(of:upTo:owner:pastLimit:_:), or, a body that goes to the disk as it comes, by bodies.read(_:upTo:_:) "
          + "within wordingItsEnd(pastLimit:_:)")
    }
    if isSource, file.target == Role.http, name == "read",
      node.base.flatMap(typeName) == "OneRPCWire",
      !file.path.hasSuffix("/\(callersFile)")
    {
      refuse(
        node,
        "OneRPCWire.read counts no combining marks in a value, one hash of which takes the square of their number: write "
          + "try \(howToReadABody), of \(callersFile), which cuts them first")
    }
    refuseType(named: name, at: node)
    if isDecision {
      let base = node.base.flatMap(typeName)
      let isClockNow = name == "now" && base.map(clockTypes.contains) ?? false
      let isClockSince = name == "timeIntervalSinceReferenceDate" && base == "Date"
      if isClockNow || isClockSince || name == "systemUptime" {
        refuseClock(node, ".\(name)")
      }
    }
    return .visitChildren
  }

  // `.now` with no base is a clock's unless it is a case matched in a pattern
  override func visitPost(_ node: MemberAccessExprSyntax) {
    let isCalled = node.parent?.as(FunctionCallExprSyntax.self)?.calledExpression.id == node.id
    if isDecision, node.base == nil, node.declName.baseName.text == "now",
      isCalled || !isMatched(node)
    {
      refuseClock(node, ".now")
    }
  }

  override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
    if node.type.trimmedDescription == "Request" {
      requestNames.insert((node.secondName ?? node.firstName).text)
    }
    return .visitChildren
  }

  override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
    if let value = node.initializer?.value, isEnumerator(value),
      let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text
    {
      enumeratorNames.insert(name)
    }
    return .visitChildren
  }

  override func visit(_ node: OptionalBindingConditionSyntax) -> SyntaxVisitorContinueKind {
    if let value = node.initializer?.value, isEnumerator(value),
      let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text
    {
      enumeratorNames.insert(name)
    }
    return .visitChildren
  }

  override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
    refuseUnbudgeted(node, body: node.body)
    if isEnumerator(node.sequence) {
      refuse(
        node.sequence,
        "a for-in over a FileManager enumerator builds on Linux and is refused by macOS's Foundation in async "
          + "code: iterate its .allObjects")
    }
    return .visitChildren
  }

  override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind {
    refuseUnbudgeted(node, body: node.body)
    return .visitChildren
  }

  override func visit(_ node: RepeatStmtSyntax) -> SyntaxVisitorContinueKind {
    refuseUnbudgeted(node, body: node.body)
    return .visitChildren
  }

  /// A loop of a reader whose turns do not each draw a step from its budget, and that does not say why its bound
  /// needs none; or one that says so and draws too, whose marker would hide a later loss of the draw.
  func refuseUnbudgeted(_ loop: some StmtSyntaxProtocol, body: CodeBlockSyntax) {
    guard isSource, Role.budgetedReaders.contains(file.target) else { return }
    let holder = loop.parent?.as(LabeledStmtSyntax.self).map(Syntax.init) ?? Syntax(loop)
    let isMarked = holder.leadingTrivia.contains(where: isBoundedMarker)
    let forIn = loop.as(ForStmtSyntax.self)
    let filters = forIn.map { $0.whereClause != nil || $0.caseKeyword != nil } ?? false
    let draws = !filters && opensWithADraw(body)
    if isMarked && draws {
      refuse(
        loop,
        "this loop draws from its budget each turn, so `\(boundedMarker)` is not needed: remove it, so that a "
          + "later loss of the draw is refused")
    } else if !isMarked && !draws {
      refuse(
        loop,
        "\(file.target) reads input from outside, and each turn of its for, while and repeat loops draws a step "
          + "from the reader's WorkBudget: open the loop's body with `try budget.step()` (DebugInfo's and "
          + "Tombstone's `try budget.draw()`), the budget being a local or parameter named `budget`"
          + (filters
            ? "; a for-in with a where clause or a case pattern skips the body on some turns, so filter with a "
              + "guard after the draw"
            : "")
          + ", or put `\(boundedMarker)<why its bound is a constant or already drawn>` on the line before it"
      )
    }
  }

  /// The body's first statement is `try budget.step(…)` or `try budget.draw(…)` of steps: plain `try`, so a spent
  /// budget stops the loop.
  func opensWithADraw(_ body: CodeBlockSyntax) -> Bool {
    guard let first = body.statements.first?.item.as(ExprSyntax.self),
      let attempt = first.as(TryExprSyntax.self), attempt.questionOrExclamationMark == nil,
      let call = attempt.expression.as(FunctionCallExprSyntax.self),
      let member = call.calledExpression.as(MemberAccessExprSyntax.self),
      member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "budget"
    else { return false }
    // a draw of a literal 0 spends nothing
    if call.arguments.first?.expression.as(IntegerLiteralExprSyntax.self)?.literal.text == "0" {
      return false
    }
    switch member.declName.baseName.text {
    case "step": return true
    case "draw": return call.arguments.first?.label?.text != "bytes"
    default: return false
    }
  }

  /// In a reader or a demangler: a budget it makes for itself rather than takes from its caller.
  func refuseOwnBudget(_ node: FunctionCallExprSyntax) {
    let takes = Role.budgetedReaders.union(Role.demanglers).subtracting(Role.budgetGivers)
    guard isSource, takes.contains(file.target) else { return }
    let type = constructedType(node)
    let label = node.arguments.first?.label?.text
    // the type of a `.init(…)` is said elsewhere: by a parameter, a result or a variable's declaration
    let isInferred = type == nil && node.calledExpression.trimmedDescription == ".init"
    if type == "WorkBudget" || (isInferred && label.map(Role.budgetLabels.contains) == true) {
      refuse(
        node,
        "\(file.target) takes its WorkBudget from its caller, whose entry sizes it by the input: take a "
          + "`budget: inout WorkBudget` parameter")
    }
  }

  /// In Budget: an initializer of WorkBudget whose first label `refuseOwnBudget` does not know.
  override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
    guard isSource, file.target == Role.budget else { return .visitChildren }
    let type = node.parent?.parent?.parent?.parent
    let isBudgets =
      type?.as(StructDeclSyntax.self)?.name.text == "WorkBudget"
      || type?.as(ExtensionDeclSyntax.self).flatMap { typeName($0.extendedType) } == "WorkBudget"
    guard isBudgets else { return .visitChildren }
    guard let label = node.signature.parameterClause.parameters.first?.firstName.text, label != "_"
    else {
      refuse(
        node,
        "a reader that makes a budget by a `.init(…)` with no first label would not be refused, as nothing tells it from "
          + "another type's: give the initializer's first parameter a label")
      return .visitChildren
    }
    if !Role.budgetLabels.contains(label) {
      refuse(
        node,
        "a reader that makes a budget by `.init(\(label): …)` would not be refused: add \"\(label)\" to "
          + "Role.budgetLabels in checks/Sources/GateChecks/Roles.swift")
    }
    return .visitChildren
  }

  /// In a reader or a demangler: a name's budget taken by itself, whose steps no one's budget is drawn for.
  func refuseANamesBudget(_ node: MemberAccessExprSyntax) {
    guard isSource, node.declName.baseName.text == "ofAName" else { return }
    if Role.demanglers.contains(file.target) {
      refuse(
        node,
        "\(file.target) takes a name's WorkBudget from its caller: take a `budget: inout WorkBudget` parameter"
      )
    } else if Role.budgetedReaders.contains(file.target) {
      refuse(
        node,
        "a budget from `ofAName` is drawn from no other, so a file of many costly names is bounded by none: read the "
          + "name in `try budget.readingAName { own in … }`, which draws its steps from the caller's `budget`"
      )
    }
  }

  /// In a budgeted reader: a closure that iterates input as a loop does, unless its statement says why its bound needs
  /// no draw.
  func refuseUnbudgetedCall(_ node: FunctionCallExprSyntax, called: String?) {
    guard isSource, Role.budgetedReaders.contains(file.target) else { return }
    let isMethod = node.calledExpression.is(MemberAccessExprSyntax.self)
    let iterates =
      (isMethod && (called == "forEach" || called == "reduce"))
      || (!isMethod && called == "sequence")
    if iterates, let called, !statementOf(node).leadingTrivia.contains(where: isBoundedMarker) {
      refuse(
        node,
        "\(called) iterates input without drawing from the reader's WorkBudget: write a for loop that opens with "
          + "`try budget.step()`, or put `\(boundedMarker)<why its bound is a constant or already drawn>` on the "
          + "line before its statement")
    }
  }

  /// The statement or member that holds `node`, whose leading trivia holds the comments before it.
  func statementOf(_ node: some SyntaxProtocol) -> Syntax {
    var current = Syntax(node)
    while let parent = current.parent {
      if parent.is(CodeBlockItemSyntax.self) || parent.is(MemberBlockItemSyntax.self) {
        return parent
      }
      current = parent
    }
    return current
  }

  /// A call of `enumerator(…)`, or a name bound to one, seen through `!`, `??` and parentheses.
  func isEnumerator(_ expression: ExprSyntax) -> Bool {
    if let sequence = expression.as(SequenceExprSyntax.self), let first = sequence.elements.first {
      return isEnumerator(first)
    }
    if let forced = expression.as(ForceUnwrapExprSyntax.self) {
      return isEnumerator(forced.expression)
    }
    if let tuple = expression.as(TupleExprSyntax.self), tuple.elements.count == 1,
      let only = tuple.elements.first
    {
      return isEnumerator(only.expression)
    }
    if let reference = expression.as(DeclReferenceExprSyntax.self) {
      return enumeratorNames.contains(reference.baseName.text)
    }
    guard let call = expression.as(FunctionCallExprSyntax.self) else { return false }
    let called =
      call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
      ?? call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
    return called == "enumerator"
  }

  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    let called =
      node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
      ?? node.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
    // a test holds a writer on purpose
    if isSource, let blocking = blockingCall(node), isInsideAWrite(node) {
      refuse(
        node,
        "\(blocking) blocks the thread inside a write transaction, holding the writer: wait before "
          + "store.write or after it")
    }
    if isSource, called == "SQL" || called == "init", node.arguments.first?.label?.text == "trusted"
    {
      refuse(
        node,
        "SQL(trusted:) takes a text built at run time as a statement: write the statement as a SQL literal, each "
          + "value in it as \\(value) and a part kept apart as \\(sql: part)")
    }
    refuseUnbudgetedCall(node, called: called)
    refuseOwnBudget(node)
    let isFree = node.calledExpression.is(DeclReferenceExprSyntax.self)
    if isDecision, let clock = cName(node.calledExpression), cClockCalls.contains(clock) {
      refuseClock(node, "\(clock)(…)")
    }
    if isFree, let called, programCalls.contains(called), file.target != Role.harness {
      refuseProgram(node, "\(called)(…)")
    }
    if isDecision, isFree, let called, networkCalls.contains(called) {
      refuseNetwork(node, "\(called)(…)")
    }
    if isSource, !isEntry, isFree, let called, environmentCalls.contains(called) {
      refuseEnvironment(node, "\(called)(…)")
    }
    guard let type = constructedType(node) else { return .visitChildren }
    let firstLabel = node.arguments.first?.label?.text
    if isDecision, type == "Date", firstLabel == nil || firstLabel == "timeIntervalSinceNow",
      node.trailingClosure == nil
    {
      refuseClock(node, "Date(\(firstLabel.map { "\($0):" } ?? ""))")
    }
    if type == "Logger", !mayLog {
      refuse(node, loggingWords)
    }
    return .visitChildren
  }

  override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
    if isSource, token.identifier?.name == "JSONEncoder" {
      refuse(
        token,
        "JSONEncoder is named by OneRPC's generated files alone: write try OneRPCWire.json(of: value, nameOfTheWhole: "
          + "\"the catalog\"), whose keys are sorted and whose / is bare")
    }
    return .visitChildren
  }

  // Swift 6.4.3 gives a closure in a macro's argument, written inside a closure, the mangled name of the next closure
  // of that closure's body and emits the first alone: the second runs the first's code (seen: a filter answered
  // another filter's rows). A function's body was not seen to do it.
  override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind {
    if node.arguments.contains(where: { holdsAClosure(Syntax($0.expression)) }),
      isInsideAClosure(node)
    {
      refuse(
        node,
        "#\(node.macroName.text)'s argument holds a closure inside a closure, which Swift 6.4.3 compiles under "
          + "the next closure's name, running one's code for both: bind the value to a let before "
          + "#\(node.macroName.text) and pass the name")
    }
    return .visitChildren
  }

  func holdsAClosure(_ node: Syntax) -> Bool {
    node.is(ClosureExprSyntax.self)
      || node.children(viewMode: .sourceAccurate).contains { holdsAClosure($0) }
  }

  /// Whether `node` is in a closure's body rather than a function's.
  func isInsideAClosure(_ node: some SyntaxProtocol) -> Bool {
    var parent = node.parent
    while let current = parent {
      if current.is(ClosureExprSyntax.self) {
        return true
      }
      if current.is(FunctionDeclSyntax.self) || current.is(InitializerDeclSyntax.self)
        || current.is(AccessorDeclSyntax.self)
      {
        return false
      }
      parent = current.parent
    }
    return false
  }

  /// `T` for `T(…)`, `Module.T(…)`, `T.init(…)`, and `.init(…)` as the value of a binding declared `T`.
  func constructedType(_ node: FunctionCallExprSyntax) -> String? {
    if let reference = node.calledExpression.as(DeclReferenceExprSyntax.self) {
      return reference.baseName.text
    }
    guard let member = node.calledExpression.as(MemberAccessExprSyntax.self) else { return nil }
    guard member.declName.baseName.tokenKind == .keyword(.`init`) else {
      return member.base == nil ? nil : member.declName.baseName.text
    }
    if let base = member.base {
      return typeName(base)
    }
    let binding = node.parent?.as(InitializerClauseSyntax.self)?.parent?.as(
      PatternBindingSyntax.self)
    return binding?.typeAnnotation.flatMap { typeName($0.type) }
  }

  /// The last name of a type written as an expression (`Date`, `Foundation.Date`) or as a type.
  func typeName(_ syntax: some SyntaxProtocol) -> String? {
    if let reference = syntax.as(DeclReferenceExprSyntax.self) {
      return reference.baseName.text
    }
    if let member = syntax.as(MemberAccessExprSyntax.self) {
      return member.declName.baseName.text
    }
    if let call = syntax.as(FunctionCallExprSyntax.self) {
      return typeName(call.calledExpression)
    }
    if let type = syntax.as(IdentifierTypeSyntax.self) {
      return type.name.text
    }
    if let type = syntax.as(MemberTypeSyntax.self) {
      return type.name.text
    }
    return nil
  }

  /// A `Set(…)` whose value is sorted where it is made, itself or through `Array(…)`: its order never shows.
  func isSortedAtOnce(_ node: some SyntaxProtocol) -> Bool {
    var call = node.parent?.as(FunctionCallExprSyntax.self)
    if call == nil, let specialized = node.parent?.as(GenericSpecializationExprSyntax.self) {
      call = specialized.parent?.as(FunctionCallExprSyntax.self)
    }
    guard var value = call.map(ExprSyntax.init) else { return false }
    while true {
      if let member = value.parent?.as(MemberAccessExprSyntax.self) {
        return member.declName.baseName.text == "sorted"
      }
      guard let argument = value.parent?.as(LabeledExprSyntax.self),
        let wrapping = argument.parent?.parent?.as(FunctionCallExprSyntax.self),
        typeName(wrapping.calledExpression) == "Array"
      else { return false }
      value = ExprSyntax(wrapping)
    }
  }

  /// In a closure passed to a call named `write`, a transaction's body, or in what runs only inside one: a function
  /// handed a `WriteTx`, and a member of `WriteTx` itself, declared in it or in an extension of it.
  func isInsideAWrite(_ node: some SyntaxProtocol) -> Bool {
    var parent = node.parent
    while let current = parent {
      if let function = current.as(FunctionDeclSyntax.self),
        function.signature.parameterClause.parameters.contains(where: {
          $0.type.trimmedDescription.hasSuffix("WriteTx")
        })
      {
        return true
      }
      if current.as(StructDeclSyntax.self)?.name.text == "WriteTx"
        || current.as(ExtensionDeclSyntax.self)?.extendedType.trimmedDescription.hasSuffix(
          "WriteTx") == true
      {
        return true
      }
      if current.is(ClosureExprSyntax.self) {
        var holder = current.parent
        if holder?.is(LabeledExprSyntax.self) == true {
          holder = holder?.parent?.parent
        }
        if let call = holder?.as(FunctionCallExprSyntax.self) {
          let name =
            call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
            ?? call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
          if name == "write" { return true }
        }
      }
      parent = current.parent
    }
    return false
  }

  /// An executable's entry file, the one place the environment is read.
  var isEntry: Bool {
    file.path.hasSuffix("/Main.swift") || file.path.hasSuffix("/main.swift")
  }

  func refuseEnvironment(_ node: some SyntaxProtocol, _ read: String) {
    refuse(
      node,
      "\(file.target) reads the environment with \(read): read it at the executable's entry (Main.swift) and "
        + "pass the value down")
  }

  func refuseClock(_ node: some SyntaxProtocol, _ read: String) {
    refuse(
      node,
      "\(file.target) is a decision target and reads no clock: take `now: Timestamp` as a parameter instead of "
        + read)
  }

  func refuseNetwork(_ node: some SyntaxProtocol, _ call: String) {
    refuse(
      node,
      "\(file.target) is a decision target and calls no service: take what \(call) would fetch as a value from "
        + "the caller, whose side sends outbound HTTP with the Outbound target's send(_:)")
  }

  func refuseProgram(_ node: some SyntaxProtocol, _ run: String) {
    guard isDecision else {
      refuse(
        node,
        "\(file.target) runs a program with \(run): only \(Role.harness) runs one, by posix_spawn, since "
          + "Foundation's Process reads past readdir's buffer among the tests' open descriptors on Linux (a signal "
          + "11); a test calls \(Role.harness)'s run(_:_:environment:in:), and the server runs no program"
      )
      return
    }
    refuse(
      node,
      "\(file.target) is a decision target and runs no program: do the work in \(file.target)'s own Swift "
        + "instead of \(run), since symbolication and every other decision is vigil's own code in its "
        + "process")
  }

  /// Once per holder: a declaration such as `var counts: [K: V] = [:]` is one finding.
  func refuseUnordered(_ node: some SyntaxProtocol, kind: String = "Dictionary") {
    let holder = self.holder(of: node)
    guard markedHolders.insert(holder.id).inserted else { return }
    if holder.leadingTrivia.contains(where: isLookupMarker) { return }
    refuse(
      node,
      "a \(kind)'s order is seeded per process: use "
        + (kind == "Set"
          ? "an array sorted by a named key, sort the Set where it is made (Set(x).sorted())"
          : "OrderedDictionary or an array sorted by a named key")
        + ", or, for a lookup whose order never reaches output, put `\(lookupMarker)<why>` on the line before "
        + "its declaration")
  }

  /// The nearest declaration, or statement other than a body's only one, around the node.
  func holder(of node: some SyntaxProtocol) -> Syntax {
    var current = Syntax(node)
    while let parent = current.parent {
      if current.is(DeclSyntax.self) {
        return current
      }
      if current.is(CodeBlockItemSyntax.self), let list = parent.as(CodeBlockItemListSyntax.self),
        list.count > 1
      {
        return current
      }
      current = parent
    }
    return current
  }
}

private func isBoundedMarker(_ piece: TriviaPiece) -> Bool {
  guard case .lineComment(let text) = piece, text.hasPrefix(boundedMarker) else { return false }
  return !text.dropFirst(boundedMarker.count).allSatisfy(\.isWhitespace)
}

private func isLookupMarker(_ piece: TriviaPiece) -> Bool {
  guard case .lineComment(let text) = piece, text.hasPrefix(lookupMarker) else { return false }
  return !text.dropFirst(lookupMarker.count).allSatisfy(\.isWhitespace)
}
