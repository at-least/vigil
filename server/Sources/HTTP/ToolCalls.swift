import AgentAnswers
import Domain
import Foundation
import Hummingbird
import Journal
import Service
import Tools

/// A tool's answer: the status and the body the API answers, and MCP hands a model.
struct ToolAnswer {
  var status: HTTPResponse.Status = .ok
  var body: Data
  var contentType: String
  /// A refusal's time to ask again after, which the API's answer says in its header and MCP's in the body alone.
  var retryAfterSeconds: Int?

  static func lines(_ body: Data) -> ToolAnswer {
    ToolAnswer(body: body, contentType: "text/plain; charset=utf-8")
  }

  static func lines(_ text: String) -> ToolAnswer {
    .lines(Data(text.utf8))
  }
}

/// The most bytes of a request of MCP's.
let agentCallLimitBytes = 1 << 20

extension Routes {
  /// Runs a tool for a token, from the API's route or MCP's tools/call alike, and counts the call.
  func call(_ tool: Tool, _ arguments: Arguments, token: APIToken) async -> ToolAnswer {
    let started = ContinuousClock.now
    let time = clock()
    var answer: ToolAnswer
    var refused: APIError?
    func say(_ error: String, isOfACount: Bool) async {
      await callersLines.say(
        Unexpected(
          method: HTTPRequest.Method.get.rawValue, path: CallersText(tool.path), error: error,
          project: arguments["project"].map(CallersText.init), token: token.name.rawValue),
        of: .failure(
          path: tool.path, project: nil, token: token.name.rawValue, isOfACount: isOfACount))
    }
    do {
      try check(arguments, of: tool)
      answer = try await run(tool.name, arguments, now: time)
    } catch {
      let refusal = APIError(of: error)
      if let cause = refusal.cause {
        await say(cause, isOfACount: false)
      }
      refused = refusal
      answer = ToolAnswer(
        status: refusal.status, body: refusal.body, contentType: "application/json",
        retryAfterSeconds: refusal.retryAfterSeconds)
    }
    do {
      try await service.countToolCall(
        tool: tool.name.rawValue, token: token.name, bytes: answer.body.count, now: time)
    } catch is DatabaseLost {
      // the journal says it once, as it was found
    } catch {
      await say("not counted: \(error)", isOfACount: true)
    }
    // after the count, whose write may be the first to find it: nothing that is read is news from then on, and a refusal, which
    // is JSON, tells of nothing that was read
    if refused == nil, let lost = service.databaseLost {
      answer.body = Data("\(lost.told)\n".utf8) + answer.body
    }
    let called = ToolCalled(
      tool, arguments, token: token.name, took: ContinuousClock.now - started, refused: refused,
      bytes: answer.body.count)
    await callersLines.say(
      called, of: .tool(tool.name, outcome: called.outcome, token: called.token))
    return answer
  }

  /// Refuses an argument the tool does not take, one given twice or empty, a required one left out and a value of the
  /// wrong kind, each with what it takes.
  func check(_ arguments: Arguments, of tool: Tool) throws(APIError) {
    for argument in arguments.all where tool.parameter(named: argument.name) == nil {
      let taken = tool.parameters.map(\.name).joined(separator: ", ")
      throw .parameter(
        .illegal, shownArgument(argument.name),
        "\(tool.name.rawValue) takes no \(shownArgument(argument.name))"
          + (taken.isEmpty ? "; it takes no arguments" : "; it takes \(taken)"))
    }
    for (index, argument) in arguments.all.enumerated()
    where arguments.all[..<index].contains(where: { $0.name == argument.name }) {
      throw .parameter(
        .illegal, argument.name,
        "\(argument.name) is given twice: give it once, as one of the two would be left out")
    }
    for parameter in tool.parameters {
      let given = arguments[parameter.name]
      if parameter.isRequired, given?.isEmpty != false {
        throw .parameter(
          .required, parameter.name,
          "\(tool.name.rawValue): \(parameter.name) is required: \(parameter.help)\(parameter.taken)"
        )
      }
      guard let value = given else { continue }
      guard !value.isEmpty else {
        throw .parameter(
          .invalid, parameter.name,
          "\(parameter.name) is given empty, which asks for nothing: give it a value or leave it out: \(parameter.help)"
            + parameter.taken)
      }
      let shown = shownArgument(value)
      switch parameter.kind {
      case .integer where Int64(value) == nil:
        throw .parameter(
          .invalid, parameter.name,
          "\(parameter.name) is \(shown), not a whole number: \(parameter.help)")
      case .count(let range) where Int(value).map(range.contains) != true:
        throw .parameter(
          .invalid, parameter.name,
          "\(parameter.name) is \(shown), not a whole number from \(range.lowerBound) to \(range.upperBound): "
            + parameter.help)
      case .time where time(shown: value) == nil:
        throw .parameter(
          .invalid, parameter.name,
          "\(parameter.name) is \(shown), not a time as every answer writes one, in UTC: 2026-12-23T08:00:00Z, or with "
            + "milliseconds 2026-12-23T08:00:00.120Z")
      case .text, .integer, .count, .time:
        break
      }
    }
  }

