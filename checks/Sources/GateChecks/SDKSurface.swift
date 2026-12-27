import SwiftParser
import SwiftSyntax

/// The folders an app's build takes the SDKs' sources from.
let kotlinSDKFolder = "sdk/android/src/main/"
let swiftSDKFolder = "sdk/swift/Sources/VigilSDK/"
/// The folder a server's build takes its SDK's sources from.
let serverSDKFolder = "sdk/swift-server/Sources/VigilServer/"

/// An app on either platform calls the same things by the same names (letter case apart, as each language writes
/// them), so what is written about one SDK is true of the other: the surface is every declaration an app can name in
/// any source file of the SDK, and the severities are info, warn, error and fatal on both.
func sdkSurfaces(_ files: [RepositoryFile]) -> [Finding] {
  let kotlinFiles = files.filter {
    $0.path.hasPrefix(kotlinSDKFolder) && $0.fileExtension == ".kt"
  }
  let swiftFiles = files.filter {
    $0.path.hasPrefix(swiftSDKFolder) && $0.fileExtension == ".swift"
  }
  var findings: [Finding] = []
  if kotlinFiles.count < 2 || swiftFiles.count < 2 {
    findings.append(
      Finding(
        place: "git ls-files",
        message:
          "names \(kotlinFiles.count) Kotlin files under \(kotlinSDKFolder) and \(swiftFiles.count) "
          + "Swift files under \(swiftSDKFolder), want each SDK's sources, so the check of the SDKs' surface "
          + "reads too little: run RunGateChecks from the repository's root"))
  }
  let android = Set(kotlinFiles.flatMap { kotlinSurface($0.text) }).sorted()
  let ios = Set(swiftFiles.flatMap { swiftSurface($0.text) }).sorted()
  let androidOnly = android.filter { !ios.contains($0) }
  let iosOnly = ios.filter { !android.contains($0) }
  if !android.contains("vigil.start") || !androidOnly.isEmpty || !iosOnly.isEmpty {
    findings.append(
      Finding(
        place: "sdk",
        message:
          "Android's SDK alone offers \(androidOnly) and iOS's alone \(iosOnly), of \(android.count) and "
          + "\(ios.count) names, want the same names on both, vigil.start among them: give the other SDK each name, or "
          + "keep it from an app (Kotlin's internal or private; no public in Swift)"))
  }
  let androidSeverities = files.first { $0.path.hasSuffix("/vigil/sdk/Vigil.kt") }.map {
    kotlinSeverities($0.text)
  }
  let swiftVigil = swiftSDKFolder + "Vigil.swift"
  let iosSeverities = files.first { $0.path == swiftVigil }.map { swiftSeverities($0.text) }
  let wanted = ["info", "warn", "error", "fatal"]
  if androidSeverities != wanted || iosSeverities != wanted {
    findings.append(
      Finding(
        place: "sdk",
        message:
          "Android's severities are \(androidSeverities ?? []) (enum class Severity in Vigil.kt) and "
          + "iOS's \(iosSeverities ?? []) (enum Severity in \(swiftVigil)), want \(wanted) on both: write "
          + "the same cases in that order"))
  }
  return findings
}

