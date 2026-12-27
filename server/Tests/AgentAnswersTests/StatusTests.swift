import AgentAnswers
import Domain
import Testing

private let now = Timestamp(rawValue: 1_796_939_940_000_000)

private func service(_ name: String = "ios", version: String? = "2.0") -> ServiceStatus {
  ServiceStatus(
    name: name, newestRelease: version.map { ReleaseName(version: $0, build: "212") },
    lastBatchAt: version.map { _ in now })
}

private func text(_ lines: [StatusLine], _ projects: [ProjectStatus], of asked: String? = nil)
  -> String
{
  statusText(ServerStatus(lines: lines, projects: projects), of: asked)
}

/// A day of the project's apps or servers that stores problems alone since two hours ago.
private func full(
  _ sender: IngestKeyKind, rows: Int, mebibytes: Int, countsAlone: Bool = false
) -> StatusLine {
  let since = now.adding(-7_200_000_000)
  return .dayFull(
    StatusPlace(project: "shop", service: nil), of: sender,
    SenderDay(
      day: now.day, rows: rows, bytes: mebibytes << 20, problemsAloneSince: since,
      countsAloneSince: countsAlone ? now : nil),
    problemsAloneSince: since)
}

@Test func theStatusSaysOfEachServiceItsNewestReleaseAndWhenItWasLastHeard() {
  let shop = ProjectStatus(slug: "shop", services: [service(), service("web", version: nil)])
  #expect(
    text([.noSignal(StatusPlace(project: "shop", service: "web"))], [shop]) == """
      status; newest_release is the one that a batch or a release step named first last, and last_heard when the service's newest batch arrived
      standing: line project service names(untrusted) what
      noSignal shop web - no batch ever arrived: is it sending to vigil?
      services: project service newest_release(untrusted) last_heard
      shop ios "2.0 (212)" 2026-12-10T21:59:00Z
      shop web - -
      """)
}

/// A server of many projects is read at each session's start: the projects with the most to say are one line each, which
/// names the call that reads one whole, and never left out unsaid.
@Test func theStatusFitsItsBound() throws {
  func project(_ index: Int, services: Int) -> ProjectStatus {
    ProjectStatus(
      slug: "project-\(index)", services: (0..<services).map { service("service-\($0)") })
  }
  func standing(_ projects: [ProjectStatus]) -> [StatusLine] {
    [.reportsFailed(3)]
      + projects.map { .noSignal(StatusPlace(project: $0.slug, service: nil)) }
  }
  // one busy project: it alone is shortened
  let some = [project(1, services: 1), project(2, services: 40), project(3, services: 1)]
  let shortened = text(standing(some), some)
  #expect(shortened.utf8.count <= maxStatusBytes)
  #expect(shortened.contains("\nproject-1 service-0 "))
  #expect(shortened.contains("\nproject-3 service-0 "))
  #expect(!shortened.contains("\nproject-2 service-"))
  #expect(shortened.contains("\nproject-2 40 1"))
  #expect(shortened.contains("read whole by vigil status --project <project>"))
  #expect(shortened.contains("\nnoSignal project-1 "))
  #expect(!shortened.contains("\nnoSignal project-2 "))
  // that call reads it whole, of a bound of its own
  let whole = text(standing([some[1]]), [some[1]], of: "project-2")
  #expect(whole.hasPrefix("status project=project-2; "))
  #expect(whole.contains("\nproject-2 service-39 "))
  #expect(whole.utf8.count > maxStatusBytes)
  // more projects than lines fit: the head says how many are not there, and how to read one
  let many = (1...200).map { project($0, services: 2) }
  let cut = text(standing(many), many)
  #expect(cut.utf8.count <= maxStatusBytes)
  #expect(cut.contains("\nreportsFailed - - - "))
  let shown = cut.split(separator: "\n").count { $0.hasPrefix("project-") }
  #expect(shown > 10)
  #expect(
    cut.contains(
      "cut: \(shown) of 200 such projects shown, by their slugs, and no call lists the others"))
}

