import AgentAnswers
import Domain
import HTTPTypes
import Service
import Tools

extension Routes {
  /// The five queries, each the text it answers.
  func query(_ name: QueryName, _ arguments: Arguments, now: Timestamp) async throws -> String {
    do {
      switch name {
      case .groups:
        let window = try askedWindow(arguments, now: now, by: .servers)
        let skip = arguments.number("skip") ?? 0
        guard let group = arguments.number("group") else {
          return try await service.groups(
            slug: arguments["project"] ?? "", service: arguments["service"] ?? "", window: window,
            skip: skip
          ).text
        }
        return try await service.group(
          GroupID(rawValue: Int64(group)), slug: arguments["project"] ?? "",
          service: arguments["service"] ?? "", window: window, skip: skip
        ).text
      case .operations:
        let window = try askedWindow(arguments, now: now, by: .servers)
        guard let operation = arguments["name"] else {
          return try await service.operations(
            slug: arguments["project"] ?? "", service: arguments["service"] ?? "", window: window,
            skip: arguments.number("skip") ?? 0
          ).text
        }
        guard arguments["skip"] == nil else {
          throw APIError.parameter(
            .illegal, "skip",
            "skip leaves out the first operations of the list, and name asks for one")
        }
        return try await service.operation(
          operation, slug: arguments["project"] ?? "", service: arguments["service"] ?? "",
          window: window
        ).text
      case .trace:
        return try await service.trace(try askedTrace(arguments), slug: arguments["project"] ?? "")
          .text
      case .logs:
        return try await service.logs(
          slug: arguments["project"] ?? "", service: arguments["service"] ?? "",
          window: try askedWindow(arguments, now: now, by: .instances),
          severity: arguments["severity"].flatMap(Severity.init(rawValue:)),
          instance: arguments["instance"], attribute: try askedAttribute(arguments),
          holds: arguments["text"], skip: arguments.number("skip") ?? 0,
          limit: arguments.number("limit") ?? defaultLogsPage
        ).text
      case .event:
        let id = arguments.number("id") ?? 0
        guard
          let event = try await service.event(
            ReportID(rawValue: Int64(id)), skip: arguments.number("skip") ?? 0)
        else {
          throw APIError(
            status: .notFound, code: .notFound,
            detail:
              "no event has the id \(id): groups --group lists a group's, and trace a trace's",
            parameter: "id")
        }
        return event.text
      }
    } catch let refusal as QueryRefusal {
      throw words(refusal, narrower: narrower(name, arguments, now: now))
    }
  }

  /// What reads less than the query as it was asked: the last quarter of its window, and what leaves out most of its rows.
  private func narrower(_ name: QueryName, _ arguments: Arguments, now: Timestamp) -> [String] {
    let clock: WindowClock
    var narrower: [String] = []
    switch name {
    case .trace, .event: return []
    case .groups: clock = .servers
    case .operations:
      clock = .servers
      if arguments["name"] == nil {
        narrower.append("--name <an operation's name>, which reads that one alone")
      }
    case .logs:
      clock = .instances
      if arguments["severity"] == nil {
        narrower.append("--severity warn, which reads the lines at or above it alone")
      }
    }
    // a window that was refused is worded by its own refusal
    guard let window = try? askedWindow(arguments, now: now, by: clock) else { return narrower }
    let quarter = (window.to.rawValue - window.from.rawValue) / 4
    let from = Timestamp(clampingMilliseconds: window.to.adding(-quarter).milliseconds)
    return ["--from \(shown(from)), the last quarter of its window"] + narrower
  }

  /// The window `from` and `to` ask for, each checked by the tool table to be a time.
  private func askedWindow(
    _ arguments: Arguments, now: Timestamp, by clock: WindowClock
  ) throws(QueryRefusal) -> Window {
    try window(
      from: arguments["from"].flatMap { time(shown: $0) },
      to: arguments["to"].flatMap { time(shown: $0) }, now: now, by: clock)
  }

  private func askedTrace(_ arguments: Arguments) throws(APIError) -> String {
    let id = arguments["id"] ?? ""
    guard id.utf8.count == 32,
      id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else {
      throw .parameter(
        .invalid, "id",
        "id is \(shownArgument(id)), not a trace's: 32 lowercase hex digits, as logs, groups --group and operations --name name one"
      )
    }
    return id
  }

  /// `key=value`, split at the first equals sign.
  private func askedAttribute(_ arguments: Arguments) throws(APIError) -> Attribute? {
    guard let given = arguments["attr"] else { return nil }
    guard let equals = given.firstIndex(of: "="), equals != given.startIndex else {
      throw .parameter(
        .invalid, "attr",
        "attr is \(shownArgument(given)), not <key>=<value>: the attribute's key as a line of logs shows it, an equals sign, and the "
          + "whole of its value")
    }
    return Attribute(
      key: String(given[..<equals]), value: String(given[given.index(after: equals)...]))
  }
}

/// The tools that read further than `status` and a brief.
enum QueryName {
  case groups, operations, trace, logs, event
}

extension Arguments {
  /// The whole number given for `name`, which the tool table held to its bounds; nil when none was.
  fileprivate func number(_ name: String) -> Int? {
    self[name].flatMap { Int($0) }
  }
}
