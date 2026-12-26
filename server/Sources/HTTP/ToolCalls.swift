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

  static func markdown(_ text: String) -> ToolAnswer {
    ToolAnswer(body: Data(text.utf8), contentType: "text/markdown; charset=utf-8")
  }
}

/// The most bytes of an agent's call, a verb's body or a request of MCP's: past any text the tool table takes, so that
/// table's limit is what refuses one.
let agentCallLimitBytes = 1 << 20

extension Routes {
  /// A query's arguments are the URL's query; a verb's are its body, one JSON object as MCP's tools/call takes, so
  /// a text is bounded by the tool table and never by what a URL carries. `answer` makes the call's answer of them, while
  /// the body's room is held.
  func withArguments(
    of tool: Tool, in request: Request, on connection: CallersConnection,
    _ answer: (Arguments) async -> ToolAnswer
  ) async throws -> ToolAnswer {
    let query = request.parameters.map { Arguments.Argument(name: $0.name, value: $0.value) }
    guard tool.method == .post else { return await answer(Arguments(query)) }
    guard query.isEmpty else {
      throw APIError.parameter(
        .illegal, shownArgument(query[0].name),
        "POST \(tool.path) takes its parameters as the body's JSON object, not in the URL")
    }
    return try await withBody(
      of: request, on: connection, upTo: agentCallLimitBytes, owner: .keyed,
      pastLimit:
        "the body is past \(agentCallLimitBytes) bytes, more than any \(tool.name.rawValue) holds"
    ) { sent in
      guard !sent.isEmpty else { return await answer(Arguments([])) }
      let read = try readCallersJSON(CallArguments.self, of: sent) { why in
        APIError(
          status: .badRequest, code: .invalid,
          detail:
            "\(why): POST \(tool.path) takes one JSON object of its parameters, each a string, a number, true "
            + "or false, as `vigil \(tool.name.rawValue)` sends it, \(howJSONIsRead)")
      }
      return await answer(read.arguments)
    }
  }

  /// Runs a tool for a token, from the API's route or MCP's tools/call alike, and counts the call.
  func call(_ tool: Tool, _ arguments: Arguments, token: APIToken) async -> ToolAnswer {
    let started = ContinuousClock.now
    let time = clock()
    var answer: ToolAnswer
    var refused: APIError?
    func say(_ error: String, isOfACount: Bool) async {
      await callersLines.say(
        Unexpected(
          method: tool.method.rawValue, path: CallersText(tool.path), error: error,
          project: arguments["project"].map(CallersText.init), token: token.name.rawValue),
        of: .failure(
          path: tool.path, project: nil, token: token.name.rawValue, isOfACount: isOfACount))
    }
    do {
      try check(arguments, of: tool)
      answer = try await run(tool.name, arguments, token: token.name, now: time)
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
    // a verb that wrote counted itself in its own transaction; a refused one wrote nothing
    if tool.method == .get || refused != nil {
      do {
        try await service.countToolCall(
          tool: tool.name.rawValue, token: token.name, bytes: answer.body.count, now: time)
      } catch is DatabaseLost {
        // the journal says it once, as it was found
      } catch {
        await say("not counted: \(error)", isOfACount: true)
      }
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
      case .prose(let limit) where value.utf8.count > limit:
        throw .parameter(
          .invalid, parameter.name,
          "\(parameter.name) is \(value.utf8.count) bytes, past the \(limit) a "
            + "\(tool.name.rawValue)'s \(parameter.name) holds: say it in fewer, and put what is longer "
            + "(a log, a diff) where the finding's fix is")
      case .prose where value.allSatisfy(\.isWhitespace):
        throw .parameter(
          .invalid, parameter.name,
          "\(parameter.name) holds spaces and line ends alone, which tell its reader nothing: give it in words: "
            + parameter.help)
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
      case .choice(let words) where !words.contains(value):
        throw .parameter(
          .invalid, parameter.name,
          "\(parameter.name) is \(shown), not \(words.joined(separator: ", ")): \(parameter.help)")
      case .flag where value != "true" && value != "false":
        throw .parameter(
          .invalid, parameter.name, "\(parameter.name) is \(shown), not true or false")
      case .text, .searched, .prose, .integer, .count, .time, .choice, .flag:
        break
      }
    }
  }

  func run(_ name: ToolName, _ arguments: Arguments, token: TokenName, now: Timestamp) async throws
    -> ToolAnswer
  {
    switch name {
    case .groups: return .lines(try await query(.groups, arguments, now: now))
    case .operations: return .lines(try await query(.operations, arguments, now: now))
    case .trace: return .lines(try await trace(arguments))
    case .logs: return .lines(try await query(.logs, arguments, now: now))
    case .report: return .lines(try await report(arguments))
    case .findings:
      return .lines(try await findings(arguments, now: now))
    case .brief:
      do {
        return .markdown(try await service.brief(arguments["id"] ?? "", now: now))
      } catch {
        throw words(error, narrower: [])
      }
    case .fix, .note, .dismiss, .reopen:
      return .lines(try await verb(name, arguments, token: token, now: now))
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
    case .tooLong(let window):
      .parameter(
        .invalid, "from",
        "the window from \(shown(window.from)) to \(shown(window.to)) is longer than the "
          + "\(maxLogsWindow / 3_600_000_000) hours one logs answer reads: give --to "
          + "\(shown(window.from.adding(maxLogsWindow))), or a later --from")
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
    case .noFinding(let id):
      APIError(
        status: .notFound, code: .notFound,
        detail:
          "no finding or setup item has the id \(shownArgument(id)): the findings tool lists them",
        parameter: "id")
    case .noGroup(let group, let project, let service):
      APIError(
        status: .notFound, code: .notFound,
        detail:
          "\(project)'s \(service) has no group \(group.rawValue), and one that no finding names goes "
          + "\(keptDays) days after its last event: vigil groups --project \(project) --service \(service) lists them",
        parameter: "group")
    case .noOperation(let name, let project, let service):
      APIError(
        status: .notFound, code: .notFound,
        detail:
          "\(project)'s \(service) has no operation \(shownArgument(name)): vigil operations --project \(project) --service "
          + "\(service) lists them", parameter: "name")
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
  /// What a refused call was told, in vigil's own words, each text of the caller's in them cut where it is quoted, and one
  /// that was searched for left out.
  var detail: String?
  var parameter: String?
  /// These four of a `QUERY_TIMEOUT` and a `BUSY` alone, for which the database had no time: each as it was given, and nil
  /// where it was left out.
  var project: CallersText?
  var service: CallersText?
  var from: CallersText?
  var to: CallersText?
  /// Of a refused call, the arguments given that search for a text, by name: the text itself is in no line.
  var searchedTextLeftOut: [String]?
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
    detail = refused.detailInTheJournal ?? refused.detail
    parameter = refused.parameter
    if [.queryTimeout, .busy].contains(refused.code) {
      func given(_ name: String) -> CallersText? { arguments[name].map(CallersText.init) }
      (project, service) = (given("project"), given("service"))
      (from, to) = (given("from"), given("to"))
    }
    let searched = tool.parameters.filter { $0.kind == .searched && arguments[$0.name] != nil }
    if !searched.isEmpty { searchedTextLeftOut = searched.map(\.name) }
  }

  enum CodingKeys: String, CodingKey {
    case msg, tool, token, outcome, bytes, detail, parameter, project, service, from, to,
      calls
    case durationMs = "duration_ms"
    case searchedTextLeftOut = "searched_text_left_out"
  }
}
