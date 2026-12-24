public import Domain
public import Findings
import Verify

/// The most bytes of the status of every project, as each session reads it first: a guess, measured on no app.
public let maxStatusBytes = 2 << 10

/// What the status tool answers.
public struct ServerStatus: Sendable {
  public var lines: [StatusLine]
  /// By slug.
  public var projects: [ProjectStatus]
  /// How many releases of the projects' services were not read for a gap, past the `maxReleasesRead` newest of each kind.
  public var releasesUnread: Int

  public init(lines: [StatusLine], projects: [ProjectStatus], releasesUnread: Int) {
    self.lines = lines
    self.projects = projects
    self.releasesUnread = releasesUnread
  }
}

public struct ProjectStatus: Sendable {
  public var slug: String
  /// By name.
  public var services: [ServiceStatus]

  public init(slug: String, services: [ServiceStatus]) {
    self.slug = slug
    self.services = services
  }
}

public struct ServiceStatus: Sendable {
  public var name: String
  public var kind: ServiceKind
  /// Its newest deploy, nil of a service with none.
  public var newest: ComparedDeploy?
  /// Its open findings by rule.
  public var open: [(rule: String, count: Int)]

  public init(
    name: String, kind: ServiceKind, newest: ComparedDeploy?, open: [(rule: String, count: Int)]
  ) {
    self.name = name
    self.kind = kind
    self.newest = newest
    self.open = open
  }
}

/// A deploy, beside the time before it where that is kept.
public struct ComparedDeploy: Sendable {
  /// What a side of the deploy held: the service's other releases before it, its own after.
  public struct Side: Sendable {
    public var exposure: Exposure
    public var errors: WholeCount
    /// Of the operations' runs, those that failed or passed their budget; nil of no run.
    public var failed: Double?

    public init(exposure: Exposure, errors: WholeCount, failed: Double?) {
      self.exposure = exposure
      self.errors = errors
      self.failed = failed
    }
  }
  public struct Comparison: Sendable {
    public var before: Side
    public var after: Side
    public var moved: [MovedOperation]
    /// Its operations were read: of services past what one answer reads, `failed` and `moved` say nothing.
    public var areOperationsRead: Bool

    public init(before: Side, after: Side, moved: [MovedOperation], areOperationsRead: Bool) {
      self.before = before
      self.after = after
      self.moved = moved
      self.areOperationsRead = areOperationsRead
    }
  }
  public var id: DeployID
  public var version: String
  public var build: String
  public var watched: WatchedDeploy
  /// When the deploy before it was, where the time compared with holds it.
  public var previousWithin: Timestamp?
  public var verification: Verification
  /// Where the days that the tools read begin: they refuse a time that ends before it.
  public var keptFrom: Timestamp
  /// Nil where the counts of the time before it are no longer kept, or not all of them.
  public var comparison: Comparison?

  public init(
    id: DeployID, version: String, build: String, watched: WatchedDeploy,
    previousWithin: Timestamp?, verification: Verification, keptFrom: Timestamp,
    comparison: Comparison?
  ) {
    self.id = id
    self.version = version
    self.build = build
    self.watched = watched
    self.previousWithin = previousWithin
    self.verification = verification
    self.keptFrom = keptFrom
    self.comparison = comparison
  }
}

/// The status as text: of every project at most `maxStatusBytes`, those with the most to say past it one line each,
/// which names the call that reads one whole; of the one project `asked` names, at most `maxAnswerBytes`.
public func statusText(_ status: ServerStatus, of asked: String?) -> String {
  guard asked == nil else {
    return statusAnswer(status, asked: asked, shortened: []).text(atMost: maxAnswerBytes)
  }
  // the bytes a project takes, by which the longest are shortened first, so the fewest are
  let sizes = status.projects.map { project in
    let alone = ServerStatus(
      lines: status.lines.filter { $0.project == project.slug }, projects: [project],
      releasesUnread: 0)
    return (
      project.slug, statusAnswer(alone, asked: nil, shortened: []).text(atMost: .max).utf8.count
    )
  }
  let longest = sizes.sorted { ($1.1, $0.0) < ($0.1, $1.0) }.map(\.0)
  for shortened in 0..<longest.count {
    let text = statusAnswer(status, asked: nil, shortened: Array(longest.prefix(shortened)))
      .text(atMost: .max)
    if text.utf8.count <= maxStatusBytes { return text }
  }
  return statusAnswer(status, asked: nil, shortened: longest).text(atMost: maxStatusBytes)
}

