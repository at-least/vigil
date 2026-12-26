public import Domain

/// The groups one `groups` answer lists: a guess, measured on no app.
public let maxGroupRows = 50
/// The reports of a group one `groups --group` answer lists: a guess, measured on no app.
public let maxGroupReportRows = 20
/// The releases an answer counts a group's events by where it lists many, the newest: a guess, measured on no app.
public let maxReleasesInARow = 3
/// Those it does of the one group it was asked: a guess, measured on no app.
public let maxReleasesOfOne = 10
/// The hours an answer counts the one group by: a guess, measured on no app.
public let maxHourRows = 7 * 24

extension Answer {
  /// An answer of a query of a service, its head line repeating the window and the rest it was asked.
  init(_ tool: String, _ of: ServiceWindow, _ asked: [Asked] = []) {
    self.init(
      tool,
      [
        .own("project", of.project), .own("service", of.service),
        .own("from", shown(of.window.from)), .own("to", shown(of.window.to)),
      ] + asked)
    if let keptFrom = of.window.keptFrom {
      remark("partial: nothing older than \(shown(keptFrom)) is kept")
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

/// How the counts of a service's groups are counted, for the head line of an answer that has some.
private func countedBy(_ kind: ServiceKind) -> String {
  let of =
    switch kind {
    case .app: "installs are those of its reports that are stored"
    case .server:
      "callers are those that the runs of its stored reports' traces were for: an error of no run has none"
    }
  return
    "events are counted by the whole hour in which they happened, the window's first and last too, and \(of)"
}

private func groupColumns(of kind: ServiceKind, releases limit: Int) -> [Column<QueriedGroup>] {
  let seenBy = kind == .app ? "installs" : "callers"
  return [
    .own("id") { String($0.id.rawValue) }, .own("outcome") { $0.outcome.rawValue },
    .own("events") { shown(problems: $0.events) }, .own(seenBy) { String($0.seenBy) },
    .own(
      "events/\(seenBy)@r",
      each: { group in
        group.byRelease.prefix(limit).map {
          "\(shown(problems: $0.events))/\($0.seenBy)@\($0.release.rawValue)"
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
          ? "no data: no group of the service has an event of its production in the window, and vigil status says "
            + "which errors joined none for want of a symbol file, and whether a day had made all its new groups"
          : "no data past the groups skipped")
    } else {
      answer.remark(
        "--group <id> has one's reports, each read by vigil report, and its events by hour")
      answer.remark(countedBy(of.kind))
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
            : "no data: no event of the group happened in the window, and --from reaches back further"
      )
    } else {
      answer.remark("vigil report --id <report> reads one, its body where it is kept")
    }
    if skipped == 0 {
      answer.remark(countedBy(of.kind))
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
        .own("report") { String($0.id.rawValue) }, .own("happened") { shown($0.at) },
        .own("arrived") { shown($0.receivedAt) },
        .own("r") { String($0.release.rawValue) },
        .own("body") { $0.isBodyKept ? "kept" : "none" }, .own("instance") { $0.instance },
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