/// Every declaration of the servers' SDK a server can name, all of its set-up, whose use DESIGN.md shows (A server's
/// setup), each as often as it is declared: one with other parameters is written again. Behind them, what a type of them
/// says it conforms to: `Codable` alone gives a server an `encode(to:)` that writes the configuration's key.
let serverSDKDeclarations = [
  "Vigil", "Vigil.run", "Vigil.stopTimeout", "Vigil.tracer", "Vigil.logHandler", "Vigil.database",
  "Vigil.flow", "Vigil.request", "Vigil.request", "Vigil.sendingNothing",
  "Vigil.Configuration", "Vigil.Configuration.init", "Vigil.Configuration.url",
  "Vigil.Configuration.key", "Vigil.Configuration.service", "Vigil.Configuration.version",
  "Vigil.Configuration.environment", "Vigil.Configuration.host",
  "Vigil.Configuration.Environment", "Vigil.Configuration.Environment.production",
  "Vigil.Configuration.Environment.debug",
  // the texts of it, which leave its key out
  "Vigil.Configuration.description", "Vigil.Configuration.debugDescription",
  "Vigil.Configuration.customMirror",
  "SetUpRefusal", "SetUpRefusal.notAURL", "SetUpRefusal.namesAUser",
  "SetUpRefusal.notAServersName", "SetUpRefusal.empty", "SetUpRefusal.tooLong",
  "SetUpRefusal.tooLong.bytes", "SetUpRefusal.tooLong.most", "SetUpRefusal.notAKey",
  "SetUpRefusal.description",
  "SetUpRefusal.Setting", "SetUpRefusal.Setting.key", "SetUpRefusal.Setting.version",
  "SetUpRefusal.Setting.host",
  "Flow", "Flow.Result", "Flow.Refusal", "Flow.Failure", "Flow.Part", "Flow.name", "Flow.rule",
  "FlowRule", "FlowRule.init",
  "Word", "Word.word", "Word.word", "Never.word", "NoWord", "NoWord.none", "NoWord.word",
  "Ended", "Ended.ok", "Ended.ok", "Ended.ok.detail", "Ended.ok.subject",
  "Ended.refused", "Ended.refused.detail", "Ended.refused.subject",
  "Ended.failed", "Ended.failed.detail", "Ended.failed.subject",
  "Thrown", "Thrown.refused", "Thrown.refused.detail", "Thrown.refused.subject",
  "Thrown.failed", "Thrown.failed.detail", "Thrown.failed.subject", "Followed", "Followed.init",
  "Caller", "Caller.device", "Caller.browser", "Caller.hash",
  "Vigil: Sendable", "Flow: Sendable", "FlowRule: Sendable", "Word: Sendable", "NoWord: Word",
  "Ended: Sendable",
  "Thrown: Sendable", "Followed: Sendable", "Caller: Sendable",
  "Vigil.Configuration: Sendable", "Vigil.Configuration: CustomStringConvertible",
  "Vigil.Configuration: CustomDebugStringConvertible", "Vigil.Configuration: CustomReflectable",
  "Vigil.Configuration.Environment: Sendable",
  "SetUpRefusal: Error", "SetUpRefusal: Equatable", "SetUpRefusal: CustomStringConvertible",
  "SetUpRefusal.Setting: Sendable",
]

/// A server's code calls swift-log and swift-distributed-tracing, and names no span or handler of the SDK's: whatever else
/// is public, a type, a member or what an extension adds to another package's type, is one more name a server may come to
/// hold, which no later version could change. The set-up is what `setUp` lists, as `serverSDKDeclarations` does. A conformance
/// is read where a type that the files declare public, or an extension of one, says it, whether or not the protocol is
/// public: what an extension says of another package's type is not.
func serverSDKSurface(_ files: [RepositoryFile], setUp: [String]) -> [Finding] {
  let sources = files.filter {
    $0.path.hasPrefix(serverSDKFolder) && $0.fileExtension == ".swift"
  }
  if sources.isEmpty {
    return [
      Finding(
        place: "git ls-files",
        message:
          "names no Swift file under \(serverSDKFolder), want the servers' SDK's sources, so the check of its surface reads "
          + "none: run RunGateChecks from the repository's root, or correct serverSDKFolder in "
          + "checks/Sources/GateChecks/SDKSurface.swift if they moved")
    ]
  }
  let list = "serverSDKDeclarations in checks/Sources/GateChecks/SDKSurface.swift"
  let read = sources.map { (path: $0.path, declarations: swiftDeclarations($0.text)) }
  let names = Set(read.flatMap { $0.declarations.names.map(\.name) })
  // each name with every place that shows it, in the order of the files
  var shown: [(name: String, places: [(path: String, line: Int)])] = []
  for (path, declarations) in read {
    let conformances = declarations.conformances.map {
      // an extension may name the type with its module
      (type: String($0.type.trimmingPrefix("VigilServer.")), name: $0.name, line: $0.line)
    }.filter { names.contains($0.type) }.map { (name: "\($0.type): \($0.name)", line: $0.line) }
    for (name, line) in declarations.names + conformances {
      if let known = shown.firstIndex(where: { $0.name == name }) {
        shown[known].places.append((path, line))
      } else {
        shown.append((name, [(path, line)]))
      }
    }
  }
  var missing = setUp
  var findings: [Finding] = []
  for (name, places) in shown {
    let listed = missing.count { $0 == name }
    for _ in places {
      if let one = missing.firstIndex(of: name) { missing.remove(at: one) }
    }
    if places.count <= listed { continue }
    // which of them is the set-up's is not known here
    let each = places.map { "\($0.path):\($0.line)" }.joined(separator: " and ")
    findings.append(
      finding(
        places[0].path, places[0].line,
        "shows a server \(name)"
          + (places.count == 1 ? "" : " \(places.count) times, at \(each)")
          + (listed == 0
            ? ", which is none of its set-up: "
            : ", where its set-up names \(listed): of the rest, ")
          + (name.contains(": ")
            ? "take what stands after the colon away from the type, as what a public protocol brings it is public"
            : "take `public` away (a server is given a `some Tracer` and a `some LogHandler`)")
          + ", or add it to \(list) where a server sets vigil up by it"
          + (name.contains(": ")
            ? ", or where the protocol is not public, which shows a server nothing and which this check does not tell"
            : "")))
  }
  return findings
    + missing.map {
      Finding(
        place: serverSDKFolder,
        message:
          "shows a server no \($0), which its set-up names: declare it (a declaration `public`), or take it from \(list), "
          + "and from DESIGN.md where that shows it")
    }
}

