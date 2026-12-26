import Foundation
import SwiftParser
import SwiftSyntax

private let runbookPath = "RUNBOOK.md"
private let settingsPath = "server/Sources/vigil/Main.swift"
private let unitPath = "deploy/vigil.service"
/// The codes a refusal answers, written as the settings' names are.
private let errorCodesPath = "server/Sources/HTTP/Errors.swift"
private let thisFile = "checks/Sources/GateChecks/Runbook.swift"

/// RUNBOOK.md's section that lists the journal's lines, under a `**level**:` line for each level.
private let catalogHeading = "## Diagnosis: the journal"

/// What RUNBOOK.md says again of the server, since whoever operates one has the runbook open and not the code: the
/// journal's lines, the settings, the address serve listens on and the unit's paths are each compared with the code.
func runbook(_ files: [RepositoryFile]) -> [Finding] {
  guard let runbook = files.first(where: { $0.path == runbookPath }) else {
    return [unread(runbookPath, "what it says of the server")]
  }
  return journalCatalog(runbook, files) + journalExamples(runbook, files)
    + journalMentions(files) + environmentNames(runbook, files) + unitValues(runbook, files)
    + owners(runbook, files)
}

private func unread(_ path: String, _ what: String) -> Finding {
  Finding(
    place: path,
    message:
      "is not among the files read, so \(what) is compared with nothing: run RunGateChecks from the repository's "
      + "root, or correct \(thisFile) if the file moved")
}

// MARK: - The journal's lines

/// One `JournalEvent` type: the `msg` words it writes, the keys it writes beside them, and its levels.
struct JournalLine: Equatable {
  var messages: [String]
  /// Each key as the line has it, `?` after one the line leaves out when it is nil.
  var keys: [String]
  /// One, or each its `level` chooses among.
  var levels: [String]
}

private let levelNames = ["error", "warning", "notice", "info"]

/// The types of `text` that are a `JournalEvent`. A type whose words, keys or level the check cannot read is a finding.
func journalLines(_ text: String, path: String) -> (lines: [JournalLine], findings: [Finding]) {
  let tree = Parser.parse(source: text)
  let visitor = EventVisitor(tree, path: path)
  visitor.walk(tree)
  return (visitor.lines, visitor.findings)
}

private final class EventVisitor: SyntaxVisitor {
  let path: String
  let converter: SourceLocationConverter
  var lines: [JournalLine] = []
  var findings: [Finding] = []

  init(_ tree: SourceFileSyntax, path: String) {
    self.path = path
    converter = SourceLocationConverter(fileName: path, tree: tree)
    super.init(viewMode: .sourceAccurate)
  }

