public import Domain

/// The most bytes of the status of every project, as each session reads it first: a guess, measured on no app.
public let maxStatusBytes = 2 << 10

/// A service that sent nothing for longer has no signal: its silence could mean that all is well, or that nothing arrives.
public let signalStaleAfter: Int64 = 24 * 3_600_000_000
/// Reports waiting longer than this are a backlog: the worker reads one within the second it arrives.
public let backlogStaleAfter: Int64 = 10 * 60_000_000
/// How far back `status` counts a service's errors that lack a symbol file.
public let lackingAFileFor: Int64 = 7 * 86_400_000_000
/// The releases and the symbol files that a line of `status` names, as a status is short: a guess, measured on no app.
public let maxNamedInALine = 3
/// The most missing symbol files of a service that `status` counts: past them it says that there are as many at least.
public let maxMissingCounted = 100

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
  /// The release that was first named last, nil of a service that has none.
  public var newestRelease: ReleaseName?
  /// When its newest batch arrived, nil of one that sent none.
  public var lastBatchAt: Timestamp?

  public init(name: String, newestRelease: ReleaseName?, lastBatchAt: Timestamp?) {
    self.name = name
    self.newestRelease = newestRelease
    self.lastBatchAt = lastBatchAt
  }
}

/// A status line's place: a project's service, or the project itself.
public struct StatusPlace: Equatable, Sendable {
  public var project: String
  public var service: String?

  public init(project: String, service: String?) {
    self.project = project
    self.service = service
  }
}

/// What keeps an answer from holding all that happened, or a crash from being read: what stands now.
public enum StatusLine: Equatable, Sendable {
  /// Reports have waited to be read since `oldestAt`, past `backlogStaleAfter`.
  case reportsWaiting(Int, oldestAt: Timestamp)
  /// Reports whose read failed, each read again later.
  case reportsFailed(Int)
  /// Nothing ever arrived: for the service, or for a project that has none.
  case noSignal(StatusPlace)
  /// Nothing arrived for the service since `lastAt`, past `signalStaleAfter`.
  case staleSignal(StatusPlace, lastAt: Timestamp)
  /// The day of the project's apps, or of its servers, did not store all that came since `problemsAloneSince`.
  case dayFull(StatusPlace, of: IngestKeyKind, SenderDay, problemsAloneSince: Timestamp)
  /// What the project's apps, or its servers, sent on the day made as many new groups as it may (`maxNewGroupsPerDay`): an error
  /// whose group would be one more is in none.
  case tooManyNewGroups(StatusPlace, of: IngestKeyKind, day: Int64)
  /// Errors of the service of the last `lackingAFileFor` are in no group and lack a symbol file.
  case unsymbolicated(StatusPlace, errors: Int, newest: ReportID)
  /// The service's releases named debug ids that no symbol file was uploaded of: `missing` are the first of them, and as many
  /// more than `maxMissingCounted` as one where there are more.
  case noSymbolFile(StatusPlace, missing: [NamedDebugID])
  /// The app's calls named as many new releases on the day as one may make unregistered (`maxNewReleasesPerDay`): each call
  /// whose own release is one more is refused until the day is over.
  case tooManyNewReleases(StatusPlace, day: Int64)
  /// Releases of the service that hold as many debug ids as one may (`maxDebugIDsPerRelease`), the newest first: what else named
  /// one of them was left out, and no `noSymbolFile` says that a file that only such an id is of is missing.
  case tooManyDebugIDs(StatusPlace, [ReleaseName])