/// An SDK seals no batch past ingest's limit, or every such batch is refused and its lines are lost: the Swift SDK holds
/// one to VigilWire's own constant, and the Android SDK's number is compared with it (`sharedValues`). The SDK's tests give
/// limits of their own, so none fails when an app's batch is held to another number. A value of `BatchQueue.Limits` is made by
/// its initializer alone, so it is enough that each argument `batch:` in the SDK is that constant, wherever a value goes from
/// there. Not seen are another initializer of the type, which assigns `self.batch` itself, a `batch` that is a `var`, which
/// may have a default or be assigned later, the initializer called by its full name, `Limits.init(batch:queue:)`, and a
/// `batchLimitBytes` of the SDK's own, which would hide VigilWire's.
func swiftLimits(_ files: [RepositoryFile]) -> [Finding] {
  let wanted = "batchLimitBytes"
  let sources = files.filter { $0.path.hasPrefix(swiftSDKFolder) && $0.fileExtension == ".swift" }
  var count = 0
  var findings: [Finding] = []
  for source in sources {
    let tree = Parser.parse(source: source.text)
    let batches = BatchArguments(viewMode: .sourceAccurate)
    batches.walk(tree)
    count += batches.arguments.count
    let converter = SourceLocationConverter(fileName: "", tree: tree)
    for argument in batches.arguments where argument.expression.trimmedDescription != wanted {
      findings.append(
        finding(
          source.path, converter.location(for: argument.positionAfterSkippingLeadingTrivia).line,
          "gives `batch: \(argument.expression.trimmedDescription)`, want `batch: \(wanted)`, VigilWire's number, which "
            + "ingest refuses an app's batch past: write that, or give the argument another name where it is no batch's "
            + "limit"))
    }
  }
  guard count > 0 else {
    return [
      Finding(
        place: swiftSDKFolder,
        message:
          "gives no argument `batch:`, want `batch: \(wanted)` where the limits of an app's queue are made, so the check of "
          + "them reads none: write it, or correct swiftLimits in checks/Sources/GateChecks/SDKSurface.swift if they are "
          + "made otherwise")
    ]
  }
  return findings
}

/// The arguments `batch:` of every call.
private final class BatchArguments: SyntaxVisitor {
  var arguments: [LabeledExprSyntax] = []

  override func visit(_ node: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
    if node.label?.text == "batch" { arguments.append(node) }
    return .visitChildren
  }
}

// MARK: - Kotlin, read by its declarations' keywords

/// The braces a declaration sits in: the name its members are called by, and whether one without an access modifier
/// is an app's to call.
private struct Scope {
  var name: String
  var isOpen: Bool
  /// An `enum class`'s body, whose entries come first.
  var isEnum = false

  func member(_ name: String) -> String {
    self.name.isEmpty || name.isEmpty ? self.name + name : "\(self.name).\(name)"
  }
}

/// The names of `kotlinDeclarations`.
func kotlinSurface(_ source: String) -> [String] {
  kotlinDeclarations(source).map(\.name)
}

