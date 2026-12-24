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
  if !android.contains("vigil.start") || android != ios {
    let androidOnly = android.filter { !ios.contains($0) }
    let iosOnly = ios.filter { !android.contains($0) }
    findings.append(
      Finding(
        place: "sdk",
        message:
          "Android's SDK alone offers \(androidOnly) and iOS's alone \(iosOnly), of \(android.count) and "
          + "\(ios.count) names, want the same names on both, vigil.start among them: give the other SDK "
          + "each name, or keep it from an app (Kotlin's internal or private; no public in Swift)"))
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
private let serverSDKDeclarations = [
  "Vigil", "Vigil.run", "Vigil.stopTimeout", "Vigil.tracer", "Vigil.logHandler",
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
  "Vigil: Sendable",
  "Vigil.Configuration: Sendable", "Vigil.Configuration: CustomStringConvertible",
  "Vigil.Configuration: CustomDebugStringConvertible", "Vigil.Configuration: CustomReflectable",
  "Vigil.Configuration.Environment: Sendable",
  "SetUpRefusal: Error", "SetUpRefusal: Equatable", "SetUpRefusal: CustomStringConvertible",
  "SetUpRefusal.Setting: Sendable",
]

/// A server's code calls swift-log and swift-distributed-tracing, and names no span or handler of the SDK's: whatever else
/// is public, a type, a member or what an extension adds to another package's type, is one more name a server may come to
/// hold, which no later version could change. A conformance is read where a type of the set-up or an extension of one says
/// it, whether or not the protocol is public: what an extension says of another package's type is not.
func serverSDKSurface(_ files: [RepositoryFile]) -> [Finding] {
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
  // each name with every place that shows it, in the order of the files
  var shown: [(name: String, places: [(path: String, line: Int)])] = []
  for file in sources {
    let read = swiftDeclarations(file.text)
    let conformances = read.conformances.map {
      // an extension may name the type with its module
      (type: String($0.type.trimmingPrefix("VigilServer.")), name: $0.name, line: $0.line)
    }.filter { serverSDKDeclarations.contains($0.type) }
      .map { (name: "\($0.type): \($0.name)", line: $0.line) }
    for (name, line) in read.names + conformances {
      if let known = shown.firstIndex(where: { $0.name == name }) {
        shown[known].places.append((file.path, line))
      } else {
        shown.append((name, [(file.path, line)]))
      }
    }
  }
  var missing = serverSDKDeclarations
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
          + ", or add it to \(list) where a server sets vigil up by it"))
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

/// What the Swift SDK declares so that an app's queue has the limits `Limits.app` names, a batch's of them
/// VigilWire's: the SDK's tests give limits of their own, so none fails when an app's batch is held to another number.
private let swiftBatchLimits = [
  (
    file: "LogQueue.swift", type: ["LogQueue", "Limits"], name: "app",
    argument: "batch: batchLimitBytes"
  ),
  (
    file: "LogQueue.swift", type: ["LogQueue"], name: "init", argument: "limits: Limits = .app"
  ),
  (
    file: "Recorder.swift", type: ["Recorder"], name: "init",
    argument: "limits: LogQueue.Limits = .app"
  ),
]

/// An SDK seals no batch past ingest's limit, or every such batch is refused and its lines are lost: the Swift SDK holds
/// one to VigilWire's own constant, and the Android SDK's number is compared with it (`sharedValues`). Each is read of the
/// declaration, in whichever file of the SDK, so a comment that says it stands for none; and no call gives `limits:` but
/// `limits: limits` in the types whose own default is held here. Not read are a declaration inside `#if` and a local value
/// that is given the name `limits` there.
func swiftLimits(_ files: [RepositoryFile]) -> [Finding] {
  let sources = files.filter { $0.path.hasPrefix(swiftSDKFolder) && $0.fileExtension == ".swift" }
  var findings: [Finding] = []
  for (file, type, name, argument) in swiftBatchLimits {
    let label = String(argument.prefix { $0 != ":" })
    func said(_ given: String) -> String {
      "declares \((type + [name]).joined(separator: ".")) with \(given), want `\(argument)`: hold an app's batches to "
        + "VigilWire's number, which ingest refuses a batch past, or correct swiftBatchLimits in "
        + "checks/Sources/GateChecks/SDKSurface.swift if it moved"
    }
    let declared = sources.flatMap { source in
      swiftArguments(label, of: name, in: type, source.text).map { (source.path, $0.line, $0.text) }
    }
    if declared.isEmpty {
      findings.append(Finding(place: swiftSDKFolder + file, message: said("no `\(label):`")))
    }
    for (path, line, text) in declared where text != argument {
      findings.append(finding(path, line, said("`\(text)`")))
    }
  }
  return findings
    + sources.flatMap { source in
      let tree = Parser.parse(source: source.text)
      let given = GivenLimits(viewMode: .sourceAccurate)
      given.walk(tree)
      let converter = SourceLocationConverter(fileName: "", tree: tree)
      return given.arguments.map {
        finding(
          source.path, converter.location(for: $0.positionAfterSkippingLeadingTrivia).line,
          "gives a call `limits: \($0.expression.trimmedDescription)`, want no `limits:` there, as an app's batches are held "
            + "to LogQueue.Limits.app, VigilWire's number, which ingest refuses a batch past: leave it out, or, in "
            + "\(typesWithLimits.joined(separator: " and ")), pass on the initializer's own by `limits: limits`"
        )
      }
    }
}