  /// The project it is of, nil of the server's own.
  public var project: String? {
    switch self {
    case .reportsWaiting, .reportsFailed: nil
    case .noSignal(let place), .staleSignal(let place, _), .dayFull(let place, _, _, _),
      .tooManyNewGroups(let place, _, _), .unsymbolicated(let place, _, _),
      .noSymbolFile(let place, _), .tooManyNewReleases(let place, _),
      .tooManyDebugIDs(let place, _):
      place.project
    }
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
  if !services.isEmpty {
    answer.remark(
      "newest_release is the one that a batch or a release step named first last, and last_heard when the service's "
        + "newest batch arrived")
  }
  // of every project these are never cut, as a project past the bound is a line of its own instead
  let unshown = ", and no call answers the rest"
  answer.add(
    "standing", lines.map(StandingLine.init),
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
      .untrusted("newest_release") {
        $0.1.newestRelease.map { releaseText(version: $0.version, build: $0.build) }
      },
      .own("last_heard") { $0.1.lastBatchAt.map(shown) },
    ]
  ) { "\($0) of \(services.count) services shown" + unshown }
  let short = status.projects.filter { shortened.contains($0.slug) }
  if !short.isEmpty {
    answer.remark(
      "a project of the projects table is read whole by vigil status --project <project>")
  }
  answer.add(
    "projects", short,
    [
      .own("project") { $0.slug }, .own("services") { String($0.services.count) },
      .own("standing") { project in String(status.lines.count { $0.project == project.slug }) },
    ]
  ) { "\($0) of \(short.count) such projects shown, by their slugs, and no call lists the others" }
  return answer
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
        "unread: \(counted(reports, "report")), the oldest since \(shown(oldestAt)), so groups lack their events: the "
        + "server's journal has the cause"
    case .reportsFailed(let reports):
      name = "reportsFailed"
      words =
        "read failed: \(counted(reports, "report")), each read again later, so groups lack their events: the server's "
        + "journal has the cause"
    case .noSignal(let place):
      name = "noSignal"
      self.place = place
      words = "no batch ever arrived: is it sending to vigil?"
    case .staleSignal(let place, let lastAt):
      name = "staleSignal"
      self.place = place
      words = "no batch since \(shown(lastAt)): is it still sending to vigil?"
    case .dayFull(let place, let sender, let day, let since):
      name = "dayFull"
      self.place = place
      words = fullDayWords(day, of: sender, problemsAloneSince: since, project: place.project)
    case .tooManyNewGroups(let place, let sender, let day):
      name = "tooManyNewGroups"
      self.place = place
      words =
        "\(maxNewGroupsPerDay) new groups on \(shownDay(day)) of what its \(sender.rawValue)s sent, the most of a day: until 24:00 "
        + "UTC an error whose group would be one more is in no group, and no call lists it; the next day makes the group of one that "
        + "comes again. " + whatMakesGroups(of: sender, project: place.project)
    case .unsymbolicated(let place, let errors, let newest):
      name = "unsymbolicated"
      self.place = place
      words =
        "in no group: \(counted(errors, "error")) of the last \(lackingAFileFor / 86_400_000_000) days, as a symbol file was "
        + "missing or could not be read, or as the day had made its \(maxNewGroupsPerDay) new groups. vigil report --id "
        + "\(newest.rawValue), the newest, names the files and says what became of each. A file that is uploaded now is for the "
        + "errors that come from then on, and these stay as they are"
    case .noSymbolFile(let place, let missing):
      name = "noSymbolFile"
      self.place = place
      let isAtLeast = missing.count > maxMissingCounted
      let count = min(missing.count, maxMissingCounted)
      names = missing.prefix(maxNamedInALine).map {
        "\($0.kind.rawValue) \($0.id)" + ($0.binary.map { " \($0)" } ?? "")
      }
      words =
        "\(isAtLeast ? "at least " : "")\(counted(count, "symbol file")) missing"
        + (count > maxNamedInALine ? ", those of the newest release named first," : "")
        + " of releases that it named in the last \(keptDays) days, so crashes in them are in no group. Each is uploaded to "
        + "/api/v1/symbols?project=\(place.project) with a ci token: an R8 mapping.txt, the DWARF file inside a build's dSYM, the "
        + "unstripped library that the NDK's build leaves. Where a vendor's binary has none, a person says so on the server: "
        + "vigil-admin binary declare \(place.project) <the binary's file name> --reason <why it has no symbol file>. Anyone who "
        + "has the app can send made-up ids"
    case .tooManyNewReleases(let place, let day):
      name = "tooManyNewReleases"
      self.place = place
      words =
        "\(maxNewReleasesPerDay) new releases on \(shownDay(day)) that nobody "
        + "registered, the most of a day: a call of that day whose own release is one more is answered 429 until 00:00 UTC "
        + "ends the day, which an SDK sends again, and the install's later batches wait behind it, its crashes too. Register "
        + "a release you made, as its release step does, and they are taken at once. A crash report that names one more, "
        + "as one of the version before an update does, is left out of the batch that brings it and is not sent again. Anyone who has the app can "
        + "send made-up versions"
    case .tooManyDebugIDs(let place, let releases):
      name = "tooManyDebugIDs"
      self.place = place
      names = releases.prefix(maxNamedInALine).map {
        releaseText(version: $0.version, build: $0.build)
      }
      words =
        "\(counted(releases.count, "release"))\(releases.count > maxNamedInALine ? ", the newest named first," : "") "
        + "with \(maxDebugIDsPerRelease) debug ids, the most that vigil keeps of one: any other id that a call named of "
        + "\(releases.count == 1 ? "it" : "them") was left out, so no noSymbolFile line says that a symbol file that only such an "
        + "id is of is missing, though errors may lack it. Anyone who has the app can send made-up ids. Upload the symbol files of a "
        + "release you made whether a line names them or not"
    }
  }
}