/// Every declaration of `source` an app can name, by its enclosing types' names and its own, in lower case, with its
/// line, that of its first modifier for a property of a constructor: public unless it or a declaration around it says
/// otherwise.
func kotlinDeclarations(_ source: String) -> [(name: String, line: Int)] {
  // a line that declares: its annotations and modifiers, then `object`, which may take no name, or a keyword and the
  // name it declares, with the type parameters before a function's name or after a class's (two levels of brackets
  // inside them), past which its constructor opens
  let declaration =
    #/
    ^[\ \t]*
    ((?:@[\w.:]+(?:\([^)]*\))?[\ \t]+|\w+(?:\(set\))?[\ \t]+)*)
    (?:(object)\b(?:[\ \t]+(\w+))?|(class|interface|fun|val|var|typealias)[\ \t]+(?:<(?:[^<>]|<(?:[^<>]|<[^<>]*>)*>)*>[\ \t]*)?([\w.]+))
    (?:[\ \t]*<(?:[^<>]|<(?:[^<>]|<[^<>]*>)*>)*>)?
    /#
  let hidden = #/\b(?:private|internal|protected)\b/#
  let setterAccess = #/\w+\(set\)/#
  let constructorProperty = #/((?:\w+\s+)*)(?:val|var)\s+(\w+)/#
  // an enum class's entry, which its body begins with: a name, then its arguments, its body, or the next entry
  let entry = #/^[\ \t]*(?:@[\w.:]+(?:\([^)]*\))?[\ \t]+)*(\w+)[\ \t]*(?:[(,;{]|$)/#
  let code = kotlinCodeOf(source)
  var names: [(name: String, line: Int)] = []
  var number = 0
  var scopes = [Scope(name: "", isOpen: true)]
  // the scope the next brace opens, once a type's declaration is read
  var body: Scope?
  // the type a line declared whose constructor may begin on the next line: `class Operation` then `internal
  // constructor(`
  var headed: Scope?
  // the depth of the enum class's body whose entries are being read
  var entriesAt: Int?
  var parens = 0
  /// The properties of `type`'s constructor, whose parenthesis opens `rest`.
  func readConstructor(of type: Scope, _ rest: Substring) {
    guard type.isOpen, let close = closingParenthesis(rest) else { return }
    for property in rest[..<close].matches(of: constructorProperty)
    where property.output.1.firstMatch(of: hidden) == nil {
      let line = number + rest[..<property.range.lowerBound].count { $0 == "\n" }
      names.append(("\(type.name).\(property.output.2.lowercased())", line))
    }
  }
  for line in code.split(separator: "\n", omittingEmptySubsequences: false) {
    number += 1
    // the type the line before declared, whose header this line may go on with
    let header = headed
    headed = nil
    var declared: Scope?
    // a line that declares a type of its own goes on with none
    if parens == 0, let type = header, line.firstMatch(of: declaration) == nil,
      let open = constructorParenthesis(code[line.startIndex...])
    {
      body = type
      readConstructor(of: type, code[open...])
    } else if parens == 0, let match = line.firstMatch(of: declaration) {
      if entriesAt == scopes.count {
        entriesAt = nil
      }
      let scope = scopes[scopes.count - 1]
      let modifiers = match.output.1.replacing(setterAccess, with: "")
      let keyword = match.output.2 ?? match.output.4 ?? ""
      let name = scope.member((match.output.3 ?? match.output.5 ?? "").lowercased())
      let isPublic = scope.isOpen && modifiers.firstMatch(of: hidden) == nil
      let isType = ["class", "interface", "object"].contains(keyword)
      if isPublic, name != scope.name {
        names.append((name, number))
      }
      if isType {
        let type = Scope(
          name: name, isOpen: isPublic,
          isEnum: keyword == "class" && modifiers.contains(/\benum\b/))
        body = type
        declared = type
        // a class's properties declared in its constructor, which may go on over the next lines
        if let open = constructorParenthesis(code[match.range.upperBound...]) {
          readConstructor(of: type, code[open...])
        }
      }
    } else if parens == 0, entriesAt == scopes.count {
      if let match = line.firstMatch(of: entry), scopes[scopes.count - 1].isOpen {
        names.append((scopes[scopes.count - 1].member(match.output.1.lowercased()), number))
      }
      // the entries end at their semicolon
      if line.contains(";") {
        entriesAt = nil
      }
    }
    for character in line {
      switch character {
      case "(": parens += 1
      case ")": parens -= 1
      case "{":
        if let opened = body, parens == 0 {
          scopes.append(opened)
          body = nil
          if opened.isEnum {
            entriesAt = scopes.count
          }
        } else {
          scopes.append(Scope(name: scopes[scopes.count - 1].name, isOpen: false))
        }
      case "}":
        if scopes.count > 1 { scopes.removeLast() }
        if let depth = entriesAt, scopes.count < depth { entriesAt = nil }
      default:
        break
      }
    }
    // a type with no body; one whose supertypes go on to the next line still opens its own, and one whose
    // constructor begins the next line is read there
    let tail = line.last { !$0.isWhitespace }
    if parens == 0, tail != ",", tail != ":" {
      if let type = declared, body != nil {
        headed = type
      }
      body = nil
    }
  }
  return names
}