private func statusAnswer(_ status: ServerStatus, asked: String?, shortened: [String]) -> Answer {
  var answer = Answer("status", asked.map { [.own("project", $0)] } ?? [])
  let whole = status.projects.filter { !shortened.contains($0.slug) }
  let services = whole.flatMap { project in project.services.map { (project.slug, $0) } }
  let lines = status.lines.filter { $0.project.map { !shortened.contains($0) } ?? true }
  if status.projects.isEmpty {
    answer.remark("no data: no project exists, and vigil-admin project create <slug> makes one")
  }
  if services.contains(where: { $0.1.newest?.comparison != nil }) {
    answer.remark(
      "a>b: b is the last of its newest deploy's window, \(comparedHours) hours at most, and a as long just before the "
        + "deploy, where the verdict is of the whole window; 40/10 is an estimate of 40 from 10 sampled"
    )
    answer.remark(atLeastLegend)
  }
  let unkept = services.filter { $0.1.newest.map { $0.comparison == nil } ?? false }.count
  if unkept > 0 {
    answer.remark(
      "not_kept: the time before the newest deploy of \(counted(unkept, "service")) is older than the counts kept, so "
        + "nothing is compared")
  }
  let unread = services.filter { $0.1.newest?.comparison?.areOperationsRead == false }.count
  if unread > 0 {
    answer.remark(
      "unread: too many operations to read at once, so those of \(counted(unread, "service")) are not compared"
        + (asked == nil ? ", and vigil status --project <project> reads one project's" : ""))
  }
  if let words = unreadReleasesWords(status.releasesUnread) {
    answer.remark(words)
  }
  // of every project these are never cut, as a project past the bound is a line of its own instead
  let unshown = ", and no call answers the rest"
  answer.add(
    "standing", lines.map { StandingLine($0, areReleasesUnread: status.releasesUnread > 0) },
    [
      .own("line") { $0.name }, .own("project") { $0.place?.project },
      .own("service") { $0.place?.service },
      .untrusted("names", each: { $0.names }, atMost: maxFieldBytes),
    ], sentence: (name: "what", words: { $0.words })
  ) {
    "\($0) of \(lines.count) standing lines shown" + unshown
  }
  answer.add(
    "services", services,
    [
      .own("project") { $0.0 }, .own("service") { $0.1.name },
      .untrusted("release") {
        $0.1.newest.map { releaseText(version: $0.version, build: $0.build) }
      },
      .own("deployed") { $0.1.newest.map { shown($0.watched.at) } },
      .own("verdict") { $0.1.newest.map { verdictWord($0.verification) } },
      .own("sessions_or_roots/sampled") {
        sides($0.1.newest) {
          $0.exposure.units.estimated.weight > 0 ? shown($0.exposure.units) : nil
        }
      },
      .own("crashed") { service in
        service.1.kind == .server
          ? nil
          : sides(service.1.newest) {
            share($0.exposure.crashed.estimated.weight, of: $0.exposure.units)
          }
      },
      .own("errors_per_session_or_root") {
        sides($0.1.newest) { side in
          let errors = side.errors.problems
          let units = side.exposure.units.estimated.weight
          // none sampled has no rate, and its errors came all the same
          return units > 0
            ? percent(Double(errors) / units, ofProblems: errors)
            : errors > 0 ? "\(shown(problems: errors))_errors" : nil
        }
      },
      .own("failed_or_over_budget") { service in
        service.1.newest?.comparison?.areOperationsRead == false
          ? "unread" : sides(service.1.newest) { $0.failed.map(percent) }
      },
      .own("open_findings") {
        $0.1.open.isEmpty ? nil : ruleCounts($0.1.open)
      },
    ],
    sentence: (
      name: "verdict_why",
      words: { service in
        service.1.newest.map {
          deployWords($0, project: service.0, service: service.1.name)
        } ?? "-"
      }
    )
  ) { "\($0) of \(services.count) services shown" + unshown }
  let moved = services.flatMap { service in
    (service.1.newest?.comparison?.moved ?? []).map {
      (project: service.0, service: service.1.name, $0)
    }
  }
  answer.add(
    "moved_most", moved,
    [
      .own("project") { $0.project }, .own("service") { $0.service },
      .untrusted("operation") { $0.2.name },
      .own("runs/sampled") { moved in
        sides(
          moved.2.before.failed.map { _ in shown(moved.2.before.runs) }, shown(moved.2.after.runs))
      },
      .own("failed_or_over_budget") {
        sides($0.2.before.failed.map(percent), $0.2.after.failed.map(percent))
      },
      .own("p95") {
        sides($0.2.before.p95.map(shownMilliseconds), $0.2.after.p95.map(shownMilliseconds))
      },
    ]
  ) { "\($0) of \(moved.count) moved operations shown" + unshown }
  let short = status.projects.filter { shortened.contains($0.slug) }
  if !short.isEmpty {
    answer.remark(
      "a project of the projects table is read whole by vigil status --project <project>")
  }
  answer.add(
    "projects", short,
    [
      .own("project") { $0.slug }, .own("services") { String($0.services.count) },
      .own("open_findings") { project in
        String(project.services.flatMap(\.open).reduce(0) { $0 + $1.count })
      },
      .own("standing") { project in String(status.lines.count { $0.project == project.slug }) },
    ]
  ) { "\($0) of \(short.count) such projects shown, by their slugs, and no call lists the others" }
  return answer
}

