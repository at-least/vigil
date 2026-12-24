import Foundation
import SwiftParser
import SwiftSyntax

private let gatePath = "one-gate.json"
private let thisFile = "checks/Sources/GateChecks/MacsHalf.swift"

/// What is read of one-gate.json, by its own names.
private struct Gate: Decodable {
  struct Part: Decodable {
    var part: String
    var checks: [Check]?
    var steps: [Step]?
  }
  struct Check: Decodable {
    var `in`: String?
    var run: [String]?
  }
  struct Step: Decodable {
    var step: String
    var tests: Tests?

    enum CodingKeys: String, CodingKey {
      case step
      case tests = "swift-test"
    }
  }
  struct Tests: Decodable {
    var package: String
    var targets: [String]?
  }

  var parts: [Part]
}

/// one-gate.json, or the finding that says why it is not read.
private func gate(among files: [RepositoryFile]) -> Result<Gate, Unread> {
  guard let file = files.first(where: { $0.path == gatePath }) else {
    return .failure(Unread(why: "is not among the files read"))
  }
  do {
    return .success(try JSONDecoder().decode(Gate.self, from: Data(file.bytes)))
  } catch {
    return .failure(Unread(why: "is not read: \(error)"))
  }
}

private struct Unread: Error {
  var why: String
  var finding: Finding {
    Finding(
      place: gatePath,
      message: "\(why), so what macOS runs is not known: mend it, or correct `Gate` in \(thisFile)")
  }
}

/// A test under a condition that Linux does not meet is run by macOS alone, which runs of the server's tests the targets of
/// the step `tests-on-macos`, and none of the checks'. In another target it is run nowhere. Read are `os(…)`, `canImport(…)`
/// of `platforms`' modules, `!` before either, `&&` and `||`; a condition of anything else is taken for one that Linux meets.
func testsThatRunNowhere(_ files: [RepositoryFile]) -> [Finding] {
  let step = "tests-on-macos"
  let targets: [String]
  switch gate(among: files) {
  case .failure(let unread): return [unread.finding]
  case .success(let gate):
    let tests = gate.parts.flatMap { $0.steps ?? [] }.first { $0.step == step }?.tests
    guard let tests, let named = tests.targets, tests.package == "server" else {
      return [
        Unread(why: "has no step \(step) that names targets of the package server").finding
      ]
    }
    targets = named
  }
  let ofTheMac = targets.map { "server/Tests/\($0)/" }
  return files.filter { file in
    file.fileExtension == ".swift"
      && ["server/Tests/", "checks/Tests/"].contains { file.path.hasPrefix($0) }
      && !ofTheMac.contains { file.path.hasPrefix($0) }
  }.flatMap { file in
    let tree = Parser.parse(source: file.text)
    let left = TestsLinuxLeavesOut(viewMode: .sourceAccurate)
    left.walk(tree)
    let converter = SourceLocationConverter(fileName: "", tree: tree)
    return left.tests.map { test in
      finding(
        file.path, converter.location(for: test.name.positionAfterSkippingLeadingTrivia).line,
        "\(test.name.text) stands under a condition that Linux does not meet, and macOS runs no test of this target, so it "
          + "is run nowhere: write it into server/Tests/MacAcceptanceTests or another target that the step \(step) of "
          + "\(gatePath) names (\(targets.joined(separator: ", "))), or take the condition away")
    }
  }
}

private final class TestsLinuxLeavesOut: SyntaxVisitor {
  var tests: [FunctionDeclSyntax] = []

  override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
    let isATest = node.attributes.contains { attribute in
      let name = attribute.as(AttributeSyntax.self)?.attributeName.trimmedDescription
      return name == "Test" || name == "Testing.Test"
    }
    if isATest, isLeftOut(Syntax(node)) { tests.append(node) }
    return .visitChildren
  }

  private func isLeftOut(_ node: Syntax) -> Bool {
    var current = node
    while let parent = current.parent {
      if let clause = parent.as(IfConfigClauseSyntax.self),
        let clauses = clause.parent?.as(IfConfigClauseListSyntax.self)
      {
        let before = clauses.prefix { $0.id != clause.id }
        let isTaken = before.contains { isMetOnLinux($0.condition) == true }
        if isTaken || isMetOnLinux(clause.condition) == false { return true }
      }
      current = parent
    }
    return false
  }
}

/// The modules that tell the systems apart, and whether Linux has each.
private let platforms = [
  (module: "Darwin", isOnLinux: false), (module: "Network", isOnLinux: false),
  (module: "os", isOnLinux: false), (module: "Glibc", isOnLinux: true),
]

/// Whether Linux meets the condition of an `#if`: nil where that is not known. An `#else` has none, and is met by itself.
private func isMetOnLinux(_ condition: ExprSyntax?) -> Bool? {
  guard let condition else { return nil }
  let text = condition.trimmedDescription.filter { !$0.isWhitespace }
  // `&&` binds closer; a parenthesis around either makes what is asked unknown
  let isSplit =
    !text.contains("!(") && !text.hasPrefix("(") && !text.contains("&(")
    && !text.contains("|(")
  guard isSplit else { return nil }
  let anyOf = text.components(separatedBy: "||").map { all -> Bool? in
    let terms = all.components(separatedBy: "&&").map(isTermMetOnLinux)
    if terms.contains(false) { return false }
    return terms.contains(nil) ? nil : true
  }
  if anyOf.contains(true) { return true }
  return anyOf.contains(nil) ? nil : false
}

private func isTermMetOnLinux(_ term: String) -> Bool? {
  if term.hasPrefix("!") { return isTermMetOnLinux(String(term.dropFirst())).map { !$0 } }
  if term.hasPrefix("os(") { return term == "os(Linux)" }
  return platforms.first { term == "canImport(\($0.module))" }?.isOnLinux
}

/// The test that takes the iOS app which the gate built says how to build it by hand: by the gate's own commands, which
/// nothing else compares.
func buildOfTheIOSApp(_ files: [RepositoryFile]) -> [Finding] {
  let test = "server/Tests/MacAcceptanceTests/IOSEndToEndTests.swift"
  let gate: Gate
  switch GateChecks.gate(among: files) {
  case .failure(let unread): return [unread.finding]
  case .success(let read): gate = read
  }
  let app = "e2e/ios"
  let wanted = gate.parts.flatMap { $0.checks ?? [] }.filter { $0.in == app }
    .compactMap(\.run).map(lineOfTheShell)
  guard !wanted.isEmpty else {
    return [Unread(why: "has no check whose \"in\" is \(app)").finding]
  }
  let text = files.first { $0.path == test }?.text ?? ""
  let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
  let isGiven = lines.indices.contains { lines[$0...].starts(with: wanted) }
  guard !isGiven else { return [] }
  return [
    Finding(
      place: test,
      message:
        "says how the app is built by other lines than the checks of \(gatePath) whose \"in\" is \(app), or in another "
        + "order: write, each on its line and nothing between them, \(wanted.joined(separator: " ; "))"
    )
  ]
}

/// The words of a command as a shell takes them, and a shell's own line as it is.
private func lineOfTheShell(_ words: [String]) -> String {
  if words.count == 3, words[0] == "sh", words[1] == "-c" { return words[2] }
  return words.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
}