/// Where the parenthesis of a constructor that begins `text` opens: after a class's name and type parameters, spaced
/// or not, or after its modifiers and `constructor` (`internal constructor(`), which may begin the line after the name.
private func constructorParenthesis(_ text: Substring) -> Substring.Index? {
  let constructor =
    #/^[\ \t]*(?:(?:(?:@[\w.:]+(?:\([^)]*\))?|\w+)[\ \t]+)*constructor[\ \t]*)?\(/#
  guard let match = text.prefixMatch(of: constructor) else { return nil }
  return text.index(before: match.range.upperBound)
}

/// Where the parenthesis that opens `text` closes.
private func closingParenthesis(_ text: Substring) -> Substring.Index? {
  var depth = 0
  for index in text.indices {
    if text[index] == "(" { depth += 1 }
    if text[index] == ")" { depth -= 1 }
    if depth == 0 { return index }
  }
  return nil
}

/// Kotlin's `source` with the text of every comment and literal as spaces, line for line, so a brace or a keyword
/// inside one is not read as code; code inside a string's `${…}` is part of it.
func kotlinCodeOf(_ source: String) -> String {
  let bytes = Array(source.utf8)
  var out = bytes
  var index = 0
  while index < bytes.count {
    guard opensALiteral(bytes, at: index) else {
      index += 1
      continue
    }
    let end = literalEnd(bytes, index)
    for blank in index..<end where out[blank] != UInt8(ascii: "\n") {
      out[blank] = UInt8(ascii: " ")
    }
    index = end
  }
  return String(decoding: out, as: UTF8.self)
}

/// Whether a string literal, a char literal or a comment opens at `index`.
private func opensALiteral(_ bytes: [UInt8], at index: Int) -> Bool {
  bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'")
    || bytes.holds("//", at: index) || bytes.holds("/*", at: index)
}

/// Where the string literal, char literal or comment that opens at `start` ends. A raw string (`\"\"\"`) has no
/// escapes, and a string's `${…}` holds code, whose own literals are read the same way.
private func literalEnd(_ bytes: [UInt8], _ start: Int) -> Int {
  if bytes.holds("//", at: start) {
    return bytes[start...].firstIndex(of: UInt8(ascii: "\n")) ?? bytes.count
  }
  if bytes.holds("/*", at: start) {
    var at = start + 2
    while at < bytes.count, !bytes.holds("*/", at: at) { at += 1 }
    return min(at + 2, bytes.count)
  }
  let isRaw = bytes.holds("\"\"\"", at: start)
  let quote = isRaw ? "\"\"\"" : String(UnicodeScalar(bytes[start]))
  var at = start + quote.utf8.count
  while at < bytes.count {
    if bytes.holds(quote, at: at) {
      return at + quote.utf8.count
    }
    if bytes.holds("${", at: at) {
      var depth = 0
      at += 1
      while at < bytes.count {
        if opensALiteral(bytes, at: at) {
          at = literalEnd(bytes, at)
          continue
        }
        switch bytes[at] {
        case UInt8(ascii: "("), UInt8(ascii: "{"): depth += 1
        case UInt8(ascii: ")"), UInt8(ascii: "}"): depth -= 1
        default: break
        }
        if depth == 0 { break }
        at += 1
      }
    } else if !isRaw, bytes[at] == UInt8(ascii: "\\") {
      at += 1
    }
    at += 1
  }
  return bytes.count
}

/// The cases of the Kotlin SDK's `enum class Severity`, in lower case.
func kotlinSeverities(_ source: String) -> [String] {
  let severity = #/(?s)\n\s+(?:public\s+)?enum class Severity\([^)]*\) \{\n(.*?)\n\s*\}/#
  guard let match = source.firstMatch(of: severity) else { return [] }
  return match.output.1.split(separator: "\n").map { line in
    line.drop { $0.isWhitespace }.prefix { $0 != "(" }.lowercased()
  }
}