private var comparedHours: Int64 { comparedWindow / 3_600_000_000 }

/// The deploy's value on both sides, `not_kept` where the time before it is not; nil of a service with no deploy.
private func sides(_ deploy: ComparedDeploy?, _ value: (ComparedDeploy.Side) -> String?) -> String?
{
  guard let deploy else { return nil }
  return deploy.comparison.map { sides(value($0.before), value($0.after)) } ?? "not_kept"
}

/// `a>b`, `none` for a side that held nothing to count.
private func sides(_ before: String?, _ after: String?) -> String {
  "\(before ?? "none")>\(after ?? "none")"
}

private func share(_ count: Double, of units: Counted) -> String? {
  units.estimated.weight > 0 ? percent(count / units.estimated.weight) : nil
}

/// watching, pass, regressed or inconclusive.
func verdictWord(_ verification: Verification) -> String {
  switch verification {
  case .watching: "watching"
  case .decided(.pass, _, _): "pass"
  case .decided(.regressed, _, _): "regressed"
  case .decided(.inconclusive, _, _): "inconclusive"
  }
}

/// What a deploy's verdict rests on, and that the time compared with holds another deploy of the service.
private func deployWords(_ deploy: ComparedDeploy, project: String, service: String) -> String {
  let verdict = verdictWords(deploy, project: project, service: service)
  guard let previous = deploy.previousWithin, deploy.comparison != nil else { return verdict }
  let both = "a holds the deploy before it too, at \(shown(previous))"
  return verdict == "-" ? both : "\(verdict); \(both)"
}

