import SwiftParser
import SwiftSyntax

private let limitsFolder = "server/Sources/HTTP/"
private let testsFolder = "server/Tests/AcceptanceTests/"
private let thisFile = "checks/Sources/GateChecks/BodyLimits.swift"

/// Each constant of HTTP whose name ends `LimitBytes` bounds a body, and a limit that no test sends a body of may refuse
/// what it should take, or take what it should refuse. So each is used by name in a test that sends to a server, whose own
/// number it is there. What that test does with it the check does not see.
func limitsNoTestMeets(_ files: [RepositoryFile]) -> [Finding] {
  func swift(under folder: String) -> [RepositoryFile] {
    files.filter { $0.path.hasPrefix(folder) && $0.fileExtension == ".swift" }
  }
  var limits: [(name: String, path: String, line: Int)] = []
  for file in swift(under: limitsFolder) {
    let tree = Parser.parse(source: file.text)
    let converter = SourceLocationConverter(fileName: "", tree: tree)
    for statement in tree.statements {
      guard let variable = statement.item.as(VariableDeclSyntax.self) else { continue }
      for binding in variable.bindings {
        let name = binding.pattern.trimmedDescription
        guard name.hasSuffix("LimitBytes") else { continue }
        limits.append(
          (name, file.path, binding.startLocation(converter: converter).line))
      }
    }
  }
  guard !limits.isEmpty else {
    return [
      Finding(
        place: limitsFolder,
        message:
          "declares no constant whose name ends LimitBytes, so no limit of a body is held to a test: correct \(thisFile) if they "
          + "moved or have another name")
    ]
  }
  let used = UsedNames(viewMode: .sourceAccurate)
  for file in swift(under: testsFolder) {
    used.walk(Parser.parse(source: file.text))
  }
  return limits.filter { !used.names.contains($0.name) }.map { limit in
    finding(
      limit.path, limit.line,
      "\(limit.name) is used by no test in \(testsFolder), so nothing holds that a body of as many bytes is taken and one of a "
        + "byte more refused: write there a test that sends both, its number in a `let \(limit.name)` of the file"
    )
  }
}

/// The names that code uses: none that it only declares, and none in a comment or a text.
private final class UsedNames: SyntaxVisitor {
  var names: Set<String> = []

  override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
    names.insert(node.baseName.text)
    return .visitChildren
  }
}