// MARK: - Swift, read as Swift

/// The names of `swiftDeclarations` in lower case, as `kotlinSurface` gives Kotlin's.
func swiftSurface(_ source: String) -> [String] {
  swiftDeclarations(source).names.map { $0.name.lowercased() }
}

/// Every declaration of `source` that who takes the package can name, by its enclosing types' names and its own, with its
/// line: one that says `public` or `open`, or sits in a public extension or protocol, and a public enum's cases with the
/// names of their values, as Kotlin's enum entries and a sealed type's classes with their properties are. A module
/// imported by `@_exported`, whose every name is given on, is one by its own name. `conformances` are what each type, public
/// or not, and each extension names after its colon, as it is written there. `docs` are the doc comments of `names`, each
/// with the line it begins on.
func swiftDeclarations(_ source: String) -> (
  names: [(name: String, line: Int)], conformances: [(type: String, name: String, line: Int)],
  docs: [(name: String, text: String, line: Int)]
) {
  let tree = Parser.parse(source: source)
  let surface = SwiftSurface(viewMode: .sourceAccurate)
  surface.walk(tree)
  let converter = SourceLocationConverter(fileName: "", tree: tree)
  return (
    surface.names.map { ($0.name, converter.location(for: $0.position).line) },
    surface.conformances.map { ($0.type, $0.name, converter.location(for: $0.position).line) },
    surface.names.compactMap { name in
      name.declaration.flatMap { swiftDoc(of: $0, by: converter) }
        .map { (name.name, $0.text, $0.line) }
    }
  )
}

private final class SwiftSurface: SyntaxVisitor {
  /// `declaration` is the whole one that a name stands in, a case's for the label of its value.
  var names: [(name: String, position: AbsolutePosition, declaration: DeclSyntax?)] = []
  var conformances: [(type: String, name: String, position: AbsolutePosition)] = []
  /// The enclosing types' names, whether a member that says no access is public there, and whether the type is a
  /// public enum, whose cases are.
  var scopes: [(name: String, membersArePublic: Bool, casesArePublic: Bool)] = []

  func isPublic(_ modifiers: DeclModifierListSyntax) -> Bool {
    // `private(set) public var` is public; its setter's access is no access of its own
    let access = modifiers.filter { $0.detail == nil }.map(\.name.text)
    return access.contains { ["public", "open"].contains($0) }
      || (!access.contains { ["private", "fileprivate", "internal", "package"].contains($0) }
        && scopes.last?.membersArePublic == true)
  }

  /// Adds the member `name` of the enclosing types, which `token` declares.
  func append(_ name: String, at token: TokenSyntax) {
    var declaration = token.parent
    while let node = declaration, !node.is(DeclSyntax.self) { declaration = node.parent }
    names.append(
      (
        (scopes.map(\.name) + [name]).joined(separator: "."),
        token.positionAfterSkippingLeadingTrivia, declaration?.as(DeclSyntax.self)
      ))
  }

  func enter(
    _ name: TokenSyntax, _ modifiers: DeclModifierListSyntax,
    _ inheritance: InheritanceClauseSyntax?, membersArePublic: Bool, isEnum: Bool = false
  ) {
    let isPublic = isPublic(modifiers)
    if isPublic {
      append(name.text, at: name)
    }
    scopes.append((name.text, membersArePublic && isPublic, isEnum && isPublic))
    appendConformances(inheritance)
  }

  /// Adds what the type whose scope was just entered names after its colon.
  func appendConformances(_ inheritance: InheritanceClauseSyntax?) {
    for inherited in inheritance?.inheritedTypes ?? [] {
      conformances.append(
        (
          scopes.map(\.name).joined(separator: "."), inherited.type.trimmedDescription,
          inherited.positionAfterSkippingLeadingTrivia
        ))
    }
  }

