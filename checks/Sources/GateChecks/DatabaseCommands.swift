private let scriptPath = "deploy/vigil-database"
private let runbookPath = "RUNBOOK.md"
/// Each text that tells a reader which command of the script to give.
private let readPaths = [
  scriptPath, runbookPath, "server/SPEC.md", "DESIGN.md", "server/Sources/vigil/Admin.swift",
]

/// Every command of deploy/vigil-database that a text names is one that the script takes, and RUNBOOK.md, which says when
/// each is given, names them all. The script by its path, or with no word after its name, is no command.
func databaseCommands(_ files: [RepositoryFile]) -> [Finding] {
  let script = files.first { $0.path == scriptPath }?.text ?? ""
  let taken = script.firstMatch(of: /case "\$command \$#" in\n(?<patterns>[^)]*)\)/)?.patterns ?? ""
  let commands = taken.matches(of: /'(?<name>[a-z-]+) \d'/).map { $0.name }
  guard !commands.isEmpty else {
    return [
      Finding(
        place: scriptPath,
        message:
          "has no `case \"$command $#\" in` over a line of '<command> <count of words>', by which the commands that texts "
          + "name are read: correct databaseCommands in checks/Sources/GateChecks/DatabaseCommands.swift if it moved"
      )
    ]
  }
  var findings: [Finding] = []
  var named: Set<Substring> = []
  for file in files where readPaths.contains(file.path) {
    for match in file.text.matches(of: /vigil-database\s+(?<name>[a-z][a-z-]*)\b(?!@)/) {
      let before = file.text[..<match.range.lowerBound]
      guard before.last != "/" else { continue }
      if commands.contains(match.name) {
        if file.path == runbookPath { named.insert(match.name) }
      } else {
        findings.append(
          finding(
            file.path, before.count { $0.isNewline } + 1,
            "names `vigil-database \(match.name)`, and \(scriptPath) takes \(commands.joined(separator: ", ")): write one of "
              + "them, or `vigil-database` in backticks of its own where the script is meant"))
      }
    }
  }
  for command in commands where !named.contains(command) {
    findings.append(
      Finding(
        place: runbookPath,
        message:
          "names no `vigil-database \(command)`, which \(scriptPath) takes: say when it is given, or take it out of the script"
      ))
  }
  return findings
}
