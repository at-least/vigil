import SwiftParser
import SwiftSyntax

/// The file that declares the admin commands, under the root `VigilAdmin`.
private let adminCommandsPath = "server/Sources/vigil/Admin.swift"
private let adminRoot = "VigilAdmin"

/// On the box an admin command is run as `vigil-admin`, with the service's settings and user (server/SPEC.md 5.5); the
/// binary's own name alone is the agents' CLI on every machine. The harness runs the binary itself, and so does a text
/// that names it by its path.
func adminCommands(_ files: [RepositoryFile]) -> [Finding] {
  let declared =
    files.first { $0.path == adminCommandsPath }.map { commands(under: adminRoot, in: $0.text) }
    ?? []
  guard !declared.isEmpty else {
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
  // words a line's end parts, in a comment or between two literals, are one command still
  // read ahead, as one of the words after a `vigil` may be the next one
  let named = #/\bvigil(?=([\s"][\s"+*\/#]*)([a-z-]+)(?:([\s"][\s"+*\/#]*)([a-z-]+))?)/#
  return read.flatMap { file in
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
/// line's end that a document, a comment or a literal of several lines goes on over. A comment's last word and the code
/// under it are two, also where the comment stands after code.
private func isOneText(_ gap: Substring, after before: Substring, in file: RepositoryFile) -> Bool {
  let lines = gap.split(separator: "\n", omittingEmptySubsequences: false)
  // the end of one and the start of the next: a single quote only ends a literal, and what is under it is code
  if gap.contains("\"") { return gap.count { $0 == "\"" } == 2 }
  guard lines.count == 2 else {
    return lines.count == 1 && gap.allSatisfy { $0 == " " || $0 == "\t" }
  }
  let isComment = { (line: Substring) in
    let words = line.drop { $0 == " " || $0 == "\t" }
    return ["//", "*", "/*", "#"].contains { words.hasPrefix($0) }
  }
  if file.fileExtension == ".md" { return gap.allSatisfy(\.isWhitespace) }
  let line = before[(before.lastIndex(of: "\n").map(before.index(after:)) ?? before.startIndex)...]
  let endsInComment = isComment(line) || [" // ", " # "].contains { line.contains($0) }
  return endsInComment == isComment(lines[1])
}

/// A command as it is typed, with those under it.
private struct DeclaredCommand {
  var name: String
  var subcommands: [String]
}

/// The commands the type `root` lists as its `subcommands:` in `source`, swift-argument-parser's declarations of them.
private func commands(under root: String, in source: String) -> [DeclaredCommand] {
  let reader = CommandDeclarations(viewMode: .sourceAccurate)
  reader.walk(Parser.parse(source: source))
  func subcommands(of type: String) -> [(name: String, type: String)] {
    (reader.types[type]?.subcommands ?? []).map { name in
      // one declared inside the type that lists it, or beside it
      let nested = "\(type).\(name)"
      let found = reader.types[nested] == nil ? name : nested
      // without a commandName the library types it by the type's name, in lower case
      return (reader.types[found]?.name ?? name.lowercased(), found)
    }
  }
  return subcommands(of: root).map { command in
    DeclaredCommand(name: command.name, subcommands: subcommands(of: command.type).map(\.name))
  }
}

private final class CommandDeclarations: SyntaxVisitor {
  /// By the type's name with those around it.
  var types: [String: (name: String?, subcommands: [String])] = [:]
  private var scopes: [String] = []

  override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
    scopes.append(node.name.text)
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
    // each is written `Create.self`
    let listed = argument("subcommands")?.as(ArrayExprSyntax.self)?.elements.compactMap {
      $0.expression.as(MemberAccessExprSyntax.self)?.base?.trimmedDescription
    }
    types[scopes.joined(separator: ".")] = (
      argument("commandName").flatMap(stringLiteral), listed ?? []
    )
    return .skipChildren
  }
}