/// `2026-12-23`, of a day since the epoch.
private func shownDay(_ day: Int64) -> String {
  String(shown(Timestamp(rawValue: day * 86_400_000_000)).prefix(10))
}

/// Why a day has few new groups while all is well, and what made a thousand.
private func whatMakesGroups(of sender: IngestKeyKind, project: String) -> String {
  switch sender {
  case .app:
    "A group is made for each different stack or place in the source, so an app has a few new ones a day: anyone who has the app "
      + "can send made-up crashes, and vigil groups lists the groups"
  case .server:
    "A group is made for each function that logs an error, so a server has a few new ones a day: vigil groups lists them, and "
      + "where they name functions that its source has not, somebody else has its key: \(replacingAServersKey(of: project))"
  }
}

private func replacingAServersKey(of project: String) -> String {
  "replace it: vigil-admin key create \(project) --kind server, give the new key to every server that has the old one, then "
    + "vigil-admin key revoke"
}

/// What a full day left out and still counts, and what fills one.
private func fullDayWords(
  _ day: SenderDay, of sender: IngestKeyKind, problemsAloneSince: Timestamp, project: String
) -> String {
  let senders = "its \(sender.rawValue)s"
  let since =
    day.countsAloneSince.map {
      "nothing that \(senders) sent since \(shown($0)) is stored, and from \(shown(problemsAloneSince)) till then only problems"
    } ?? "since \(shown(problemsAloneSince)) only problems of what \(senders) sent are stored"
  let uncounted =
    switch (sender, day.countsAloneSince) {
    case (.app, .some):
      ", but for two: an error whose frames need a symbol file is in no group, and only the launch that it ended is counted; and "
        + "the lines that a person sends to support are left out"
    // a server's error needs no symbol file, and of an app's the worker reads one that is stored
    case (.server, _), (.app, nil): ""
    }
  let cause =
    switch sender {
    case .app:
      "Where an app sent too much, it crashes or runs operations in a loop (vigil groups lists its crashes), or somebody else has "
        + "its key: never revoke that, as every copy of the app holds it"
    case .server:
      "Where a server sent too much, it runs work or logs errors in a loop, or is called in one (vigil groups lists its errors), "
        + "or somebody else has its key: \(replacingAServersKey(of: project))"
    }
  return
    "\(shownDay(day.day)) until 24:00 UTC: \(since), at \(amount(day.rows, day.bytes)) of the "
    + "\(amount(rowsPerSenderDay, bytesPerSenderDay)) that they have a day. All that came is counted all the same\(uncounted). "
    + cause
}

private func amount(_ rows: Int, _ bytes: Int) -> String { "\(rows) rows and \(bytes >> 20) MiB" }
