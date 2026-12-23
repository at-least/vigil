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

  public init(lines: [StatusLine], projects: [ProjectStatus]) {
    self.lines = lines
    self.projects = projects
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

/// A deploy beside the time before it.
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
  public var id: DeployID
  public var version: String
  public var build: String
  public var at: Timestamp
  public var verification: Verification
  public var before: Side
  public var after: Side
  public var moved: [MovedOperation]
  /// Its operations were read: of services past what one answer reads, `failed` and `moved` say nothing.
  public var areOperationsRead: Bool

  public init(
    id: DeployID, version: String, build: String, at: Timestamp, verification: Verification,
    before: Side, after: Side, moved: [MovedOperation], areOperationsRead: Bool
  ) {
    self.id = id
    self.version = version
    self.build = build
    self.at = at
    self.verification = verification
    self.before = before
    self.after = after
    self.moved = moved
    self.areOperationsRead = areOperationsRead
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
      lines: status.lines.filter { $0.project == project.slug }, projects: [project])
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
  if services.contains(where: { $0.1.newest != nil }) {
    answer.remark(
      "a>b: b is the last of its newest deploy's window, \(comparedHours) hours at most, and a as long just before the "
        + "deploy, where the verdict is of the whole window; 40/10 is an estimate of 40 from 10 sampled"
    )
  }
  let unread = services.filter { $0.1.newest?.areOperationsRead == false }.count
  if unread > 0 {
    answer.remark(
      "too many operations to read at once: those of \(counted(unread, "service")) are not compared"
        + (asked == nil ? ", and vigil status --project <project> reads one project's" : ""))
  }
  let more = "vigil status --project <project>"
  let unshown = ", and no call answers the rest"
  answer.add(
    "standing", lines.map(StandingLine.init),
    [
      .own("line") { $0.name }, .own("project") { $0.place?.project },
      .own("service") { $0.place?.service },
      .untrusted("names", each: { $0.names }, atMost: maxFieldBytes),
    ], sentence: (name: "what", words: { $0.words })
  ) {
    "\($0) of \(lines.count) standing lines shown"
      + (asked == nil ? ": \(more) has a project's" : "")
  }
  answer.add(
    "services", services,
    [
      .own("project") { $0.0 }, .own("service") { $0.1.name },
      .untrusted("release") {
        $0.1.newest.map { releaseText(version: $0.version, build: $0.build) }
      },
      .own("deployed") { $0.1.newest.map { shown($0.at) } },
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
        sides($0.1.newest) { share(Double($0.errors.problems), of: $0.exposure.units) }
      },
      .own("failed_or_over_budget") { sides($0.1.newest) { $0.failed.map(percent) } },
      .own("open_findings") {
        $0.1.open.isEmpty ? nil : ruleCounts($0.1.open)
      },
    ],
    sentence: (
      name: "verdict_why",
      words: { service in
        service.1.newest.map { verdictWords($0.verification, project: service.0) } ?? "-"
      }
    )
  ) {
    "\($0) of \(services.count) services shown"
      + (asked == nil ? ": \(more) has a project's" : unshown)
  }
  let moved = services.flatMap { service in
    (service.1.newest?.moved ?? []).map { (project: service.0, service: service.1.name, $0) }
  }
  answer.add(
    "moved_most", moved,
    [
      .own("project") { $0.project }, .own("service") { $0.service },
      .untrusted("operation") { $0.2.name },
      .own("runs/sampled") { "\(shown($0.2.before.runs))>\(shown($0.2.after.runs))" },
      .own("failed_or_over_budget") {
        "\($0.2.before.failed.map(percent) ?? "-")>\($0.2.after.failed.map(percent) ?? "-")"
      },
      .own("p95") {
        "\($0.2.before.p95.map(shownMilliseconds) ?? "-")>\($0.2.after.p95.map(shownMilliseconds) ?? "-")"
      },
    ]
  ) { "\($0) of \(moved.count) moved operations shown" + (asked == nil ? "" : unshown) }
  let short = status.projects.filter { shortened.contains($0.slug) }
  if !short.isEmpty {
    answer.remark("a project of the projects table is read whole by \(more)")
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
  ) { "\($0) of \(short.count) such projects shown, by their slugs" }
  return answer
}

private var comparedHours: Int64 { comparedWindow / 3_600_000_000 }

/// `a>b`, a value of the side before and of the side after, `-` for none; nil where neither has one.
private func sides(_ deploy: ComparedDeploy?, _ value: (ComparedDeploy.Side) -> String?) -> String?
{
  guard let deploy else { return nil }
  let (before, after) = (value(deploy.before), value(deploy.after))
  return before == nil && after == nil ? nil : "\(before ?? "-")>\(after ?? "-")"
}

private func share(_ count: Double, of units: Counted) -> String? {
  units.estimated.weight > 0 ? percent(count / units.estimated.weight) : nil
}

/// watching, pass, regressed or inconclusive.
func verdictWord(_ verification: Verification) -> String {
  switch verification {
  case .watching: "watching"
  case .decided(.pass, _): "pass"
  case .decided(.regressed, _): "regressed"
  case .decided(.inconclusive, _): "inconclusive"
  }
}

