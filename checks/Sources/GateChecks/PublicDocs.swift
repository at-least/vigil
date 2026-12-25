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
      let lines = file.text.split(separator: "\n", omittingEmptySubsequences: false)
      let names = end == ".kt" ? kotlinDeclarations(file.text) : swiftDeclarations(file.text).names
      // one line may declare two names, as a class with its constructor's properties does
      for (line, declared) in Dictionary(grouping: names, by: \.line).sorted(by: { $0.key < $1.key }
      ) {
        guard let doc = docComment(above: line, in: lines) else { continue }
        read += 1
        let prose = doc.text.replacing(#/`[^`]*`/#) { code in
          String(code.output.filter { $0 == "\n" })
        }
        for match in prose.matches(of: #/(?:(\w+)\s+)?\b(\d(?:[\d,._]*\d)?)/#)
        where !versioned.contains(match.output.1 ?? "") {
          findings.append(
            finding(
              file.path, doc.line + prose[..<match.output.2.startIndex].count { $0 == "\n" },
              "gives the number \(match.output.2) in the doc comment of the public \(declared[0].name): say what happens, "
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

/// The text of the doc comment that ends above `line`, with the attributes and remarks between passed over, and the
/// line it begins on: `///` lines, or one `/** … */`. nil where there is none.
private func docComment(above line: Int, in lines: [Substring]) -> (text: String, line: Int)? {
  let texts = lines[..<(line - 1)].map { $0.drop { $0 == " " } }
  var end = texts.count
  while end > 0, ["@", "// "].contains(where: texts[end - 1].hasPrefix) { end -= 1 }
  guard end > 0 else { return nil }
  var start = end
  if texts[end - 1].hasPrefix("///") {
    while start > 0, texts[start - 1].hasPrefix("///") { start -= 1 }
  } else if texts[end - 1].hasSuffix("*/") {
    repeat { start -= 1 } while start > 0 && !texts[start].hasPrefix("/*")
    guard texts[start].hasPrefix("/**") else { return nil }
  }
  guard start < end else { return nil }
  let prose = texts[start..<end].map { $0.drop { "/* ".contains($0) } }
  return (prose.joined(separator: "\n"), start + 1)
}
