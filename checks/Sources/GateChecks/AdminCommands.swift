import SwiftParser
import SwiftSyntax

/// The file that declares the admin commands, under the root `VigilAdmin`.
private let adminCommandsPath = "server/Sources/vigil/Admin.swift"
private let adminRoot = "VigilAdmin"

/// On the box an admin command is run as `vigil-admin`, with the service's settings and user (server/SPEC.md 5.5); the
/// binary's own name alone is the agents' CLI on every machine. The harness runs the binary itself, and so does a text
/// that names it by its path. A command broken over two lines is not seen in three places: where a `\` ends the first, in a
/// shell script outside its comments, its here-documents too, and in a block comment whose lines begin with no `*`.
func adminCommands(_ files: [RepositoryFile]) -> [Finding] {
  let (declared, unread) =
    files.first { $0.path == adminCommandsPath }.map { commands(under: adminRoot, in: $0.text) }
    ?? ([], [])
  guard !declared.isEmpty || !unread.isEmpty else {
    return [
      Finding(
        place: adminCommandsPath,
        message:
          "declares no \(adminRoot) whose CommandConfiguration lists its subcommands, so no text is read for an admin "
          + "command's name: correct \(adminRoot) in checks/Sources/GateChecks/AdminCommands.swift if it moved"
      )
    ]
  }
  let read = files.filter { file in
    !file.isRecordedOrOthers && [".swift", ".kt", ".md", ".sh"].contains(file.fileExtension)
      && !["checks/", "server/Sources/VigilHarness/"].contains { file.path.hasPrefix($0) }
  }
  // words a line's end parts, in a comment or between two literals, are one command still. A command's word ends where no
  // letter, digit, _ or - follows. Read ahead, as one of the words after a `vigil` may be the next one
  let named =
    #/\bvigil(?=([\s"][\s"+*\/#]*)([a-z-]+)(?![\w-])(?:([\s"][\s"+*\/#]*)([a-z-]+)(?![\w-]))?)/#
  return unread
    + read.flatMap { file in
      file.text.matches(of: named).compactMap { match in
        let before = file.text[..<match.range.lowerBound]
        guard before.last != "/", isOneText(match.output.1, after: before, in: file),
          let command = declared.first(where: { $0.name == match.output.2 })
        else { return nil }
        var words = command.name
        if !command.subcommands.isEmpty {
          guard let gap = match.output.3, isOneText(gap, after: before, in: file),
            let subcommand = command.subcommands.first(where: { $0 == match.output.4 ?? "" })
          else { return nil }
          words += " \(subcommand)"
        }
        return finding(
          file.path, before.count { $0.isNewline } + 1,
          "names `vigil \(words)`: write `vigil-admin \(words)`, by which an admin command is run on the box with the "
            + "service's settings and user")
      }
    }
}

/// Whether the words on both sides of `gap` are one text: on one line, or in two literals that are joined, or parted by a
/// line's end that a document, a comment or a literal of several lines goes on over. Two lines of code are two, and so
/// are a comment's last word and the code under it, also where the comment stands after code.
private func isOneText(_ gap: Substring, after before: Substring, in file: RepositoryFile) -> Bool {
  let lines = gap.split(separator: "\n", omittingEmptySubsequences: false)
  // the end of one and the start of the next: a single quote only ends a literal, and what is under it is code
  if gap.contains("\"") { return gap.count { $0 == "\"" } == 2 }
  guard lines.count == 2 else {
    return lines.count == 1 && gap.allSatisfy { $0 == " " || $0 == "\t" }
  }
  // in Swift # begins a macro or a condition
  let marks = file.fileExtension == ".sh" ? ["#"] : ["//", "*", "/*"]
  let isComment = { (line: Substring) in
    let words = line.drop { $0 == " " || $0 == "\t" }
    return marks.contains { words.hasPrefix($0) }
  }
  if file.fileExtension == ".md" { return gap.allSatisfy(\.isWhitespace) }
  let line = before[(before.lastIndex(of: "\n").map(before.index(after:)) ?? before.startIndex)...]
  let endsInComment = isComment(line) || line.contains(" \(marks[0]) ")
  guard endsInComment == isComment(lines[1]) else { return false }
  // Swift's and Kotlin's literal of several lines, which is open after an odd number of its quotes
  let quotes = before.split(separator: "\n").filter { !isComment($0) }
    .reduce(0) { $0 + $1.ranges(of: "\"\"\"").count }
  return endsInComment || !quotes.isMultiple(of: 2)
}