  func run(_ name: ToolName, _ arguments: Arguments, now: Timestamp) async throws -> ToolAnswer {
    switch name {
    case .groups: return .lines(try await groups(arguments, now: now))
    case .report: return .lines(try await report(arguments))
    case .status:
      let slug = arguments["project"]
      do {
        return .lines(statusText(try await service.status(slug: slug, now: now), of: slug))
      } catch {
        throw words(
          error, narrower: slug == nil ? ["--project <slug>, which reads that project alone"] : [])
      }
    }
  }

  /// `narrower` is what a call read past the time limit may be asked with to read less, each an argument with its value.
  func words(_ refusal: QueryRefusal, narrower: [String]) -> APIError {
    switch refusal {
    case .noProject(let slug):
      APIError(
        status: .notFound, code: .notFound,
        detail: "no project is named \(shownArgument(slug)): vigil status lists them",
        parameter: "project")
    case .noService(let name, let project, let services):
      APIError(
        status: .notFound, code: .notFound,
        // a server's key may have named any number of them
        detail: "\(project) has no service \(shownArgument(name)): "
          + (services.isEmpty
            ? "it has none yet" : "it has \(list(services, atMost: maxFieldBytes))"),
        parameter: "service")
    case .outOfRetention(let keptFrom):
      .parameter(
        .outOfRetention, "to",
        "the window ends before \(shown(keptFrom)), where the kept \(keptDays) days start: nothing older is kept"
      )
    case .fromAfterTo(let window, let isToLeftOut):
      .parameter(
        .invalid, "from",
        "from \(shown(window.from)) is after "
          + (isToLeftOut
            ? "\(shown(window.to)), where the window ends as to was left out: give an earlier --from"
            : "to \(shown(window.to))"))
    case .databaseLost(let lost):
      APIError(lost)
    case .storage(let error):
      .unexpected(cause: error)
    case .timedOut:
      APIError(
        status: .gatewayTimeout, code: .queryTimeout,
        detail:
          "the question took past \(queryTimeLimit) and was stopped, and asking it again unchanged takes as long: "
          + (narrower.isEmpty
            ? "no argument of it reads less"
            : "ask it with \(narrower.joined(separator: ", or with "))"))
    case .neverRan:
      APIError(
        status: .serviceUnavailable, code: .busy,
        detail:
          "other reads held the database for \(queryTimeLimit), so this one did not run: ask it again after "
          + "meta.retry_after_seconds", retryAfterSeconds: Int(queryTimeLimit.components.seconds))
    case .noGroup(let group, let project, let service):
      APIError(
        status: .notFound, code: .notFound,
        detail:
          "\(project)'s \(service) has no group \(group.rawValue), and one goes "
          + "once no count of its events is left: vigil groups --project \(project) --service \(service) lists them",
        parameter: "group")
    }
  }
}

struct ToolCalled: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "tool"
  var tool: String
  var token: String
  var durationMs: Int64
  var outcome: String
  /// The answer's, a refusal's too.
  var bytes: Int
  /// What a refused call was told, in vigil's own words, each text of the caller's in them cut where it is quoted.
  var detail: String?
  var parameter: String?
  /// These four of a `QUERY_TIMEOUT` and a `BUSY` alone, for which the database had no time: each as it was given, and nil
  /// where it was left out.
  var project: CallersText?
  var service: CallersText?
  var from: CallersText?
  var to: CallersText?
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
    durationMs += earlier.durationMs
    bytes += earlier.bytes
  }

  init(
    _ tool: Tool, _ arguments: Arguments, token: TokenName, took duration: Duration,
    refused: APIError?, bytes: Int
  ) {
    self.tool = tool.name.rawValue
    self.token = token.rawValue
    durationMs =
      duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000
    outcome = refused?.code.rawValue ?? "ok"
    self.bytes = bytes
    guard let refused else { return }
    detail = refused.detail
    parameter = refused.parameter
    if [.queryTimeout, .busy].contains(refused.code) {
      func given(_ name: String) -> CallersText? { arguments[name].map(CallersText.init) }
      (project, service) = (given("project"), given("service"))
      (from, to) = (given("from"), given("to"))
    }
  }

  enum CodingKeys: String, CodingKey {
    case msg, tool, token, outcome, bytes, detail, parameter, project, service, from, to,
      calls
    case durationMs = "duration_ms"
  }
}