  override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
    if conforms(node.inheritanceClause) { read(node) }
    return .visitChildren
  }

  // every event is a struct: one of another kind would be read by nothing
  override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
    refuse(node, node.inheritanceClause)
  }
  override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
    refuse(node, node.inheritanceClause)
  }
  override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
    refuse(node, node.inheritanceClause)
  }
  override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
    refuse(node, node.inheritanceClause)
  }

  private func refuse(_ node: some SyntaxProtocol, _ clause: InheritanceClauseSyntax?)
    -> SyntaxVisitorContinueKind
  {
    if conforms(clause) {
      refuse(
        node, "is a JournalEvent and no struct that says so: write `struct Name: JournalEvent`")
    }
    return .visitChildren
  }

  private func conforms(_ clause: InheritanceClauseSyntax?) -> Bool {
    clause?.inheritedTypes.contains { $0.type.trimmedDescription == "JournalEvent" } ?? false
  }

  private func refuse(_ node: some SyntaxProtocol, _ message: String) {
    findings.append(
      finding(
        path, node.startLocation(converter: converter).line,
        message + ", so that \(runbookPath)'s journal can be compared with it"))
  }

  private func read(_ node: StructDeclSyntax) {
    let name = node.name.text
    var properties: [(name: String, isOptional: Bool)] = []
    var messages: [String] = []
    var levels: [String] = []
    var keys: [String: String]?
    var words: [String: [String]] = [:]
    var messageType: String?
    for member in node.memberBlock.members {
      if let nested = member.decl.as(EnumDeclSyntax.self) {
        if nested.name.text == "CodingKeys" {
          keys = Dictionary(uniqueKeysWithValues: cases(of: nested))
        } else {
          words[nested.name.text] = cases(of: nested).map(\.1)
        }
      }
      if member.decl.as(FunctionDeclSyntax.self)?.name.text == "encode" {
        refuse(node, "\(name) encodes itself: give it CodingKeys and no encode(to:)")
      }
      guard let variable = member.decl.as(VariableDeclSyntax.self),
        !variable.modifiers.contains(where: { $0.name.text == "static" })
      else { continue }
      for binding in variable.bindings {
        let property = binding.pattern.trimmedDescription
        let type = binding.typeAnnotation?.type
        if property == "level" {
          let accesses = MemberNames(viewMode: .sourceAccurate)
          if let block = binding.accessorBlock { accesses.walk(block) }
          levels = levelNames.filter(accesses.names.contains)
        } else if binding.accessorBlock == nil {
          if property == "msg" {
            messageType = type?.trimmedDescription
            if let literal = binding.initializer?.value.as(StringLiteralExprSyntax.self) {
              messages = [literal.segments.description]
            }
          } else {
            properties.append((property, type?.is(OptionalTypeSyntax.self) ?? false))
          }
        }
      }
    }
    if messages.isEmpty, let messageType {
      messages = words[messageType] ?? []
    }
    guard !messages.isEmpty else {
      return refuse(
        node,
        "\(name)'s msg is neither a string literal nor of a nested enum of its words: write `var msg = \"…\"`, or "
          + "`var msg: Message` with `enum Message: String, Encodable` inside \(name)")
    }
    guard !levels.isEmpty else {
      return refuse(
        node,
        "\(name)'s level names none of \(levelNames): write `var level: JournalLevel { .info }`")
    }
    lines.append(
      JournalLine(
        messages: messages,
        // a property its CodingKeys leave out is in no line
        keys: properties.compactMap { property in
          let key = keys.map { $0[property.name] } ?? property.name
          return key.map { $0 + (property.isOptional ? "?" : "") }
        },
        levels: levels))
  }

  /// Each case of an enum of strings with its raw value, the case's own name where none is written.
  private func cases(of node: EnumDeclSyntax) -> [(String, String)] {
    node.memberBlock.members.compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }
      .flatMap(\.elements).map { element in
        let raw = element.rawValue?.value.as(StringLiteralExprSyntax.self)?.segments.description
        return (element.name.text, raw ?? element.name.text)
      }
  }
}

/// The names written after a dot.
private final class MemberNames: SyntaxVisitor {
  var names: Set<String> = []

  override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
    names.insert(node.declName.baseName.text)
    return .visitChildren
  }
}

/// The server's events, those of each file under server/Sources.
private func serverEvents(_ files: [RepositoryFile]) -> (lines: [JournalLine], findings: [Finding])
{
  var lines: [JournalLine] = []
  var findings: [Finding] = []
  for file in files
  where file.path.hasPrefix("server/Sources/") && file.fileExtension == ".swift"
    && !file.bytes.offsets(of: "JournalEvent").isEmpty
  {
    let read = journalLines(file.text, path: file.path)
    lines += read.lines
    findings += read.findings
  }
  return (lines, findings)
}

/// An entry of the catalog: a bullet that begins with a line's `msg` in backticks, and the line's keys in backticks in
/// parentheses after it.
private struct CatalogEntry {
  var line: Int
  var level: String
  var message: String
  var keys: [String]
}

private func written(_ message: String, _ keys: [String]) -> String {
  let listed = keys.map { key in
    key.hasSuffix("?") ? "`\(key.dropLast())`?" : "`\(key)`"
  }
  return "- `\(message)`" + (listed.isEmpty ? "" : " (\(listed.joined(separator: ", ")))") + ":"
}