/// What a deploy's last look had and when it is looked at next, or why its verdict is what it is and what it could not see;
/// `-` for nothing to add.
private func verdictWords(_ deploy: ComparedDeploy, project: String, service: String) -> String {
  let evidence: Evidence
  var words: [String] = []
  switch deploy.verification {
  case .watching(let next, let waitsFor, let newErrorsLeftOut, let lastLook):
    // a look that worked sets the next no later than this, and one that failed puts it off
    let isFailing = next > (lastLook?.lookedAt ?? deploy.watched.at).adding(lookEvery)
    if let lastLook {
      words.append(soFarWords(lastLook, isFailing: isFailing))
    } else {
      words.append(isFailing ? "no look has worked since its deploy" : "no look yet")
    }
    if isFailing {
      words.append(
        "each look since then failed, and the server's journal says why in its lines verify: failed"
      )
    }
    words.append("next look \(shown(next))")
    if !waitsFor.isEmpty {
      words.append(
        "held back to judge the fixes of findings "
          + waitsFor.map { String($0.rawValue) }.joined(separator: ", "))
    }
    if let lastLook, newErrorsLeftOut.count > 0 {
      words += leftOutWords(
        [(.newError, newErrorsLeftOut.count)], by: "last look", at: lastLook.lookedAt, of: deploy,
        project: project, service: service)
    }
    return words.joined(separator: "; ")
  case .decided(let verdict, let seen, let found):
    evidence = seen
    if !found.counts.isEmpty {
      words.append("found " + ruleCounts(found.counts.map { ($0.rule.rawValue, $0.found) }))
      words += leftOutWords(
        found.counts.filter { $0.leftOut > 0 }.map { ($0.rule, $0.leftOut) }, by: "verdict",
        at: seen.lookedAt, of: deploy, project: project, service: service)
    }
    if case .inconclusive(let reason) = verdict {
      let have = seen.after.units.sampled.records
      let need = "\(seen.unitsToDecide.records) \(seen.service.kind.units) sampled"
      switch reason {
      case .baseline: words.append("the service's first deploy, compared with nothing")
      case .noData: words.append("nothing sampled in its window")
      case .deadline: words.append("its window ended at \(have) of the \(need) it needs")
      case .tooFewBefore:
        words.append(
          "\(seen.before.units.sampled.records) before it of the "
            + "\(leastToCompare(of: seen.service.kind).records) \(seen.service.kind.units) sampled a comparison needs"
        )
      case .unsymbolicated: break
      }
    }
  }
  if evidence.unsymbolicated.errors > 0 {
    let errors = evidence.unsymbolicated.errors
    words.append(
      evidence.unsymbolicated.missing.count == 0
        ? "\(counted(errors, "error")) in its window \(errors == 1 ? "is" : "are") in no group, \(asTheDayHadMadeItsGroups)"
        : "\(counted(errors, "error")) in its window lacked a symbol file, \(orOnAFullDay): vigil brief --id "
          + setupPrefix + project)
  }
  if evidence.pendingReports > 0 {
    words.append(
      "still unread at the verdict: \(counted(evidence.pendingReports, "report")) of its window")
  }
  return words.isEmpty ? "-" : words.joined(separator: "; ")
}

/// What a watching deploy's last look that worked had of what its verdict needs, and what it had yet to read, with its
/// time, as the columns beside it are of now.
private func soFarWords(_ look: Evidence, isFailing: Bool) -> String {
  let kind = look.service.kind
  let needed =
    switch kind {
    case .app: "its verdict needs"
    // however many it has, it decides at its window's end
    case .server: "a pass needs at its window's end"
    }
  return "at its last look\(isFailing ? " that worked" : ""), \(shown(look.lookedAt)), it had "
    + "\(look.after.units.sampled.records) \(kind.units) sampled of the \(look.unitsToDecide.records) \(needed)"
    + (look.pendingReports > 0
      ? ", and \(counted(look.pendingReports, "report")) still to be read, which it waits for" : "")
}

/// What becomes of a subject that a look left with no finding, and the tool that lists it.
private enum LeftOut: CaseIterable {
  case group, failingOperation, slowerOrLessUsedOperation

  init(_ rule: LookRule) {
    switch rule {
    // of a crash rate, which is one a service and has its place always, the crashes are groups
    case .newError, .errorReturned, .errorRate, .crashRate: self = .group
    case .failureRate: self = .failingOperation
    case .duration, .volume: self = .slowerOrLessUsedOperation
    }
  }
}

