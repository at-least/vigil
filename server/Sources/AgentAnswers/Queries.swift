public import Domain
import Findings

/// The groups one `groups` answer lists: a guess, measured on no app.
public let maxGroupRows = 50
/// The reports of a group one `groups --group` answer lists: a guess, measured on no app.
public let maxGroupReportRows = 20
/// The operations one `operations` answer lists: a guess, measured on no app.
public let maxOperationRows = 30
/// The releases an answer counts a group's events or an operation's runs by where it lists many, the newest: a guess,
/// measured on no app.
public let maxReleasesInARow = 3
/// Those it does of the one group or operation it was asked: a guess, measured on no app.
public let maxReleasesOfOne = 10
/// The hours an answer counts the one group or operation by: a guess, measured on no app.
public let maxHourRows = 7 * 24
/// The reasons an operation's problems are counted by: a guess, measured on no app.
public let maxReasonRows = 10

extension Answer {
  /// An answer of a query of a service, its head line repeating the window and the rest it was asked.
  init(
    _ tool: String, _ of: ServiceWindow, _ asked: [Asked] = [],
    partial: (_ keptFrom: Timestamp) -> String = {
      "partial: nothing older than \(shown($0)) is kept"
    }
  ) {
    self.init(
      tool,
      [
        .own("project", of.project), .own("service", of.service),
        .own("from", shown(of.window.from)), .own("to", shown(of.window.to)),
      ] + asked)
    if let keptFrom = of.window.keptFrom {
      remark(partial(keptFrom))
    }
  }

  /// The releases of `ids`, those the tables after it name.
  mutating func add(_ releases: [QueriedRelease], of ids: [ReleaseID]) {
    let named = releases.filter { ids.contains($0.id) }
    let count = named.count
    add(
      "releases", named,
      [
        .own("r") { String($0.id.rawValue) },
        .untrusted("release") { releaseText(version: $0.version, build: $0.build) },
      ]
    ) { "\($0) of \(count) releases shown" }
  }
}

/// A service's call again with one more argument, as an answer's last line names it.
private func call(_ tool: String, _ of: ServiceWindow, _ more: String) -> String {
  "vigil \(tool) --project \(of.project) --service \(of.service) --from \(shown(of.window.from)) "
    + "--to \(shown(of.window.to)) \(more)"
}

/// `12`, or `12+` where an hour's cap was reached.
private func shown(_ installs: GroupInstalls) -> String {
  atLeast(String(installs.installs), installs.isAtLeast)
}

private func groupColumns(of kind: ServiceKind, releases limit: Int) -> [Column<QueriedGroup>] {
  let instances = kind == .app ? "installs" : "processes"
  return [
    .own("id") { String($0.id.rawValue) }, .own("outcome") { $0.outcome.rawValue },
    .own("events") { shown(problems: $0.events) }, .own(instances) { shown($0.installs) },
    .own(
      "events/\(instances)@r",
      each: { group in
        group.byRelease.prefix(limit).map {
          "\(shown(problems: $0.events))/\(shown($0.installs))@\($0.release.rawValue)"
        } + (group.byRelease.count > limit ? ["older"] : [])
      }, atMost: maxFieldBytes),
    .untrusted("title") { $0.title },
  ]
}

/// What `groups` answers: a service's groups with events in the window, most events first. Of each the store reads one
/// release more than is shown, which tells that there are older ones.
public struct GroupsAnswer: Sendable {
  public var of: ServiceWindow
  public var releases: [QueriedRelease]
  /// A page of those with events in the window.
  public var groups: Listed<QueriedGroup>
  /// How many groups come before the given ones.
  public var skipped: Int

  public init(
    of: ServiceWindow, releases: [QueriedRelease], groups: Listed<QueriedGroup>, skipped: Int
  ) {
    self.of = of
    self.releases = releases
    self.groups = groups
    self.skipped = skipped
  }

  public var text: String {
    fitting(groups.rows.count) { answer(Array(groups.rows.prefix($0))) }
  }

  private func answer(_ shownGroups: [QueriedGroup]) -> Answer {
    var answer = Answer("groups", of, skipped > 0 ? [.own("skip", String(skipped))] : [])
    if groups.rows.isEmpty {
      answer.remark(
        skipped == 0
          ? "no data: no group of the service has an event of its production in the window, and vigil status counts the "
            + "errors that joined none"
          : "no data past the groups skipped")
    } else {
      answer.remark(
        "--group <id> has one's reports, each read by vigil report, and its events by hour")
      answer.remark(atLeastLegend)
    }
    answer.add(
      releases,
      of: shownGroups.flatMap { $0.byRelease.prefix(maxReleasesInARow).map(\.release) })
    let (of, skipped, count) = (of, skipped, groups.count)
    answer.add(
      "groups", shownGroups, groupColumns(of: of.kind, releases: maxReleasesInARow),
      isCut: skipped + shownGroups.count < count
    ) {
      "\($0) of \(count) groups shown, those with most events first"
    } next: {
      call("groups", of, "--skip \(skipped + $0)")
    }
    return answer
  }
}