  override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
    enter(node.name, node.modifiers, node.inheritanceClause, membersArePublic: false, isEnum: true)
    return .visitChildren
  }

  override func visit(_ node: EnumCaseDeclSyntax) -> SyntaxVisitorContinueKind {
    guard scopes.last?.casesArePublic == true else { return .skipChildren }
    for element in node.elements {
      append(element.name.text, at: element.name)
      for value in element.parameterClause?.parameters ?? [] {
        // `_ word:` gives a value without a label, and a name to what an app reads of it, as Kotlin's property has one
        let names = [value.firstName, value.secondName].compactMap { $0 }
        if let name = names.first(where: { $0.tokenKind != .wildcard }) {
          append("\(element.name.text).\(name.text)", at: name)
        }
      }
    }
    return .skipChildren
  }
  override func visitPost(_ node: EnumDeclSyntax) { scopes.removeLast() }

  override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
    enter(node.name, node.modifiers, node.inheritanceClause, membersArePublic: false)
    return .visitChildren
  }
  override func visitPost(_ node: StructDeclSyntax) { scopes.removeLast() }

  override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
    enter(node.name, node.modifiers, node.inheritanceClause, membersArePublic: false)
    return .visitChildren
  }
  override func visitPost(_ node: ClassDeclSyntax) { scopes.removeLast() }

  override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
    enter(node.name, node.modifiers, node.inheritanceClause, membersArePublic: false)
    return .visitChildren
  }
  override func visitPost(_ node: ActorDeclSyntax) { scopes.removeLast() }

  override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
    enter(node.name, node.modifiers, node.inheritanceClause, membersArePublic: true)
    return .visitChildren
  }
  override func visitPost(_ node: ProtocolDeclSyntax) { scopes.removeLast() }

  // an extension adds to its type's members and is no name of its own
  override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
    let isPublic = node.modifiers.contains { $0.name.text == "public" }
    scopes.append((node.extendedType.trimmedDescription, isPublic, false))
    appendConformances(node.inheritanceClause)
    return .visitChildren
  }
  override func visitPost(_ node: ExtensionDeclSyntax) { scopes.removeLast() }

  override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
    if isPublic(node.modifiers) { append(node.name.text, at: node.name) }
    return .skipChildren
  }

  override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
    if isPublic(node.modifiers) { append("init", at: node.initKeyword) }
    return .skipChildren
  }

  override func visit(_ node: SubscriptDeclSyntax) -> SyntaxVisitorContinueKind {
    if isPublic(node.modifiers) { append("subscript", at: node.subscriptKeyword) }
    return .skipChildren
  }

  override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
    guard isPublic(node.modifiers) else { return .skipChildren }
    for binding in node.bindings {
      for name in identifiers(in: binding.pattern) {
        append(name.text, at: name)
      }
    }
    return .skipChildren
  }

  /// The one name of `pattern`, or each of a tuple's.
  private func identifiers(in pattern: PatternSyntax) -> [TokenSyntax] {
    if let tuple = pattern.as(TuplePatternSyntax.self) {
      return tuple.elements.flatMap { identifiers(in: $0.pattern) }
    }
    return pattern.as(IdentifierPatternSyntax.self).map { [$0.identifier] } ?? []
  }

  override func visit(_ node: MacroDeclSyntax) -> SyntaxVisitorContinueKind {
    if isPublic(node.modifiers) { append(node.name.text, at: node.name) }
    return .skipChildren
  }

  override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
    let isGivenOn = node.attributes.contains {
      $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "_exported"
    }
    if isGivenOn { append(node.path.trimmedDescription, at: node.importKeyword) }
    return .skipChildren
  }

  // a public protocol's, which who conforms to it writes by name
  override func visit(_ node: AssociatedTypeDeclSyntax) -> SyntaxVisitorContinueKind {
    if isPublic(node.modifiers) { append(node.name.text, at: node.name) }
    return .skipChildren
  }

  override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
    if isPublic(node.modifiers) { append(node.name.text, at: node.name) }
    return .skipChildren
  }
}

/// The cases of VigilSDK's `Vigil.Severity`.
func swiftSeverities(_ source: String) -> [String] {
  /// The first enum named Severity among `declarations` or inside them, as Kotlin's sits inside `Vigil`.
  func severity(in declarations: [DeclSyntax]) -> EnumDeclSyntax? {
    for declaration in declarations {
      if let found = declaration.as(EnumDeclSyntax.self), found.name.text == "Severity" {
        return found
      }
      let members = declaration.asProtocol((any DeclGroupSyntax).self)?.memberBlock.members
      if let nested = severity(in: members?.map(\.decl) ?? []) {
        return nested
      }
    }
    return nil
  }
  let top = Parser.parse(source: source).statements.compactMap { $0.item.as(DeclSyntax.self) }
  return severity(in: top)?.memberBlock.members.compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }
    .flatMap { $0.elements.map(\.name.text) } ?? []
}