/// A client's texts in the status: a version and a binary's name, each in its one field of its one line.
@Test(arguments: [
  "a\" 5 b\"", "a\nstanding: line\nreportsFailed", "a\u{2028}b", "a\u{202e}b", "a\"\u{301} b\\",
])
func aClientsTextInTheStatusEndsNoFieldAndBeginsNoLine(crafted: String) throws {
  let place = StatusPlace(project: "shop", service: "ios")
  func lines(_ text: String) -> [Substring] {
    let missing = NamedDebugID(DebugID(kind: .machO, id: "c0ffee"), binary: text)
    return AgentAnswersTests.text(
      [.noSymbolFile(place, missing: [missing])],
      [ProjectStatus(slug: "shop", services: [service(version: text)])]
    )
    .split(separator: "\n", omittingEmptySubsequences: false)
  }
  let plain = lines("plain")
  let found = lines(crafted)
  #expect(found.count == plain.count)
  let kind = SymbolFileKind.machO.rawValue
  let binary = quoted("\(kind) c0ffee \(crafted)", atMost: 200)
  let version = quoted("\(crafted) (212)", atMost: 200)
  for (line, plainLine) in zip(found, plain) {
    // but for the text itself and the characters an exit replaces, the line is the plain text's
    let expected = plainLine.replacing("\"plain (212)\"", with: version).replacing(
      "\"\(kind) c0ffee plain\"", with: binary)
    #expect(line == withoutActingCharacters(String(expected)))
  }
}

@Test func eachStatusLineSaysWhatItMeansAndWhatMendsIt() {
  let place = StatusPlace(project: "shop", service: "api")
  func missing(_ count: Int) -> [NamedDebugID] {
    (1...count).map { NamedDebugID(DebugID(kind: .elf, id: "file\($0)"), binary: nil) }
  }
  let words: [(StatusLine, String)] = [
    (
      .reportsWaiting(1, oldestAt: now),
      "reportsWaiting - - - unread: 1 report, the oldest since 2026-12-10T21:59:00Z, so groups lack their events: the "
        + "server's journal has the cause"
    ),
    (
      .reportsFailed(2),
      "reportsFailed - - - read failed: 2 reports, each read again later, so groups lack their events: the server's journal "
        + "has the cause"
    ),
    (.noSignal(place), "noSignal shop api - no batch ever arrived"),
    (
      .staleSignal(place, lastAt: now),
      "staleSignal shop api - no batch since 2026-12-10T21:59:00Z: is it still sending to vigil?"
    ),
    (
      .unsymbolicated(place, errors: 2, newest: ReportID(rawValue: 9)),
      "unsymbolicated shop api - in no group: 2 errors of the last 7 days, as a symbol file was missing or could not be read, "
        + "or as the day had made its 1000 new groups. vigil report --id 9, the newest, names the files and says what became of "
        + "each. "
    ),
    (
      .noSymbolFile(place, missing: missing(1)),
      #"noSymbolFile shop api "elf file1" 1 symbol file missing of releases that it named in the last \#(keptDays) days, so "#
    ),
    (
      .noSymbolFile(place, missing: missing(4)),
      #""elf file1","elf file2","elf file3" 4 symbol files missing, those of the newest release named first, of releases "#
    ),
    (
      .noSymbolFile(place, missing: missing(maxMissingCounted + 1)),
      "at least \(maxMissingCounted) symbol files missing, those"
    ),
    (
      .tooManyDebugIDs(
        place,
        [ReleaseName(version: "3.0", build: "9"), ReleaseName(version: "2.0", build: "8")]),
      #"tooManyDebugIDs shop api "3.0 (9)","2.0 (8)" 2 releases with 1000 debug ids, the most that vigil keeps of one: any "#
        + "other id that a call named of them was left out, so no noSymbolFile line says that a symbol file that only such an "
        + "id is of is missing, though errors may lack it. Anyone who has the app can send made-up ids. Upload the symbol files "
        + "of a release you made whether a line names them or not"
    ),
    (
      .tooManyNewReleases(place, day: now.day),
      "tooManyNewReleases shop api - 200 new releases on 2026-12-10 that nobody registered, the most of a day: a call of "
        + "that day whose own release is one more is answered 429 until 00:00 UTC ends the day, which an SDK sends again, and "
        + "the install's later batches wait behind it, its crashes too. Register a release you made, as its release step "
        + "does, and they are taken at once. A crash report that names one more, as one of the version before an update "
        + "does, is left out of the batch that brings it and is not sent again. Anyone who has the app can send made-up versions"
    ),
  ]
  for (line, expected) in words {
    let answer = text([line], [])
    #expect(answer.contains(expected), "\(answer)")
  }
}