/// Every line the server writes is in RUNBOOK.md's journal under its level with its keys, and every one listed there
/// is written: an agent on the box reads what a line means there, and greps for a key by the name it gives.
func journalCatalog(_ runbook: RepositoryFile, _ files: [RepositoryFile]) -> [Finding] {
  let events = serverEvents(files)
  var findings = events.findings
  if events.lines.isEmpty {
    return findings + [
      Finding(
        place: "server/Sources",
        message:
          "holds no struct that is a JournalEvent, so \(runbookPath)'s journal is compared with nothing: run "
          + "RunGateChecks from the repository's root, or correct \(thisFile) if the protocol's name changed"
      )
    ]
  }
  var entries: [CatalogEntry] = []
  var isInSection = false
  var level: String?
  // a bullet's keys may go on past its first line, so it is read from all of them
  let lines = numberedLines(runbook.text)
  for (index, line) in lines.enumerated() {
    if line.text.hasPrefix("## ") { isInSection = line.text == catalogHeading }
    guard isInSection else { continue }
    if let heading = line.text.firstMatch(of: #/^\*\*(\w+)\*\*/#) {
      level = String(heading.output.1)
    }
    guard line.text.hasPrefix("- ") else { continue }
    let bullet = ([line.text] + lines[(index + 1)...].map(\.text).prefix { $0.hasPrefix("  ") })
      .joined(separator: " ").replacing(#/ +/#, with: " ")
    guard
      let match = bullet.prefixMatch(
        of: #/- `([^`]+)`(?: \(((?:`\w+`\??(?:, )?)+)\))?:/#),
      let level
    else {
      findings.append(
        finding(
          runbookPath, line.number,
          "is a bullet of the journal that begins with no line's words and keys: begin it \(written("verify: failed", ["deploy", "error"])) "
            + "under its level, or write it as a paragraph"))
      continue
    }
    let keys = (match.output.2 ?? "").split(separator: ", ").map {
      String($0.unicodeScalars.filter { $0 != "`" })
    }
    entries.append(
      CatalogEntry(
        line: line.number, level: level, message: String(match.output.1), keys: keys))
  }
  var isSaid = [Bool](repeating: false, count: entries.count)
  for event in events.lines {
    for message in event.messages {
      let wanted =
        "\(written(message, event.keys)) under **\(event.levels.joined(separator: "** or **"))**"
      let said = entries.indices.filter { entries[$0].message == message && !isSaid[$0] }
      // two types write `ingest: refused`, each with keys of its own: the entry is the one whose keys are nearest
      guard
        let nearest = said.max(by: {
          shared(entries[$0].keys, event.keys) < shared(entries[$1].keys, event.keys)
        })
      else {
        findings.append(
          Finding(
            place: runbookPath,
            message:
              "does not list the journal's line `\(message)`: under `\(catalogHeading)` write \(wanted), and what it "
              + "says to whoever reads it"))
        continue
      }
      let entry = entries[nearest]
      isSaid[nearest] = true
      if Set(entry.keys) != Set(event.keys) || !event.levels.contains(entry.level) {
        findings.append(
          finding(
            runbookPath, entry.line,
            "lists \(written(entry.message, entry.keys)) under **\(entry.level)**, and the server writes \(wanted) (`?` "
              + "after a key the line may leave out): write that"))
      }
    }
  }
  for (entry, isSaid) in zip(entries, isSaid) where !isSaid {
    findings.append(
      finding(
        runbookPath, entry.line,
        "lists the journal's line `\(entry.message)`, which no JournalEvent writes: remove it, or correct its words"
      ))
  }
  return findings
}

private func shared(_ some: [String], _ others: [String]) -> Int {
  Set(some).intersection(others).count - Set(some).symmetricDifference(others).count
}

/// Each journal line the runbook shows as it is printed has the keys its event writes, with `time` and `level`.
func journalExamples(_ runbook: RepositoryFile, _ files: [RepositoryFile]) -> [Finding] {
  let events = serverEvents(files).lines
  var findings: [Finding] = []
  for line in numberedLines(runbook.text) where line.text.hasPrefix("{\"") {
    // a value may be an object with keys of its own, so the line is read as JSON and not by its text
    let object: Any
    do {
      object = try JSONSerialization.jsonObject(with: Data(line.text.utf8))
    } catch {
      findings.append(
        finding(
          runbookPath, line.number,
          "shows a journal line that is no JSON (\(error)): write it as the server prints it"))
      continue
    }
    guard let shown = object as? [String: Any], let message = shown["msg"] as? String else {
      findings.append(
        finding(
          runbookPath, line.number,
          "shows a journal line without a msg that is a text, which the server writes on every line: add it"
        ))
      continue
    }
    let everyLines = ["time", "level"]
    for missing in everyLines where shown[missing] == nil {
      findings.append(
        finding(
          runbookPath, line.number,
          "shows the line `\(message)` without its \(missing), which the server writes on every line: add it"
        ))
    }
    let keys = Set(shown.keys).subtracting(everyLines + ["msg"])
    let written = events.filter { $0.messages.contains(message) }
    let fitting = written.filter { event in
      let needed = event.keys.filter { !$0.hasSuffix("?") }
      return keys.isSuperset(of: needed)
        && keys.isSubset(of: event.keys.map { $0.replacing("?", with: "") })
    }
    if fitting.isEmpty {
      findings.append(
        finding(
          runbookPath, line.number,
          "shows the line `\(message)` with the keys \(keys.sorted()), and the server writes it with "
            + "\(written.map(\.keys)): correct the example"))
    } else if let level = shown["level"],
      !fitting.contains(where: { $0.levels.contains("\(level)") })
    {
      findings.append(
        finding(
          runbookPath, line.number,
          "shows the line `\(message)` at the level \(level), and the server writes it at "
            + "\(fitting.flatMap(\.levels)): correct the example"))
    }
  }
  return findings
}

/// Each journal line that RUNBOOK.md or server/SPEC.md names by its `msg` is one the server writes.
func journalMentions(_ files: [RepositoryFile]) -> [Finding] {
  let messages = Set(serverEvents(files).lines.flatMap(\.messages))
  // "serve" of `serve: listening`: what makes a text in backticks a line's name
  let subjects = Set(messages.compactMap { $0.split(separator: ":").first.map(String.init) })
  var findings: [Finding] = []
  for path in [runbookPath, specPath] {
    guard let text = files.first(where: { $0.path == path })?.text else {
      findings.append(unread(path, "the journal's lines it names"))
      continue
    }
    for match in text.matches(of: #/`(\w+):\s+([a-z][^`]*)`/#)
    where subjects.contains(String(match.output.1)) {
      let name = "\(match.output.1): \(match.output.2.replacing(#/\s+/#, with: " "))"
      if !messages.contains(name) {
        findings.append(
          finding(
            path, text[..<match.range.lowerBound].count { $0 == "\n" } + 1,
            "names the journal's line `\(name)`, which no JournalEvent writes: write the line's words as they are now"
          ))
      }
    }
  }
  return findings
}

// MARK: - The settings and the unit

/// What the binary reads of the environment that the runbook's settings file does not hold, and who gives it.
private let givenElsewhere = [
  "VIGIL_URL": "the agents' and CI's machines", "NOTIFY_SOCKET": "systemd",
]

/// Every setting the binary reads is named in RUNBOOK.md, every name written as one there is read, and each address
/// there that serve is reached at on the box has the port it listens on when `LISTEN_ADDR` is left out.
func environmentNames(_ runbook: RepositoryFile, _ files: [RepositoryFile]) -> [Finding] {
  guard let settings = files.first(where: { $0.path == settingsPath })?.text else {
    return [unread(settingsPath, "the settings \(runbookPath) names")]
  }
  let read = Set(settings.matches(of: #/\bvalue\("([A-Z_]+)"\)/#).map { String($0.output.1) })
  guard !read.isEmpty,
    let address = settings.firstMatch(of: #/let defaultListenAddress = "([\d.]+):(\d+)"/#)
  else {
    return [
      Finding(
        place: settingsPath,
        message:
          "reads no setting written `value(\"NAME\")`, or no `let defaultListenAddress = \"<host>:<port>\"`, so the "
          + "settings \(runbookPath) names are compared with nothing: correct environmentNames in \(thisFile)"
      )
    ]
  }
  var findings: [Finding] = []
  var named: Set<String> = []
  guard let codes = files.first(where: { $0.path == errorCodesPath })?.text else {
    return [
      unread(errorCodesPath, "the error codes \(runbookPath) names, written as settings are,")
    ]
  }
  let name = #/\b[A-Z]+(?:_[A-Z]+)+\b/#
  for line in numberedLines(runbook.text) {
    for match in line.text.matches(of: name) {
      let name = String(match.output)
      named.insert(name)
      if !read.contains(name) && !codes.contains("\"\(name)\"") {
        findings.append(
          finding(
            runbookPath, line.number,
            "names the setting \(name), which the binary does not read (\(settingsPath)): correct the name"
          ))
      }
    }
    // the whole address, as one that only begins with another is another
    for match in line.text.matches(of: #/127\.0\.0\.1:\d+|`LISTEN_ADDR` \(default ([^)]*)\)/#)
    where (match.output.1 ?? match.output.0) != "\(address.output.1):\(address.output.2)" {
      findings.append(
        finding(
          runbookPath, line.number,
          "names \(match.output.0), and serve listens on \(address.output.1):\(address.output.2) unless told "
            + "otherwise (\(settingsPath)): write that"))
    }
  }
  for name in read.subtracting(named).sorted() where givenElsewhere[name] == nil {
    findings.append(
      Finding(
        place: runbookPath,
        message:
          "does not name the setting \(name), which the binary reads (\(settingsPath)): say it under "
          + "`### 4. Settings`, or add it to givenElsewhere in \(thisFile) with who gives it"))
  }
  for name in givenElsewhere.keys.sorted() where !read.contains(name) || named.contains(name) {
    findings.append(
      Finding(
        place: thisFile,
        message:
          "givenElsewhere holds \(name), which \(read.contains(name) ? "\(runbookPath) names" : "the binary does not read"): "
          + "remove it there"))
  }
  return findings
}

/// What RUNBOOK.md writes of the unit: a setting, what of its value is written, and each way it is, a regex of one
/// group. Whom the runbook's commands give a file to is `ownersShown`'s.
private let unitValuesShown:
  [(setting: String, part: @Sendable (Substring) -> Substring, patterns: [String])] = [
    ("User", { $0 }, [#"(?:runuser|sudo) -u (\w+) "#, #"useradd .* (\w+)$"#]),
    ("EnvironmentFile", { $0 }, [#"(/etc/[\w./-]+\.env)"#]),
    ("ExecStart", { $0.prefix { $0 != " " } }, [#"(/opt/[\w/]*/bin/\w+)"#]),
    ("StateDirectory", { $0 }, [#"/var/lib/(\w+)"#]),
    ("StateDirectoryMode", { $0 }, [#"/var/lib/\w+ \((\d+)\)"#]),
    ("WatchdogSec", { $0 }, [#"after (\d+) s without a tick"#]),
    // the 2 of `2s`, and any other unit stands as it is (`2ms`, `2min`), which the runbook's number of seconds is not
    (
      "RestartSec", { $0.wholeMatch(of: /(\d+)s/)?.output.1 ?? $0 },
      [#"starts it again after (\d+) s"#]
    ),
  ]

/// The paths, the account and the modes of the unit that the runbook's commands are written with: each in
/// `deploy/vigil.service` once, and as that has it at every place RUNBOOK.md shows it.
func unitValues(_ runbook: RepositoryFile, _ files: [RepositoryFile]) -> [Finding] {
  guard let unit = files.first(where: { $0.path == unitPath })?.text else {
    return [unread(unitPath, "the unit's paths and modes in \(runbookPath)")]
  }
  var findings: [Finding] = []
  let lines = numberedLines(runbook.text)
  for (setting, part, patterns) in unitValuesShown {
    guard let value = unitValue(setting, in: unit).map(part) else {
      findings.append(
        Finding(
          place: unitPath,
          message:
            "has no line `\(setting)=`, which \(runbookPath) is compared with: correct unitValuesShown in \(thisFile)"
        ))
      continue
    }
    for pattern in patterns {
      let shown = lines.flatMap { line in
        matches(of: pattern, in: line.text).map { (line: line.number, value: $0) }
      }
      if shown.isEmpty {
        findings.append(
          Finding(
            place: runbookPath,
            message:
              "holds no text that matches \(pattern), so it is not compared with \(unitPath)'s \(setting)=\(value): "
              + "correct unitValuesShown in \(thisFile) if the sentence changed"))
      }
      for one in shown where one.value != value {
        findings.append(
          finding(
            runbookPath, one.line,
            "shows \(one.value), and \(unitPath) sets \(setting)=\(value): write the unit's value"))
      }
    }
  }
  return findings
}

/// The value of the unit's first line of `setting`.
private func unitValue(_ setting: String, in unit: String) -> Substring? {
  unit.split(separator: "\n").first { $0.hasPrefix("\(setting)=") }?.dropFirst(setting.count + 1)
}

/// The folders the runbook's commands write in, and whose what they write there is: the service's own, or root's.
private let ownersShown: [(folder: String, isTheServices: Bool)] = [
  ("/var/lib/", true), ("/opt/", false), ("/etc/", false),
]

/// A command that gives a file or a folder to an owner.
private struct Giving {
  let line: Int
  let command: String
  /// `<user>:<group>`, or the user alone where the command names no group; nil where it names no user.
  let owner: String?
  let destinations: [String]
}

/// The options of `install` that take a value, and those that take none, which the runbook's commands are read with.
private let installOptions = (ofAValue: ["-o", "-g", "-m"], ofNone: ["-d"])

/// The programs that have an `install` of their own, which gives no file to an owner.
private let packageManagers = ["apt", "apt-get"]

/// The options of `chown` that leave its words an owner and then the destinations.
private let chownOptions = ["-R"]

/// Each piece of a line of Markdown, split at its backticks, and whether it is code: in a fenced block, or between two
/// backticks, which may stand on two lines of one paragraph.
private func pieces(of markdown: String) -> [(line: Int, text: Substring, isCode: Bool)] {
  var pieces: [(line: Int, text: Substring, isCode: Bool)] = []
  var isInABlock = false
  var isInASpan = false
  for line in numberedLines(markdown) {
    let words = line.text.trimmingPrefix(while: \.isWhitespace)
    if words.hasPrefix("```") {
      isInABlock.toggle()
      isInASpan = false
      continue
    }
    guard !isInABlock else {
      pieces.append((line.number, line.text, true))
      continue
    }
    if words.isEmpty { isInASpan = false }
    let parts = line.text.split(separator: "`", omittingEmptySubsequences: false)
    for (index, part) in parts.enumerated() {
      if index > 0 { isInASpan.toggle() }
      pieces.append((line.number, part, isInASpan))
    }
  }
  return pieces
}

/// Each `install` and `chown` that names a destination, a command in a sentence and one after `ssh <host>` or `sudo`, or
/// after both in either order, among them, and a finding for each of these whose words this does not read. An `install`
/// that follows neither, with no option behind it and none of `installOptions` further on, is read in code alone, as it is a word
/// of a sentence too. One after another program (`runuser`, `env`, `apt-get`) is passed over with nothing said. A variable that the command's first line sets to a path is read as
/// that path, up to what the shell puts in it.
private func givings(in runbook: RepositoryFile) -> (read: [Giving], findings: [Finding]) {
  var read: [Giving] = []
  var findings: [Finding] = []
  let withPaths = numberedLines(runbook.text).map { line in
    // a quoted variable stands bare, so that one whose path is not known is a destination too
    let text = line.text.replacing(/"(\$\w+)"/) { $0.output.1 }
    guard let set = text.firstMatch(of: /(?<name>\w+)=(?<path>\/[\w\/.-]+)/) else { return text }
    return text.replacing("$\(set.name)", with: set.path)
  }
  for (line, text, isCode) in pieces(of: withPaths.joined(separator: "\n")) {
    for command in text.split(whereSeparator: { ";&|'\"`()".contains($0) }) {
      let written = command.split(whereSeparator: \.isWhitespace).map(String.init)
      var words = written
      func refuse(_ why: String) {
        findings.append(
          finding(runbookPath, line, "`\(written.joined(separator: " "))` \(why)"))
      }
      // what runs the command, last where one runs the other: an option after it may take the next word as its value
      var runner: String?
      while let first = words.first, ["ssh", "sudo"].contains(first) {
        runner = words.removeFirst()
        // ssh's host
        if first == "ssh", words.first?.hasPrefix("-") == false { words.removeFirst() }
      }
      if let runner, let option = words.first, option.hasPrefix("-") {
        let given = words.firstIndex(where: ["chown", "install"].contains)
        if let given, !words[..<given].contains(where: packageManagers.contains) {
          refuse(
            "has the option \(option) after \(runner), so where the command begins that \(runner) runs is not known: write "
              + "\(runner == "ssh" ? "ssh <host>" : "sudo") with no option, or have givings in \(thisFile) read it"
          )
        }
        continue
      }
      switch words.first {
      // `chown` alone is the program's name in a sentence
      case "chown" where words.count > 1:
        if let unread = words.dropFirst().first(where: {
          $0.hasPrefix("-") && !chownOptions.contains($0)
        }) {
          refuse(
            "has the option \(unread), which this does not read: write it with "
              + "\(chownOptions.joined(separator: ", ")) alone, or add it to chownOptions in \(thisFile)"
          )
          continue
        }
        let operands = words.dropFirst().filter { !$0.hasPrefix("-") }
        guard operands.count > 1 else {
          let named = operands.first.map { "\($0) alone" } ?? "no owner and no file"
          refuse(
            "names \(named), so which file is given to whom is not known: write chown <user>:<group> <path> on one line"
          )
          continue
        }
        read.append(
          Giving(
            line: line, command: words.joined(separator: " "), owner: operands.first,
            destinations: Array(operands.dropFirst())))
      // a word of a sentence too, and alone the program's name in one
      case "install"
      where words.count > 1
        && (isCode || runner != nil || words[1].hasPrefix("-")
          || words.contains(where: (installOptions.ofAValue + installOptions.ofNone).contains)):
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var operands: [String] = []
        var rest = words.dropFirst()
        var unread: String?
        while let word = rest.popFirst() {
          if installOptions.ofAValue.contains(word) {
            values[word] = rest.popFirst()
          } else if installOptions.ofNone.contains(word) {
            flags.insert(word)
          } else if word.hasPrefix("-") {
            unread = word
          } else {
            operands.append(word)
          }
        }
        if let unread {
          refuse(
            "has the option \(unread), which this does not read: write it with "
              + "\((installOptions.ofAValue + installOptions.ofNone).joined(separator: ", ")) alone, each by itself, "
              + "or add it to installOptions in \(thisFile)")
          continue
        }
        guard let last = operands.last else {
          refuse(
            "names no path, so what is given to whom is not known: write it on one line with the path that it makes"
          )
          continue
        }
        let owner = values["-o"].map { user in values["-g"].map { "\(user):\($0)" } ?? user }
        read.append(
          Giving(
            line: line, command: words.joined(separator: " "), owner: owner,
            destinations: flags.contains("-d") ? operands : [last]))
      default: continue
      }
    }
  }
  return (read, findings)
}

/// What the runbook's commands write is given to whom its folder is for: under /var/lib/ to the unit's user and group,
/// and elsewhere to root, who runs the binary at each upgrade, so that whoever took over the service's user is not root
/// by it.
func owners(_ runbook: RepositoryFile, _ files: [RepositoryFile]) -> [Finding] {
  // a unit that is missing, or has no `User=`, is `unitValues`' finding
  guard let unit = files.first(where: { $0.path == unitPath })?.text else { return [] }
  guard let group = unitValue("Group", in: unit) else {
    return [
      Finding(
        place: unitPath,
        message:
          "has no line `Group=`, so whose the files are that \(runbookPath)'s commands write is compared with nothing: "
          + "write the group the service runs as, or correct owners in \(thisFile)")
    ]
  }
  guard let user = unitValue("User", in: unit) else { return [] }
  var (read, findings) = givings(in: runbook)
  var seen: Set<String> = []
  for giving in read {
    for destination in giving.destinations {
      guard let place = ownersShown.first(where: { destination.hasPrefix($0.folder) }) else {
        findings.append(
          finding(
            runbookPath, giving.line,
            "`\(giving.command)` writes \(destination), and whose that is to be is not known: write the whole path, or "
              + "add its folder to ownersShown in \(thisFile)"
          ))
        continue
      }
      seen.insert(place.folder)
      let wanted = place.isTheServices ? "\(user):\(group)" : "root:root"
      if giving.owner != wanted {
        let names = wanted.split(separator: ":")
        let given =
          giving.owner.map { $0.contains(":") ? $0 : "\($0) and names no group" }
          ?? "whoever runs it"
        findings.append(
          finding(
            runbookPath, giving.line,
            "`\(giving.command)` gives \(destination) to \(given), and what is under "
              + "\(place.folder) is \(place.isTheServices ? "the unit's user's and group's (\(unitPath))" : "root's"): "
              + "write `\(giving.command.hasPrefix("chown") ? "chown \(wanted)" : "-o \(names[0]) -g \(names[1])")`"
          ))
      }
    }
  }
  for (folder, _) in ownersShown where !seen.contains(folder) {
    findings.append(
      Finding(
        place: runbookPath,
        message:
          "holds no `install` or `chown` that writes under \(folder), so whose that is is compared with nothing: "
          + "correct ownersShown in \(thisFile) if the commands changed"))
  }
  return findings
}
