import AgentAnswers
import Domain
import HTTPTypes
import Service
import Tools

extension Routes {
  /// A service's groups in a window, or one of them, the text it answers. A query that ran past its time is told what reads less of
  /// the window it read.
  func groups(_ arguments: Arguments, now: Timestamp) async throws -> String {
    let window: Window
    do {
      window = try askedWindow(
        from: arguments["from"].flatMap { time(shown: $0) },
        to: arguments["to"].flatMap { time(shown: $0) }, now: now)
    } catch {
      throw words(error, narrower: [])
    }
    let (slug, service) = (arguments["project"] ?? "", arguments["service"] ?? "")
    let skip = arguments.number("skip") ?? 0
    do {
      guard let group = arguments.number("group") else {
        return try await self.service.groups(
          slug: slug, service: service, window: window, skip: skip
        ).text
      }
      return try await self.service.group(
        GroupID(rawValue: Int64(group)), slug: slug, service: service, window: window, skip: skip
      ).text
    } catch {
      throw words(error, narrower: [narrower(arguments, than: window, now: now)])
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
        detail:
          "no report has the id \(id): groups --group lists a group's, and a report is kept \(keptDays) days",
        parameter: "id")
    }
    return report.text
  }

  /// What reads less than the query as it was asked: the last quarter of its window, of its kept days where it began before them. A
  /// window that has begun and ends later than now holds nothing past now, so its quarter is of what came before. A skip
  /// counts the rows of the call it was given with, so none goes with a call that reads others.
  private func narrower(_ arguments: Arguments, than window: Window, now: Timestamp) -> String {
    let start = window.first
    let end = start < now ? min(window.to, now) : window.to
    let quarter = (end.rawValue - start.rawValue) / 4
    let from = Timestamp(clampingMilliseconds: end.adding(-quarter).milliseconds)
    return
      "--from \(shown(from)), the last quarter of its window\(window.keptFrom != nil ? "'s kept days" : "")"
      + (arguments["skip"] == nil ? "" : ", without --skip")
  }
}

extension Arguments {
  /// The whole number given for `name`, which the tool table held to its bounds; nil when none was.
  fileprivate func number(_ name: String) -> Int? {
    self[name].flatMap { Int($0) }
  }
}