/// What `groups --group` answers: the group, its newest reports in the window and its count by hour. A later page, past
/// `skipped` reports, holds its reports alone.
public struct GroupAnswer: Sendable {
  public var of: ServiceWindow
  public var releases: [QueriedRelease]
  public var group: QueriedGroup
  public var reports: [GroupReport]
  public var skipped: Int
  /// More reports follow the given ones.
  public var isCut: Bool
  /// The newest first, one more than is shown where there are more.
  public var hours: [GroupHour]

  public init(
    of: ServiceWindow, releases: [QueriedRelease], group: QueriedGroup, reports: [GroupReport],
    skipped: Int, isCut: Bool, hours: [GroupHour]
  ) {
    self.of = of
    self.releases = releases
    self.group = group
    self.reports = reports
    self.skipped = skipped
    self.isCut = isCut
    self.hours = hours
  }

  public var text: String {
    fitting(reports.count) { answer(Array(reports.prefix($0))) }
  }

  private func answer(_ shownReports: [GroupReport]) -> Answer {
    let id = group.id.rawValue
    var answer = Answer(
      "groups", of,
      [.own("group", String(id))] + (skipped > 0 ? [.own("skip", String(skipped))] : []))
    if reports.isEmpty {
      answer.remark(
        skipped > 0
          ? "no data past the reports skipped"
          : group.events > 0
            ? "no report of its events in the window is stored: past the most a process sends of an error, and past what a "
              + "project stores in a day, only their count is"
            : "no data: no event of the group arrived in the window, and --from reaches back further"
      )
    } else {
      answer.remark("vigil report --id <report> reads one, its body where it is kept")
    }
    if skipped == 0 {
      answer.remark(atLeastLegend)
    }
    let ofGroup = skipped == 0 ? group.byRelease.prefix(maxReleasesOfOne).map(\.release) : []
    answer.add(releases, of: ofGroup + shownReports.map(\.release))
    if skipped == 0 {
      answer.add("group", [group], groupColumns(of: of.kind, releases: maxReleasesOfOne)) {
        "\($0) of 1 group shown"
      }
    }
    let (of, skipped) = (of, skipped)
    answer.add(
      "reports", shownReports,
      [
        .own("report") { String($0.id.rawValue) }, .own("happened") { $0.at.map(shown) },
        .own("arrived") { shown($0.receivedAt) },
        .own("r") { String($0.release.rawValue) },
        .own("body") { $0.isBodyKept ? "kept" : "gone" }, .own("instance") { $0.instance },
        .own("trace") { $0.traceID },
      ], isCut: isCut || shownReports.count < reports.count
    ) {
      "the newest \($0) reports shown" + (skipped > 0 ? " past those skipped" : "")
    } next: {
      call("groups", of, "--group \(id) --skip \(skipped + $0)")
    }
    answer.add(hours)
    return answer
  }
}

extension Answer {
  fileprivate mutating func add(_ hours: [GroupHour]) {
    add(
      "hours", Array(hours.prefix(maxHourRows)),
      [
        .own("hour") { shown(Timestamp(rawValue: $0.hour * 3_600_000_000)) },
        .own("events") { shown(problems: $0.events) },
      ], isCut: hours.count > maxHourRows
    ) { "the newest \($0) hours with events shown, and an earlier --to has those before" }
  }
}

/// An operation's runs in a window, by release or by hour.
public struct QueriedOperation: Equatable, Sendable {
  public var name: String
  /// The newest first.
  public var parts: [OperationPart]

  public init(name: String, parts: [OperationPart]) {
    self.name = name
    self.parts = parts
  }
}

/// The columns of an operation's runs, their rates of each origin's runs weighed as many as they stand for.
private func operationColumns<Row>(_ part: @escaping (Row) -> OperationPart) -> [Column<Row>] {
  func share(_ row: Row, _ of: (OperationPart.Origin) -> Sampled) -> String? {
    failureShare(
      of: part(row).origins.map { OriginRuns(count: $0.count, failed: of($0)) }
    ).map(percent)
  }
  return [
    .own("runs/sampled") { row in
      let origins = part(row).origins
      let sampled = origins.reduce(0) { $0 + $1.count.sampled.records }
      return sampled == 0
        ? "0"
        : shown(
          Counted(
            sampled: Sampled(records: sampled),
            estimated: Estimated(weight: origins.reduce(0) { $0 + $1.count.estimated.weight })))
    },
    .own("failed") { share($0, \.failed) }, .own("over_budget") { share($0, \.overBudget) },
    .own("p50") { part($0).durations.percentile(0.5).map(shownMilliseconds) },
    .own("p95") { part($0).durations.percentile(0.95).map(shownMilliseconds) },
    .own("problems") { shown(problems: part($0).problems.problems) },
  ]
}

private let operationWords =
  "failed and over_budget are shares of the runs, and problems counts every one, those of traces outside the sample too"