/// How many of what a deploy found its verdict, or its last look, left with no finding, by what becomes of them: the daily
/// pass finds a group and an operation that fails, and nothing after the verdict one that is slower or reached less. The
/// command names the time that the look compared, both sides of the deploy, as a tool reads the last day without it. The
/// time before the deploy is the first that is no longer kept, and with a part of it gone one used less is told no more, as its
/// runs are those of whole times. A slower one still is, wherever the command lists a release before: an app's run on after
/// the deploy, so also once none of the time before it is kept. Once the look's own minute has gone too there is no command.
private func leftOutWords(
  _ leftOut: [(rule: LookRule, count: Int)], by look: String, at lookedAt: Timestamp,
  of deploy: ComparedDeploy, project: String, service: String
) -> [String] {
  let compared = deploy.watched.windowMinutes(at: lookedAt)
  /// How a subject is told among what the command lists: while all is kept, and once the time before the deploy is not
  /// whole.
  func lists(_ tool: String, told: String = "", toldOfWhatIsLeft: String = "") -> String {
    func at(_ minute: Int64) -> Timestamp { Timestamp(rawValue: minute * 60_000_000) }
    let (from, to) = (at(compared.before.lowerBound), at(compared.after.upperBound))
    guard to >= deploy.keptFrom else {
      return "the counts it compared are no longer kept, so no command lists these"
    }
    let command =
      "vigil \(tool) --project \(project) --service \(service) --from \(shown(from)) --to \(shown(to))"
    guard from >= deploy.keptFrom else {
      return
        "the counts before \(shown(deploy.keptFrom)) are no longer kept: \(command) lists what was met since"
        + toldOfWhatIsLeft
    }
    return "\(command) lists these among them\(told)"
  }
  let daily =
    "the daily pass opens those that go on, and only while the project has fewer than \(untrackedPerProject) "
    + "untracked findings open"
  return LeftOut.allCases.compactMap { kind in
    let ofIt = leftOut.filter { LeftOut($0.rule) == kind }
    guard !ofIt.isEmpty else { return nil }
    let what =
      switch kind {
      case .group: "\(daily); \(lists("groups"))"
      case .failingOperation: "\(daily); \(lists("operations"))"
      case .slowerOrLessUsedOperation:
        "nothing opens one later; "
          + lists(
            "operations",
            told:
              ", a slower one by this release's p95 over that of the releases before it, one used less by its fewer runs",
            toldOfWhatIsLeft:
              ", a slower one by this release's p95 over that of the releases before it, where it lists one; one used less "
              + "can no longer be told by its runs, as the time before the deploy is not whole"
          )
      }
    return
      "its \(look) left \(ruleCounts(ofIt.map { ($0.rule.rawValue, $0.count) })) with no finding: \(what)"
  }
}

/// `crashRate:1,newError:2`, by the rules' names wherever a line counts them.
private func ruleCounts(_ counts: [(rule: String, count: Int)]) -> String {
  counts.sorted { $0.rule < $1.rule }.map { "\($0.rule):\($0.count)" }.joined(separator: ",")
}

/// A release as every answer names it: an app's version with its build, a server's version alone.
func releaseText(version: String, build: String) -> String {
  build.isEmpty ? version : "\(version) (\(build))"
}

/// The symbol files a line of unsymbolicated errors names, those still missing first, as a status is short: a guess,
/// measured on no app.
let maxNamedFiles = 3

/// A status line in the one wording of each: its name, its place, the client's names it holds, and what it means with
/// what mends it.
private struct StandingLine {
  var name: String
  var place: StatusPlace?
  var names: [String] = []
  var words: String