/// A day of the apps' and one of the servers' are full for other reasons, leave out other things and are mended in other ways: an
/// app's key is in every copy of the app, and a server's error needs no symbol file.
@Test func aDaysLineSaysWhatIsSoOfItsSender() {
  let problemsAlone = "since 2026-12-10T19:59:00Z only problems of what its"
  let nothing = "nothing that its"
  let tillThen =
    "sent since 2026-12-10T21:59:00Z is stored, and from 2026-12-10T19:59:00Z till then only problems"
  let most = "\(rowsPerSenderDay) rows and \(bytesPerSenderDay >> 20) MiB that they have a day"
  let apps =
    "Where an app sent too much, it crashes or runs operations in a loop (vigil groups lists its crashes), or somebody else has "
    + "its key: never revoke that, as every copy of the app holds it"
  let newKey =
    "replace it: vigil-admin key create shop --kind server, give the new key to every server that has the old one, then "
    + "vigil-admin key revoke"
  let servers =
    "Where a server sent too much, it runs work or logs errors in a loop, or is called in one (vigil groups lists its errors), "
    + "or somebody else has its key: \(newKey)"
  let newGroups =
    "the most of a day: until 24:00 UTC an error whose group would be one more is in no group, and no call lists it; the next "
    + "day makes the group of one that comes again."
  let project = StatusPlace(project: "shop", service: nil)
  let lines: [(StatusLine, String)] = [
    (
      full(.app, rows: 400_000, mebibytes: 400),
      "dayFull shop - - 2026-12-10 until 24:00 UTC: \(problemsAlone) apps sent are stored, at 400000 rows and 400 MiB of the "
        + "\(most). All that came is counted all the same. \(apps)"
    ),
    (
      full(.app, rows: 500_000, mebibytes: 12, countsAlone: true),
      "dayFull shop - - 2026-12-10 until 24:00 UTC: \(nothing) apps \(tillThen), at 500000 rows and 12 MiB of the \(most). All "
        + "that came is counted all the same, but for two: an error whose frames need a symbol file is in no group, and only the "
        + "launch that it ended is counted; and the lines that a person sends to support are left out. \(apps)"
    ),
    (
      full(.server, rows: 400_000, mebibytes: 400),
      "dayFull shop - - 2026-12-10 until 24:00 UTC: \(problemsAlone) servers sent are stored, at 400000 rows and 400 MiB of the "
        + "\(most). All that came is counted all the same. \(servers)"
    ),
    (
      full(.server, rows: 500_000, mebibytes: 12, countsAlone: true),
      "dayFull shop - - 2026-12-10 until 24:00 UTC: \(nothing) servers \(tillThen), at 500000 rows and 12 MiB of the \(most). "
        + "All that came is counted all the same. \(servers)"
    ),
    (
      .tooManyNewGroups(project, of: .app, day: now.day),
      "tooManyNewGroups shop - - 1000 new groups on 2026-12-10 of what its apps sent, \(newGroups) A group is made for each "
        + "different stack or place in the source, so an app has a few new ones a day: anyone who has the app can send made-up "
        + "crashes, and vigil groups lists the groups"
    ),
    (
      .tooManyNewGroups(project, of: .server, day: now.day),
      "tooManyNewGroups shop - - 1000 new groups on 2026-12-10 of what its servers sent, \(newGroups) A group is made for each "
        + "function that logs an error, so a server has a few new ones a day: vigil groups lists them, and where they name "
        + "functions that its source has not, somebody else has its key: \(newKey)"
    ),
  ]
  for (line, expected) in lines {
    let said = text([line], []).split(separator: "\n").last { $0.contains(" shop - - ") }
    #expect(said.map(String.init) == expected)
  }
}

/// A full day is the first thing to know of a project, so what it says leaves room in the status of all for the project's
/// services, and for a line beside it.
@Test func theStatusOfAllHasAFullDayWithAnotherLineOfItsProject() {
  let answer = text(
    [
      full(.server, rows: rowsPerSenderDay, mebibytes: bytesPerSenderDay >> 20, countsAlone: true),
      .staleSignal(StatusPlace(project: "shop", service: "android"), lastAt: now),
    ],
    [ProjectStatus(slug: "shop", services: [service("android"), service("shop-api")])])
  #expect(answer.contains("\ndayFull shop - - 2026-12-10 until"), "\(answer)")
  #expect(answer.contains("\nstaleSignal shop android "), "\(answer)")
  #expect(answer.contains("\nshop shop-api "), "\(answer)")
}