/// What `operations` answers: a service's operations by name and release, those with most problems first. Of each the
/// store reads one release more than is shown, which tells that there are older ones.
public struct OperationsAnswer: Sendable {
  public var of: ServiceWindow
  public var releases: [QueriedRelease]
  /// A page of those with a run or a problem in the window.
  public var operations: Listed<QueriedOperation>
  /// How many operations come before the given ones.
  public var skipped: Int

  public init(
    of: ServiceWindow, releases: [QueriedRelease], operations: Listed<QueriedOperation>,
    skipped: Int
  ) {
    self.of = of
    self.releases = releases
    self.operations = operations
    self.skipped = skipped
  }

  public var text: String {
    fitting(operations.rows.count) { answer(Array(operations.rows.prefix($0))) }
  }

  private func answer(_ shownOperations: [QueriedOperation]) -> Answer {
    var answer = Answer("operations", of, skipped > 0 ? [.own("skip", String(skipped))] : [])
    if operations.rows.isEmpty {
      answer.remark(
        skipped == 0
          ? "no data: no operation of the service's production arrived in the window"
          : "no data past the operations skipped")
    } else {
      answer.remark(operationWords)
      answer.remark(atLeastLegend)
      answer.remark("--name <name> has one by hour, with why it failed")
    }
    if shownOperations.contains(where: { $0.parts.count > maxReleasesInARow }) {
      answer.remark("of an operation its newest \(maxReleasesInARow) releases, and --name has more")
    }
    typealias Row = (name: String, part: OperationPart)
    let rows = shownOperations.flatMap { operation in
      operation.parts.prefix(maxReleasesInARow).map { (operation.name, $0) as Row }
    }
    answer.add(releases, of: rows.map { ReleaseID(rawValue: $0.part.part) })
    let (of, skipped, shown, count) = (of, skipped, shownOperations.count, operations.count)
    answer.add(
      "operations", rows,
      [.own("r") { String($0.part.part) }] + operationColumns { $0.part }
        + [.untrusted("name") { $0.name }], isCut: skipped + shown < count
    ) { _ in
      "\(shown) of \(count) operations shown, those with most problems first"
    } next: { _ in
      call("operations", of, "--skip \(skipped + shown)")
    }
    return answer
  }
}

/// What `operations --name` answers: one operation by release and by hour, and why its kept problems were ones. Each list
/// holds one more than is shown where there are more.
public struct OperationAnswer: Sendable {
  public var of: ServiceWindow
  public var name: String
  public var releases: [QueriedRelease]
  /// The newest first.
  public var byRelease: [OperationPart]
  /// The newest first.
  public var byHour: [OperationPart]
  /// Most first.
  public var reasons: [ProblemReason]

  public init(
    of: ServiceWindow, name: String, releases: [QueriedRelease], byRelease: [OperationPart],
    byHour: [OperationPart], reasons: [ProblemReason]
  ) {
    self.of = of
    self.name = name
    self.releases = releases
    self.byRelease = byRelease
    self.byHour = byHour
    self.reasons = reasons
  }

  public var text: String {
    var answer = Answer("operations", of, [.untrusted("name", name)])
    if byRelease.isEmpty {
      answer.remark(
        "no data: no run of the operation arrived in the window, and --from reaches back further")
    } else {
      answer.remark(operationWords)
      answer.remark(atLeastLegend)
    }
    if !reasons.isEmpty {
      answer.remark(
        "vigil trace --project \(of.project) --id <newest_trace> reads the newest of a reason")
    }
    answer.add(releases, of: byRelease.map { ReleaseID(rawValue: $0.part) })
    answer.add(
      "by_release", Array(byRelease.prefix(maxReleasesOfOne)),
      [.own("r") { String($0.part) }] + operationColumns { $0 },
      isCut: byRelease.count > maxReleasesOfOne
    ) { "the newest \($0) releases shown, and an earlier --to has those before" }
    answer.add(
      "problems", Array(reasons.prefix(maxReasonRows)),
      [
        .own("kept") { String($0.kept) },
        .own("outcome") { problemWord($0.outcome, isProblem: true) },
        .own("newest_trace") { $0.newestTraceID }, .untrusted("reason") { $0.reason },
      ], isCut: reasons.count > maxReasonRows
    ) { "the \($0) most frequent reasons shown" }
    answer.add(
      "by_hour", Array(byHour.prefix(maxHourRows)),
      [.own("hour") { shown(Timestamp(rawValue: $0.part * 3_600_000_000)) }]
        + operationColumns { $0 }, isCut: byHour.count > maxHourRows
    ) { "the newest \($0) hours with runs shown, and an earlier --to has those before" }
    return answer.text(atMost: maxAnswerBytes)
  }
}

/// How an operation ended, a slow one apart from one that ended ok within its budget.
public func problemWord(_ outcome: OperationOutcome, isProblem: Bool) -> String {
  switch outcome {
  case .failed: "failed"
  case .ok: isProblem ? "over_budget" : "ok"
  }
}