  init(_ line: StatusLine, areReleasesUnread: Bool) {
    switch line {
    case .reportsWaiting(let reports, let oldestAt):
      name = "reportsWaiting"
      words =
        "unread: \(counted(reports, "report")), the oldest since \(shown(oldestAt)), so findings may be late: the "
        + "server's journal has the cause"
    case .reportsFailed(let reports):
      name = "reportsFailed"
      words =
        "read failed: \(counted(reports, "report")), each read again later, so findings may be late: the server's "
        + "journal has the cause"
    case .noSignal(let place):
      name = "noSignal"
      self.place = place
      words = "no batch ever arrived: is it sending to vigil?"
    case .staleSignal(let place, let lastAt):
      name = "staleSignal"
      self.place = place
      words = "no batch since \(shown(lastAt)): is it still sending to vigil?"
    case .noDeploy(let place):
      name = "noDeploy"
      self.place = place
      words =
        "it sends, and nothing of it is verified, as no release is a deploy: an app's is one once its release step "
        + "registered it and \(liveInstalls) production installs ran it, a server's at its first production record or "
        + "settings call"
    case .unregistered(let place, let releases):
      name = "unregistered"
      self.place = place
      let (shown, count) = (releases.newest.rows, releases.newest.count)
      names = shown.map { releaseText(version: $0.version, build: $0.build) }
      words =
        "\(counted(count, "release"))\(count > shown.count ? ", the last met named," : "") since the app's newest deploy, "
        + "or ever where it has none, that \(liveInstalls) production installs or more said they run and that "
        + "\(count == 1 ? "was" : "were") never registered, so no deploy, and no verdict judges "
        + "\(count == 1 ? "it" : "them"). Anyone who has the app can send a made-up version: it needs nothing, and leaves "
        + "this line at the app's next deploy. Register one only if you made it, and it is a deploy from then on: "
        + releases.step
    case .unsymbolicated(let place, let unread):
      name = "unsymbolicated"
      self.place = place
      let missing = unread.missing
      let atLeast = missing.isAtLeast ? "at least " : ""
      names = missing.rows.prefix(maxNamedFiles).map { "\($0.kind.rawValue) \($0.id)" }
      let errors =
        "in no group and no finding: \(counted(unread.errors, "error")) of \(untrackedWeek / 86_400_000_000) days"
      guard missing.count > 0 else {
        words = "\(errors), \(asTheDayHadMadeItsGroups). This line goes at \(shown(unread.endsAt))"
        return
      }
      words =
        errors + ", which "
        + (missing.rows.isEmpty
          ? lackedFilesOfNoName(project: place.project)
          : "lacked \(atLeast)\(counted(missing.count, "symbol file")) (\(orOnAFullDay))"
            + (missing.count > maxNamedFiles ? ", the first of them named" : "")
            + (unread.awaited > 0 && unread.awaited < missing.count
              ? ", those still missing first" : "")
            + (missing.isAtLeast ? ", \(andSomeLackedFilesOfNoName)" : ""))
        + (missing.rows.isEmpty
          ? ""
          : unread.awaited == 0
            ? ": none \(missing.isAtLeast ? "that vigil has the name of " : "")is missing now, as each was uploaded, "
              + "before these errors or since, or its binary declared symbol-less"
            : ", \(atLeast)\(unread.awaited) still missing: vigil brief --id \(setupPrefix)\(place.project) lists "
              + "those among the first \(maxDebugIDsPerRelease) debug ids of their release, each with its step, as many as a "
              + "brief holds"
              + (areReleasesUnread
                ? ", but for a release that was not read for gaps, whose files no call lists with their steps"
                : ""))
        + (unread.newestUnreadable.map {
          ". A file that was there could not be read, and until that is mended it may leave its release's later crashes "
            + "unread too: vigil report --id \($0.rawValue), the newest error it left unread, says why (does_not_parse, "
            + "has_no_slice_of_its_id or past_its_budget)"
        } ?? "")
        + (unread.awaited == 0
          ? ". These errors stay unread, and this line goes at \(shown(unread.endsAt))" : "")
    case .tooManyOperationNames(let place, let newest):
      name = "tooManyOperationNames"
      self.place = place
      names = newest
      words =
        "past \(maxOperationNames) names its operations are counted together as \(otherOperations), which no deploy "
        + "judges: take an id or a path out of the name into an attribute"
    case .dayFull(let place, let full):
      name = "dayFull"
      self.place = place
      words = fullDayWords(full, project: place.project)
    case .tooManyNewGroups(let place, let day):
      name = "tooManyNewGroups"
      self.place = place
      words =
        "\(maxNewGroupsPerDay) new groups on \(shown(Timestamp(rawValue: day * 86_400_000_000)).prefix(10)), the most of a day: "
        + "until 24:00 UTC an error whose group would be one more is counted for its release, in no group, so it opens no "
        + "finding, and a deploy whose window holds one does not pass. No call lists it, but a logged error's line in vigil "
        + "logs, and the next day makes the group of one that comes again. A group is made for each different stack or place in the source, so an app or a "
        + "server has a few new ones a day: anyone who has the app can send made-up crashes, and vigil groups lists the groups"
    case .tooManyNewReleases(let place, let day):
      name = "tooManyNewReleases"
      self.place = place
      words =
        "\(maxNewReleasesPerDay) new releases on \(shown(Timestamp(rawValue: day * 86_400_000_000)).prefix(10)) that nobody "
        + "registered, the most of a day: a call of that day whose own release is one more is answered 429 until 00:00 UTC "
        + "ends the day, which an SDK sends again, and the install's later batches wait behind it, its crashes too. Register "
        + "a release you made, as its release step does, and they are taken at once. A crash report that names one more, "
        + "as one of the version before an update does, is left out of the batch that brings it and is not sent again. Anyone who has the app can "
        + "send made-up versions"
    case .tooManyDebugIDs(let place, let releases):
      name = "tooManyDebugIDs"
      self.place = place
      names = releases.rows.map { releaseText(version: $0.version, build: $0.build) }
      let isOne = releases.count == 1
      words =
        "\(counted(releases.count, "release"))\(releases.count > releases.rows.count ? ", the last met named," : "") "
        + "with \(maxDebugIDsPerRelease) debug ids, the most that vigil keeps of one: any other id that a call named of "
        + "\(isOne ? "it" : "them") was left out, so a symbol file that only such an id is of is in no gap of the setup "
        + "item, though errors may lack it. Anyone who has the app can send made-up ids. Upload the symbol files of a "
        + "release you made whether a gap names them or not"
    case .unsettledFix(let place, let finding, let commit, let declaredAt, let unsettled):
      name = "unsettledFix"
      self.place = place
      words =
        "finding \(finding.rawValue), declared fixed by \(commit.rawValue.prefix(12)) at \(shown(declaredAt)): "
        + unsettledFixWords(unsettled, project: place.project, naming: maxListedNumbers)
    case .setupGap(let place, let gaps, let isAtLeast):
      name = "setupGap"
      self.place = place
      words =
        "\(isAtLeast ? "at least " : "")\(counted(gaps, "gap")) of the release steps: vigil brief --id \(setupPrefix)\(place.project) "
        + "lists them, each with its step, as many as a brief holds"
    }
  }
}

