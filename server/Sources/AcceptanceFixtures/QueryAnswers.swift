import Foundation
import VigilHarness

/// A time of the epoch's milliseconds as an argument takes it and an answer writes it.
func shownTime(_ milliseconds: Int64) -> String {
  let whole = at(milliseconds - milliseconds % 1_000).formatted(.iso8601)
  guard milliseconds % 1_000 > 0 else { return whole }
  return whole.dropLast() + "." + String(String(1_000 + milliseconds % 1_000).dropFirst()) + "Z"
}

/// The arguments of a window of counts that holds all a test sends, whatever hour its server's clock stands at: left
/// out, the end is the last whole minute, before what was sent just now.
let wholeRun = window(from: runStartMilliseconds - 86_400_000)

private func window(from: Int64) -> [String] {
  ["--from", shownTime(from), "--to", shownTime(runStartMilliseconds + 60 * 86_400_000)]
}

/// What the head line of an answer with no row says.
let noData = "; no data"

/// A row of the groups tool.
struct ListedGroup: Equatable {
  var id: Int64
  var outcome: String
  var events: Int
  /// How many installs or processes, `10+` where an hour's cap was reached.
  var seen: String
  var title: String
}

/// A service's groups of the whole run, or since `from`.
func groups(
  _ server: Server, token: String, _ project: String = "shop", service: String = "android",
  from: Int64? = nil
) async throws -> [ListedGroup] {
  let answer = try await lines(
    server, token: token,
    ["groups", "--project", project, "--service", service] + (from.map(window(from:)) ?? wholeRun))
  return try answer.records("groups").map { row in
    let seen = row.table.fields.contains("installs") ? "installs" : "processes"
    guard let id = try row.value("id").flatMap({ Int64($0) }),
      let events = try row.value("events").flatMap({ Int($0) })
    else { throw HarnessError(description: "a group with no id or no events: \(row.values)") }
    return ListedGroup(
      id: id, outcome: try row.value("outcome") ?? "", events: events,
      seen: try row.value(seen) ?? "", title: try row.value("title") ?? "")
  }
}

/// The reports `groups --group` lists of a group of shop's app in the whole run, `more` arguments given.
func reports(
  _ server: Server, token: String, group: Int64, _ more: [String] = []
) async throws -> Lines {
  try await lines(
    server, token: token,
    ["groups", "--project", "shop", "--service", "android", "--group", "\(group)"]
      + wholeRun + more)
}

/// The messages of the lines a service wrote in the last day, or since `from`, oldest first.
func messages(
  _ server: Server, token: String, _ project: String = "shop", service: String = "android",
  from: Int64? = nil
) async throws -> [String] {
  let answer = try await lines(
    server, token: token,
    ["logs", "--project", project, "--service", service]
      + (from.map { ["--from", shownTime($0)] } ?? []))
  return try answer.records("lines").map { try $0.value("message") ?? "" }
}

/// What the report tool answers of a report.
struct AnsweredReport {
  var answer: Lines
  /// `crash`, `hang` or `loggedError`; nil of a report not read.
  var outcome: String?
  var types: [String]
  /// Each frame's text, those of a cause after those of what it caused.
  var frames: [String]
  /// Of each frame the symbol file that did not name it, as `<debug id> <state>`; nil where one did or none is needed.
  var lacked: [String?]
  /// The first parts of its body, joined; nil when it is no longer kept.
  var body: String?

  /// Whether its symbol files were looked up and its frames read.
  var isRead: Bool { outcome != nil }
}

func answeredReport(_ server: Server, token: String, _ id: Int64) async throws -> AnsweredReport {
  let answer = try await lines(server, token: token, ["report", "--id", "\(id)"])
  let outcome = answer.head.components(separatedBy: "; read as ").dropFirst().first.map {
    String($0.prefix { $0 != ";" })
  }
  let files = try answer.records("symbol_files").map {
    "\(try $0.value("debug_id") ?? "") \(try $0.value("state") ?? "")"
  }
  let parts = try answer.records("body").map { try $0.value("text") ?? "" }
  return AnsweredReport(
    answer: answer, outcome: outcome,
    types: try answer.records("exceptions").map { try $0.value("type") ?? "" },
    frames: try answer.records("frames").map { try $0.value("frame") ?? "" },
    lacked: try answer.records("frames").map { row in
      try row.value("f").flatMap { Int($0) }.map { files[$0 - 1] }
    },
    body: answer.head.contains("; its body is no longer kept") ? nil : parts.joined())
}

/// A line of the findings tool's answer: a finding, or a project's setup item.
struct ListedWork {
  enum Kind { case finding, setup }
  var id: String
  var kind: Kind
  /// Of a finding.
  var rule: String?
  /// Its group's title or its operation's name, nil of a crash rate's.
  var title: String?
  var rate: String?
  /// Where every finding was asked for.
  var state: String?
  /// Of a setup item.
  var gaps: Int?

  /// The findings, then the setup items.
  static func all(of answer: Lines) throws -> [ListedWork] {
    try answer.records("findings").map { row in
      let hasState = row.table.place(of: "state") != nil
      return ListedWork(
        id: try row.value("id") ?? "-", kind: .finding, rule: try row.value("rule"),
        title: try row.value("title"), rate: try row.value("rate"),
        state: hasState ? try row.value("state") : nil)
    }
      + answer.records("setup").map { row in
        ListedWork(
          id: try row.value("id") ?? "-", kind: .setup,
          gaps: try row.value("gaps").flatMap(Int.init))
      }
  }
}

func work(_ server: Server, token: String, all: Bool = false) async throws -> [ListedWork] {
  try ListedWork.all(
    of: try await lines(server, token: token, ["findings"] + (all ? ["--all"] : [])))
}

/// The brief through the CLI, as an agent reads it.
func brief(_ server: Server, token: String, _ id: String) async throws -> String {
  let run = try await server.run(["brief", "--id", id], environment: ["VIGIL_TOKEN=\(token)"])
  guard run.end == .exited(0) else {
    throw HarnessError(description: "brief \(id): \(run.end) \(run.stdout) \(run.stderr)")
  }
  return run.stdout
}