/// The types whose initializer's `limits` is held to its default by `swiftBatchLimits`.
private let typesWithLimits = swiftBatchLimits.filter { $0.name == "init" }.map {
  $0.type.joined(separator: ".")
}

/// The arguments `limits:` of every call, but `limits: limits` in `typesWithLimits`.
private final class GivenLimits: SyntaxVisitor {
  var arguments: [LabeledExprSyntax] = []

  override func visit(_ node: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
    let around = sequence(first: Syntax(node), next: \.parent).lazy
      .compactMap { $0.asProtocol((any DeclGroupSyntax).self) }.first
    let type =
      around?.as(ExtensionDeclSyntax.self)?.extendedType.trimmedDescription
      ?? around?.asProtocol((any NamedDeclSyntax).self)?.name.text ?? ""
    if node.label?.text == "limits",
      node.expression.trimmedDescription != "limits" || !typesWithLimits.contains(type)
    {
      arguments.append(node)
    }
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

/// Every declaration of `source` an app can name, by its enclosing types' names and its own, in lower case: public
/// unless it or a declaration around it says otherwise.
func kotlinSurface(_ source: String) -> [String] {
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
  var names: [String] = []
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
      names.append("\(type.name).\(property.output.2.lowercased())")
    }
  }
  for line in code.split(separator: "\n", omittingEmptySubsequences: false) {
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
        names.append(name)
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
        names.append(scopes[scopes.count - 1].member(match.output.1.lowercased()))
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
/// labels of their values, as Kotlin's enum entries and a sealed type's classes with their properties are. A module
/// imported by `@_exported`, whose every name is given on, is one by its own name. `conformances` are what each type, public
/// or not, and each extension names after its colon, as it is written there.
func swiftDeclarations(_ source: String) -> (
  names: [(name: String, line: Int)], conformances: [(type: String, name: String, line: Int)]
) {
  let tree = Parser.parse(source: source)
  let surface = SwiftSurface(viewMode: .sourceAccurate)
  surface.walk(tree)
  let converter = SourceLocationConverter(fileName: "", tree: tree)
  return (
    surface.names.map { ($0.name, converter.location(for: $0.position).line) },
    surface.conformances.map { ($0.type, $0.name, converter.location(for: $0.position).line) }
  )
}

/// What the declarations `name` of the type at the path `type` in `source` give for the argument `label`, with its line:
/// an initializer's parameter with its type and its default, a property's argument of the call that makes its value.
private func swiftArguments(
  _ label: String, of name: String, in type: [String], _ source: String
) -> [(line: Int, text: String)] {
  /// The members of the type at `path` among `declarations`, those of its extensions too.
  func members(ofTypeAt path: ArraySlice<String>, in declarations: [DeclSyntax]) -> [DeclSyntax] {
    if path.isEmpty { return declarations }
    return declarations.flatMap { declaration -> [DeclSyntax] in
      let names =
        declaration.as(ExtensionDeclSyntax.self)?.extendedType.trimmedDescription
        .split(separator: ".").map(String.init)
        ?? declaration.asProtocol((any NamedDeclSyntax).self).map { [$0.name.text] } ?? []
      guard !names.isEmpty, path.starts(with: names),
        let group = declaration.asProtocol((any DeclGroupSyntax).self)
      else { return [] }
      return members(
        ofTypeAt: path.dropFirst(names.count), in: group.memberBlock.members.map(\.decl))
    }
  }
  let tree = Parser.parse(source: source)
  let converter = SourceLocationConverter(fileName: "", tree: tree)
  func given(_ node: some SyntaxProtocol, _ value: String) -> (line: Int, text: String) {
    (converter.location(for: node.positionAfterSkippingLeadingTrivia).line, "\(label): \(value)")
  }
  let declarations = tree.statements.compactMap { $0.item.as(DeclSyntax.self) }
  return members(ofTypeAt: type[...], in: declarations).flatMap { declaration in
    if name == "init" {
      return declaration.as(InitializerDeclSyntax.self)?.signature.parameterClause.parameters
        .filter { $0.firstName.text == label }
        .map {
          given(
            $0,
            $0.type.trimmedDescription
              + ($0.defaultValue.map { " = \($0.value.trimmedDescription)" } ?? ""))
        } ?? []
    }
    return declaration.as(VariableDeclSyntax.self)?.bindings
      .filter { $0.pattern.trimmedDescription == name }
      .compactMap { $0.initializer?.value.as(FunctionCallExprSyntax.self) }
      .flatMap { $0.arguments.filter { $0.label?.text == label } }
      .map { given($0, $0.expression.trimmedDescription) } ?? []
  }
}

private final class SwiftSurface: SyntaxVisitor {
  var names: [(name: String, position: AbsolutePosition)] = []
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
    names.append(
      (
        (scopes.map(\.name) + [name]).joined(separator: "."),
        token.positionAfterSkippingLeadingTrivia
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
        if let label = value.firstName, label.tokenKind != .wildcard {
          append("\(element.name.text).\(label.text)", at: label)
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