/// What a project's full day left out and still counts, what filled it, and what lowers it.
private func fullDayWords(_ full: FullDay, project: String) -> String {
  let day = shown(Timestamp(rawValue: full.day.day * 86_400_000_000)).prefix(10)
  let since =
    full.day.countsAloneSince.map {
      "nothing that came since \(shown($0)) is stored, and from \(shown(full.problemsAloneSince)) till then only problems"
    } ?? "since \(shown(full.problemsAloneSince)) only problems are stored"
  let isOneOfBoth = full.ofRows?.service == full.ofBytes?.service
  let senders =
    if let both = full.ofRows, isOneOfBoth {
      [(both, "rows and bytes")]
    } else {
      [full.ofRows.map { ($0, "rows") }, full.ofBytes.map { ($0, "bytes") }].compactMap(\.self)
    }
  let kinds = senders.map { ServiceKind(named: $0.0.service) }
  let unread =
    full.day.countsAloneSince == nil
    ? "" : " (a crash whose frames need a symbol file in no group, so it opens no finding)"
  return
    "\(day) until 24:00 UTC: \(since), with the lines that come with them (a sampled install's crash comes without the lines "
    + "before it), at \(amount(full.day.rows, full.day.bytes)) of the \(amount(rowsPerProjectDay, bytesPerProjectDay)) of a "
    + "project's day. "
    + (full.isOfDroppedBodies ? "Bodies dropped since filled it, so it holds less. " : "")
    + "Lines are not counted, nor is a report that cannot be read; all else is\(unread). "
    + senders.map { senderWords($0, ofTheMost: $1, project: project) + ". " }.joined()
    + "Where a service sent too much, it logs or crashes in a loop (vigil groups lists its crashes), or somebody else has "
    + "its key: "
    + [
      kinds.contains(.server)
        ? "replace a server's: vigil-admin key create \(project) --kind server, give the new key to every server that has "
          + "the old one, then vigil-admin key revoke"
        : nil,
      kinds.contains(.app)
        ? "never revoke an app's, which every copy of the app holds" : nil,
    ].compactMap(\.self).joined(separator: "; ")
}

/// What the service sent of the day, and of it what the rate sampled that a lower one would lower the most by.
private func senderWords(_ sender: FullDaySender, ofTheMost what: String, project: String)
  -> String
{
  let (rows, bytes) = (sender.use.rows, sender.use.bytes)
  let sent = "\(sender.service) sent the most \(what), \(amount(rows.all, bytes.all))"
  guard let origin = sender.origin else {
    return "\(sent), none of it sampled, so no rate lowers it"
  }
  return
    "\(sent), \(amount(rows.sampled, bytes.sampled)) of it sampled (vigil-admin service set "
    + "\(project) \(origin.service) --rate <rate>, \(origin.rate.rawValue) now)"
}

private func amount(_ rows: Int, _ bytes: Int) -> String { "\(rows) rows and \(bytes >> 20) MiB" }
