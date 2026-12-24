import AgentAnswers
import Domain
import HTTPTypes
import Service
import Tools

extension Routes {
  /// A query of a service in a window, the text it answers. One that ran past its time is told what reads less of the
  /// window it read.
  func query(_ name: WindowedQuery, _ arguments: Arguments, now: Timestamp) async throws -> String {
    let clock: WindowClock =
      switch name {
      case .groups, .operations: .servers
      case .logs: .instances
      }
    let window: Window
    do {
      window = try askedWindow(arguments, now: now, by: clock)
    } catch {
      throw words(error, narrower: [])
    }
    do {
      return try await answer(name, arguments, in: window)
    } catch QueryRefusal.timedOut {
      throw words(.timedOut, narrower: narrower(name, arguments, than: window, now: now))
    } catch let refusal as QueryRefusal {
      throw words(refusal, narrower: [])
    }
  }

  private func answer(_ name: WindowedQuery, _ arguments: Arguments, in window: Window) async throws
    -> String
  {
    let (slug, service) = (arguments["project"] ?? "", arguments["service"] ?? "")
    let skip = arguments.number("skip") ?? 0
    switch name {
    case .groups:
      guard let group = arguments.number("group") else {
        return try await self.service.groups(
          slug: slug, service: service, window: window, skip: skip
        ).text
      }
      return try await self.service.group(
        GroupID(rawValue: Int64(group)), slug: slug, service: service, window: window, skip: skip
      ).text
    case .operations:
      guard let operation = arguments["name"] else {
        return try await self.service.operations(
          slug: slug, service: service, window: window, skip: skip
        ).text
      }
      guard arguments["skip"] == nil else {
        throw APIError.parameter(
          .illegal, "skip",
          "skip leaves out the first operations of the list, and name asks for one")
      }
      return try await self.service.operation(
        operation, slug: slug, service: service, window: window
      ).text
    case .logs:
      return try await self.service.logs(
        slug: slug, service: service, window: window, severity: askedSeverity(arguments),
        instance: arguments["instance"], attribute: try askedAttribute(arguments),
        holds: arguments["text"], skip: skip, limit: arguments.number("limit") ?? defaultLogsPage
      ).text
    }
  }

  func trace(_ arguments: Arguments) async throws -> String {
    let id = try askedTrace(arguments)
    do {
      return try await service.trace(id, slug: arguments["project"] ?? "").text
    } catch {
      throw words(error, narrower: [])
    }
  }

  func report(_ arguments: Arguments) async throws -> String {
    let id = arguments.number("id") ?? 0
    let report: ReportAnswer?
    do {
      report = try await service.report(
        ReportID(rawValue: Int64(id)), skip: arguments.number("skip") ?? 0)
    } catch {
      throw words(error, narrower: [])
    }
    guard let report else {
      throw APIError(
        status: .notFound, code: .notFound,
        detail: "no report has the id \(id): groups --group lists a group's, and trace a trace's",
        parameter: "id")
    }
    return report.text
  }

  /// What reads less than the query as it was asked: the last quarter of its window, and what leaves out most of its rows.
  /// Counts are read from the first kept time on, and lines from the window's own start, as their clocks may stand behind.
  /// A window that has begun and ends later than now holds nothing past now, so its quarter is of what came before. A skip
  /// counts the rows of the call it was given with, so none goes with a call that reads others.
  private func narrower(
    _ name: WindowedQuery, _ arguments: Arguments, than window: Window, now: Timestamp
  ) -> [String] {
    let (start, isCut) =
      switch name {
      case .groups, .operations: (window.first, window.keptFrom != nil)
      case .logs: (window.from, false)
      }
    let end = start < now ? min(window.to, now) : window.to
    let quarter = (end.rawValue - start.rawValue) / 4
    let from = Timestamp(clampingMilliseconds: end.adding(-quarter).milliseconds)
    var narrower = [
      "--from \(shown(from)), the last quarter of its window\(isCut ? "'s kept days" : "")"
    ]
    switch name {
    case .groups: break
    case .operations:
      if arguments["name"] == nil {
        narrower.append("--name <an operation's name>, which reads that one alone")
      }
    case .logs:
      if (askedSeverity(arguments) ?? .info) < .warn {
        narrower.append("--severity warn, which reads the lines at or above it alone")
      }
    }
    return arguments["skip"] == nil ? narrower : narrower.map { "\($0), without --skip" }
  }

  /// The least severity asked for, a word the tool table takes; nil of a call for every line.
  private func askedSeverity(_ arguments: Arguments) -> Severity? {
    arguments["severity"].flatMap(Severity.init(rawValue:))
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

  /// `key=value`, split at the first equals sign, by scalars: a value may begin with a combining mark.
  private func askedAttribute(_ arguments: Arguments) throws(APIError) -> Attribute? {
    guard let given = arguments["attr"] else { return nil }
    let scalars = given.unicodeScalars
    guard let equals = scalars.firstIndex(of: "="), equals != scalars.startIndex else {
      let wanted =
        "not <key>=<value>: the attribute's key as a line of logs shows it, an equals sign, and the whole of its value"
      var refusal = APIError.parameter(
        .invalid, "attr", "attr is \(shownArgument(given)), \(wanted)")
      refusal.detailInTheJournal = "attr is \(wanted)"
      throw refusal
    }
    return Attribute(
      key: String(scalars[..<equals]), value: String(scalars[scalars.index(after: equals)...]))
  }
}

/// The queries of a service in a window.
enum WindowedQuery {
  case groups, operations, logs
}

extension Arguments {
  /// The whole number given for `name`, which the tool table held to its bounds; nil when none was.
  fileprivate func number(_ name: String) -> Int? {
    self[name].flatMap { Int($0) }
  }
}