/// When a deploy is looked at next, or why its verdict is what it is and what it could not see; `-` for nothing to add.
func verdictWords(_ verification: Verification, project: String) -> String {
  let evidence: Evidence
  var words: [String] = []
  switch verification {
  case .watching(let next, let waitsFor):
    return "next look \(shown(next))"
      + (waitsFor.isEmpty
        ? ""
        : ", held back to judge the fixes of findings \(waitsFor.map { String($0.rawValue) }.joined(separator: ", "))")
  case .decided(let verdict, let found):
    evidence = found
    if !found.regressions.isEmpty {
      words.append("found " + byRule(found.regressions.map(\.subject)))
    }
    if case .inconclusive(let reason) = verdict {
      let have = found.after.units.sampled.records
      let need = "\(found.unitsToDecide.records) \(found.service.kind.units) sampled"
      switch reason {
      case .baseline: words.append("the service's first deploy, compared with nothing")
      case .noData: words.append("nothing sampled in its window")
      case .deadline: words.append("its window ended at \(have) of the \(need) it needs")
      case .tooFewBefore: words.append("too few before it to compare with")
      case .unsymbolicated: break
      }
    }
  }
  if evidence.unsymbolicated.errors > 0 {
    words.append(
      "\(counted(evidence.unsymbolicated.errors, "error")) in its window lacked a symbol file: vigil brief --id "
        + setupPrefix + project)
  }
  if evidence.pendingReports > 0 {
    words.append(
      "still unread at the verdict: \(counted(evidence.pendingReports, "report")) of its window")
  }
  return words.isEmpty ? "-" : words.joined(separator: "; ")
}

/// How many of each rule, by its first: `crashRate:1,newError:2`.
private func byRule(_ subjects: [FindingSubject]) -> String {
  var counts: [(rule: String, count: Int)] = []
  for rule in subjects.map(ruleWord) {
    if let index = counts.firstIndex(where: { $0.rule == rule }) {
      counts[index].count += 1
    } else {
      counts.append((rule, 1))
    }
  }
  return ruleCounts(counts)
}

/// `crashRate:1,newError:2`.
private func ruleCounts(_ counts: [(rule: String, count: Int)]) -> String {
  counts.map { "\($0.rule):\($0.count)" }.joined(separator: ",")
}

/// A release as every answer names it: an app's version with its build, a server's version alone.
func releaseText(version: String, build: String) -> String {
  build.isEmpty ? version : "\(version) (\(build))"
}

/// A status line in the one wording of each: its name, its place, the client's names it holds, and what it means with
/// what mends it.
private struct StandingLine {
  var name: String
  var place: StatusPlace?
  var names: [String] = []
  var words: String

  init(_ line: StatusLine) {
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
        "it sends, and nothing of it is verified, as no release is a deploy: an app's is one at \(liveInstalls) "
        + "production installs, a server's at its first production record or settings call"
    case .unsymbolicated(let place, let unread):
      name = "unsymbolicated"
      self.place = place
      words =
        "in no group and no finding: \(counted(unread.errors, "error")) of \(untrackedWeek / 86_400_000_000) days, "
        + "lacking \(counted(unread.missing.count, "symbol file")): vigil brief --id \(setupPrefix)\(place.project) lists "
        + "each with its step"
    case .tooManyOperationNames(let place, let newest):
      name = "tooManyOperationNames"
      self.place = place
      names = newest
      words =
        "past \(maxOperationNames) names its operations are counted together as \(otherOperations), which no deploy "
        + "judges: take an id or a path out of the name into an attribute"
    case .rowsPastBudget(let place, let past):
      name = "rowsPastBudget"
      self.place = place
      let day = shown(Timestamp(rawValue: past.day * 86_400_000_000)).prefix(10)
      words =
        "\(past.rows) rows on \(day), past the \(rowsPerDayBudget) a day: "
        + (past.rateToHold.map {
          "vigil-admin service set \(place.project) \(past.origin) --rate \(roundedDown($0)) would have held them, where "
            + "its rate now is \(past.rate.rawValue)"
        }
          ?? "no rate holds them, as \(past.otherRows) are problems with their context, a process's own lines or other "
          + "services' traces, which come whatever the rate of \(past.origin)")
    case .unsettledFix(let place, let finding, let commit, let declaredAt, let unsettled):
      name = "unsettledFix"
      self.place = place
      words =
        "finding \(finding.rawValue), declared fixed by \(commit.rawValue.prefix(12)) at \(shown(declaredAt)): "
        + unsettledFixWords(unsettled, project: place.project, naming: maxListedNumbers)
    case .setupGap(let place, let gaps):
      name = "setupGap"
      self.place = place
      words =
        "\(counted(gaps, "gap")) of the release steps: vigil brief --id \(setupPrefix)\(place.project) "
        + "lists each with its step"
    }
  }
}

/// A rate to set, two digits of it, rounded down as the rows are to stay under.
private func roundedDown(_ rate: SamplingRate) -> String {
  var scale = 1.0
  while rate.rawValue * scale < 10 { scale *= 10 }
  return "\((rate.rawValue * scale).rounded(.down) / scale)"
}
