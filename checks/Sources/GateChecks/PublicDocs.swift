import Foundation
import SwiftSyntax

private let thisFile = "checks/Sources/GateChecks/PublicDocs.swift"

/// What a number after it is the version of, and no value of the code's.
private let versioned: Set<Substring> = ["Android", "iOS", "macOS", "Swift", "Xcode"]

/// The doc comment of what an app or a server calls gives no number: the constant that has it may move, and nothing
/// would fail where the sentence its reader takes for true is no longer so. Code in backticks is a format's text.
func numbersInPublicDocs(_ files: [RepositoryFile]) -> [Finding] {
  var findings: [Finding] = []
  for (sdk, end) in [
    (kotlinSDKFolder, ".kt"), (swiftSDKFolder, ".swift"), (serverSDKFolder, ".swift"),
  ] {
    var read = 0
    for file in files where file.path.hasPrefix(sdk) && file.fileExtension == end {
      let docs = end == ".kt" ? kotlinDocs(file.text) : swiftDeclarations(file.text).docs
      // one comment may be of two names, as a class's is with a property of its constructor on the same line
      for (_, ofOne) in Dictionary(grouping: docs, by: \.line).sorted(by: { $0.key < $1.key }) {
        let doc = ofOne[0]
        read += 1
        let prose = doc.text.replacing(#/`[^`]*`/#) { code in
          String(code.output.filter { $0 == "\n" })
        }
        for match in prose.matches(of: #/(?:(\w+)\s+)?\b(\d(?:[\d,._]*\d)?)/#)
        where !versioned.contains(match.output.1 ?? "") {
          findings.append(
            finding(
              file.path, doc.line + prose[..<match.output.2.startIndex].count { $0 == "\n" },
              "gives the number \(match.output.2) in the doc comment of the public \(doc.name): say what happens, "
                + "as past what vigil takes, and no number, which the code's constant has and may change. A version of a "
                + "system or a tool goes after its name, one of versioned in \(thisFile), and a format's text in backticks"
            ))
        }
      }
    }
    if read == 0 {
      findings.append(
        Finding(
          place: sdk,
          message:
            "holds no doc comment of a public declaration in a \(end) file, so the check of their numbers reads none: "
            + "correct the folder in \(thisFile) if the SDK moved"))
    }
  }
  return findings
}

/// The doc comment of each declaration of Kotlin's `source` an app can name that has one: its text, and the line it begins
/// on.
private func kotlinDocs(_ source: String) -> [(name: String, text: String, line: Int)] {
  let lines = numberedLines(source).map { $0.text.trimmingCharacters(in: .whitespaces) }
  let code = numberedLines(kotlinCodeOf(source)).map {
    $0.text.trimmingCharacters(in: .whitespaces)
  }
  return kotlinDeclarations(source).compactMap { name, line in
    kotlinDoc(of: line, in: lines, code: code).map { (name, $0.text, $0.line) }
  }
}

/// The text of the one `/** … */` that begins `line`, or that ends above it with the annotations and remarks between passed
/// over, and the line it begins on. nil where there is none; one behind other code of `line`, as in `class A(/** … */ val b`,
/// is not looked for. `code` is each line without its comments and literals.
private func kotlinDoc(of line: Int, in lines: [String], code: [String]) -> (
  text: String, line: Int
)? {
  let own = lines[line - 1]
  if own.hasPrefix("/**"), let close = own.firstRange(of: "*/") {
    return (prose(ofDocLines: [own[..<close.lowerBound]]), line)
  }
  var end = line - 1
  while end > 0 {
    if lines[end - 1].hasPrefix("// ") {
      end -= 1
    } else if let first = firstLineOfAnnotations(endingAt: end, in: lines, code: code) {
      end = first - 1
    } else {
      break
    }
  }
  guard end > 0, lines[end - 1].hasSuffix("*/") else { return nil }
  var start = end - 1
  while start > 0, code[start].isEmpty, !lines[start].hasPrefix("/*") { start -= 1 }
  // code before the comment on its first line, or on its one line, makes it no declaration's
  guard code[start].isEmpty, lines[start].hasPrefix("/**") else { return nil }
  return (prose(ofDocLines: lines[start..<end].map { $0[...] }), start + 1)
}

/// The line on which the annotations begin that end on line `end`, where those lines hold nothing else: one that declares
/// something behind its annotation is the end of what is above it.
private func firstLineOfAnnotations(endingAt end: Int, in lines: [String], code: [String]) -> Int? {
  var first = end
  var text = code[end - 1]
  // back to the line that opens what this one closes
  while first > 1, text.count(where: { $0 == ")" }) > text.count(where: { $0 == "(" }) {
    first -= 1
    text = code[first - 1] + "\n" + text
  }
  guard lines[first - 1].hasPrefix("@") else { return nil }
  var rest = Substring(text)
  while let name = rest.prefixMatch(of: #/\s*@[\w.:]+[\ \t]*/#) {
    rest = rest[name.range.upperBound...]
    if rest.hasPrefix("("), let close = closingParenthesis(rest) {
      rest = rest[rest.index(after: close)...]
    }
  }
  return rest.allSatisfy(\.isWhitespace) ? first : nil
}

/// The doc comment that Swift gives `declaration`, and the line it begins on: of the comments above the whole of it, its
/// attributes too, the `///` lines and `/** … */` after the last one that a blank line stands right before: two with a remark
/// between them are one, though a blank line stands above the remark, as swiftc reads them. One after an attribute is none
/// to Swift.
func swiftDoc(of declaration: DeclSyntax, by converter: SourceLocationConverter) -> (
  text: String, line: Int
)? {
  var lines: [Substring] = []
  var first = 0
  var newlines = 0
  var position = declaration.position
  for piece in declaration.leadingTrivia {
    switch piece {
    case .newlines(let count): newlines += count
    case .docLineComment(let text), .docBlockComment(let text):
      let line = converter.location(for: position).line
      if lines.isEmpty || newlines > 1 { (lines, first) = ([], line) }
      // a remark between two parts keeps its line, so that each line stands at its own number
      lines += [Substring](repeating: "", count: max(line - first - lines.count, 0))
      lines += text.split(separator: "\n", omittingEmptySubsequences: false)
      newlines = 0
    case .lineComment, .blockComment: newlines = 0
    default: break
    }
    position += piece.sourceLength
  }
  return lines.isEmpty ? nil : (prose(ofDocLines: lines), first)
}

/// The lines of a doc comment without the marks that each begins with.
private func prose(ofDocLines lines: [Substring]) -> String {
  lines.map { $0.drop { "/* ".contains($0) } }.joined(separator: "\n")
}