/// A command as it is typed, with those under it.
private struct DeclaredCommand {
  var name: String
  var subcommands: [String]
}

/// The commands the type `root` lists as its `subcommands:` in `source`, swift-argument-parser's declarations of them,
/// and a finding for each listed at either level whose name `source` does not say: no text is read for one.
private func commands(
  under root: String, in source: String
) -> (declared: [DeclaredCommand], unread: [Finding]) {
  let tree = Parser.parse(source: source)
  let reader = CommandDeclarations(tree)
  reader.walk(tree)
  var unread: [Finding] = []
  func subcommands(of type: String) -> [(name: String, type: String)] {
    (reader.types[type]?.subcommands ?? []).compactMap { listed in
      let why = "\(type) lists \(listed.written), and the check of how texts name an admin command "
      guard let written = listed.type else {
        unread.append(
          finding(
            adminCommandsPath, listed.line,
            why + "reads a list of types alone: write each command there as <its type>.self"))
        return nil
      }
      // one declared inside the type that lists it, or beside it
      let nested = "\(type).\(written)"
      let found = reader.types[nested] == nil ? written : nested
      guard let declared = reader.types[found] else {
        unread.append(
          finding(
            adminCommandsPath, listed.line,
            why
              + "finds no struct \(written) in this file: declare it here, or have adminCommands in "
              + "checks/Sources/GateChecks/AdminCommands.swift read the file it is in too"))
        return nil
      }
      guard let name = declared.name else {
        let texts = "the check of how texts name an admin command"
        // takes compares the commands of the root alone
        let unknown =
          type == root ? "neither \(root).takes nor \(texts) knows" : "\(texts) does not know"
        unread.append(
          finding(
            adminCommandsPath, declared.line,
            "\(found) has no commandName that is one string literal, so \(unknown) how it is typed: write commandName: "
              + "\"<the word it is typed by>\" in its CommandConfiguration"))
        return nil
      }
      return (name, found)
    }
  }
  let declared = subcommands(of: root).map { command in
    DeclaredCommand(name: command.name, subcommands: subcommands(of: command.type).map(\.name))
  }
  return (declared, unread)
}

private final class CommandDeclarations: SyntaxVisitor {
  struct Declared {
    var line: Int
    /// Nil where its CommandConfiguration gives none, or it has no CommandConfiguration.
    var name: String?
    /// Each as it is written, with its type where that is `<type>.self`.
    var subcommands: [(written: String, type: String?, line: Int)] = []
  }
  /// Each struct, by its name with those of the types around it.
  var types: [String: Declared] = [:]
  private var scopes: [String] = []
  private let converter: SourceLocationConverter

  init(_ tree: SourceFileSyntax) {
    converter = SourceLocationConverter(fileName: adminCommandsPath, tree: tree)
    super.init(viewMode: .sourceAccurate)
  }

  private func line(of node: some SyntaxProtocol) -> Int {
    node.startLocation(converter: converter).line
  }

  override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
    scopes.append(node.name.text)
    types[scopes.joined(separator: ".")] = Declared(line: line(of: node))
    return .visitChildren
  }
  override func visitPost(_ node: StructDeclSyntax) { scopes.removeLast() }

  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    guard node.calledExpression.trimmedDescription == "CommandConfiguration" else {
      return .visitChildren
    }
    func argument(_ label: String) -> ExprSyntax? {
      node.arguments.first { $0.label?.text == label }?.expression
    }
    let type = scopes.joined(separator: ".")
    types[type]?.name = argument("commandName").flatMap(stringLiteral)
    if let listed = argument("subcommands") {
      let commands = listed.as(ArrayExprSyntax.self)?.elements.map(\.expression) ?? [listed]
      types[type]?.subcommands = commands.map { command in
        let member = command.as(MemberAccessExprSyntax.self)
        let isType = member?.declName.baseName.text == "self"
        return (
          command.trimmedDescription, isType ? member?.base?.trimmedDescription : nil,
          line(of: command)
        )
      }
    }
    return .skipChildren
  }
}
