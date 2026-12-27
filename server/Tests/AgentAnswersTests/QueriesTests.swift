import Domain
import Testing

@testable import AgentAnswers

private let noon = Timestamp(rawValue: 1_797_940_800_000_000)
private func window(_ kind: ServiceKind = .app, keptFrom: Timestamp? = nil) -> ServiceWindow {
  ServiceWindow(
    project: "shop", service: kind == .app ? "ios" : "shop-api", kind: kind,
    window: Window(from: noon, to: noon.adding(3_600_000_000), keptFrom: keptFrom))
}
private let asked = "from=2026-12-22T12:00:00Z to=2026-12-22T13:00:00Z"

private func release(_ id: Int64, _ version: String? = nil) -> QueriedRelease {
  QueriedRelease(id: ReleaseID(rawValue: id), version: version ?? "\(id).0", build: "\(id)")
}

private func group(
  _ id: Int64, title: String = "cart is gone", events: Int = 12, releases: [Int64] = [2]
) -> QueriedGroup {
  QueriedGroup(
    id: GroupID(rawValue: id), title: title, outcome: .crash, events: events,
    seenBy: 10,
    byRelease: releases.map {
      QueriedGroup.Of(release: ReleaseID(rawValue: $0), events: 3, seenBy: 2)
    })
}

private func rows(_ answer: String) -> [String] {
  answer.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().map(String.init)
}

@Test func aServicesGroupsAreListedWithTheirNewestReleases() {
  let answer = GroupsAnswer(
    of: window(), releases: [release(5), release(4), release(3)],
    groups: [group(7, releases: [5, 4, 3, 2])], skipped: 0
  ).text
  #expect(
    answer == """
      groups project=shop service=ios \(asked); \
      --group <id> has one's reports, each read by vigil report, and its events by hour; \
      events are counted by the whole hour in which they happened, the window's first and last too, and installs are those of its reports that are stored; \
      12+ is at least 12, where a count stopped at the most it holds
      releases: r release(untrusted)
      5 "5.0 (5)"
      4 "4.0 (4)"
      3 "3.0 (3)"
      groups: id outcome events installs events/installs@r title(untrusted)
      7 crash 12 10 3/2@5,3/2@4,3/2@3,older "cart is gone"
      """)
}

/// Counts by release past a field's bytes are cut between two of them, never inside a number.
@Test func aGroupsReleasesAreCutBetweenTwo() throws {
  let releases = (1...10).map { Int64(1_000_000_000_000 + $0) }
  var one = group(7, releases: releases)
  one.byRelease = one.byRelease.map { of in
    var of = of
    of.events = 1_234_567
    return of
  }
  let answer = GroupAnswer(
    of: window(), releases: [], group: one, reports: [], skipped: 0, isCut: false, hours: []
  ).text
  let line = try #require(rows(answer).first { $0.hasPrefix("7 crash ") })
  let counts = try #require(line.split(separator: " ").dropFirst(4).first).split(separator: ",")
  #expect(counts.dropLast().allSatisfy { $0.hasPrefix("1234567/2@1000000000") }, "\(line)")
  #expect(counts.last == "+\(10 - (counts.count - 1))_more", "\(line)")
}

/// The next page's call names the window as this one read it, not the server's day by then, and counts from the first
/// group this one left out, by its rows' limit or by its bytes'.
@Test func aPageOfGroupsNamesTheCallOfTheNext() {
  let of = window(.server)
  let answer = GroupsAnswer(
    of: of, releases: [], groups: Listed([group(7), group(8)], of: 60), skipped: 50
  ).text
  #expect(answer.contains(" skip=50; "), "\(answer)")
  #expect(answer.contains("; cut: 2 of 60 groups shown, those with most events first"))
  #expect(answer.contains("\ngroups: id outcome events callers events/callers@r title"))
  #expect(
    answer.contains(
      "; events are counted by the whole hour in which they happened, the window's first and last too, and callers are "
        + "those that the runs of its stored reports' traces were for: an error of no run has none; "
    ),
    "\(answer)")
  #expect(
    rows(answer).last
      == "next: vigil groups --project shop --service shop-api --from 2026-12-22T12:00:00Z "
      + "--to 2026-12-22T13:00:00Z --skip 52")
  // each of releases of its own, whose names fill the answer: only those of the groups shown are named
  let long = String(repeating: "a", count: maxFieldBytes)
  let cut = GroupsAnswer(
    of: of, releases: (1...50).map { release($0, long) },
    groups: Listed((1...50).map { group($0, title: long, releases: [$0]) }, of: 50), skipped: 0
  ).text
  #expect(cut.utf8.count <= maxAnswerBytes)
  let shown = rows(cut).count { $0.contains(" crash ") }
  #expect((10..<50).contains(shown))
  #expect(cut.contains("; cut: \(shown) of 50 groups shown"), "\(cut.prefix(600))")
  #expect(rows(cut)[shown + 1].hasPrefix("groups: "), "\(cut)")
}

@Test func aQueryWithNoRowSaysNoDataAndNotWhatItWouldHold() {
  let of = window(keptFrom: noon.adding(60_000_000))
  let answer = GroupsAnswer(of: of, releases: [], groups: [], skipped: 0).text
  #expect(
    answer.contains("; partial: nothing older than 2026-12-22T12:01:00Z is kept; no data: "),
    "\(answer)")
  #expect(!answer.contains("events are counted"), "\(answer)")
  #expect(rows(answer) == [], "\(answer)")
  let past = GroupsAnswer(of: of, releases: [], groups: [], skipped: 9).text
  #expect(past.contains("; no data past the "), "\(past)")
}

@Test func aGroupIsItsNewestReportsAndItsHours() {
  func answer(reports: Int, isCut: Bool, skipped: Int, counted: Int = 12) -> String {
    GroupAnswer(
      of: window(), releases: [release(2)], group: group(7, events: counted),
      reports: (0..<reports).map {
        GroupReport(
          id: ReportID(rawValue: Int64(90 - $0)), receivedAt: noon.adding(120_000),
          at: noon.adding($0 == 0 ? -6 * 86_400_000_000 : 0), release: ReleaseID(rawValue: 2),
          instance: "i-1", isBodyKept: $0 == 0,
          traceID: $0 == 0 ? "0a" : nil)
      }, skipped: skipped, isCut: isCut,
      hours: skipped > 0 ? [] : [GroupHour(hour: noon.hour, events: 12)]
    ).text
  }
  #expect(
    answer(reports: 2, isCut: false, skipped: 0) == """
      groups project=shop service=ios \(asked) group=7; \
      vigil report --id <report> reads one, its body where it is kept; \
      events are counted by the whole hour in which they happened, the window's first and last too, and installs are those of its reports that are stored; \
      12+ is at least 12, where a count stopped at the most it holds
      releases: r release(untrusted)
      2 "2.0 (2)"
      group: id outcome events installs events/installs@r title(untrusted)
      7 crash 12 10 3/2@2 "cart is gone"
      reports: report happened arrived r body instance trace
      90 2026-12-16T12:00:00Z 2026-12-22T12:00:00.120Z 2 kept i-1 0a
      89 2026-12-22T12:00:00Z 2026-12-22T12:00:00.120Z 2 none i-1 -
      hours: hour events
      2026-12-22T12:00:00Z 12
      """)
  let second = answer(reports: 1, isCut: true, skipped: 20)
  #expect(second.contains("; cut: the newest 1 reports shown past those skipped"), "\(second)")
  #expect(!second.contains("\ngroup: "), "\(second)")
  #expect(rows(second).last?.hasSuffix(" --group 7 --skip 21") == true, "\(second)")
  // a server's events past its cap are counted with no report
  #expect(
    answer(reports: 0, isCut: false, skipped: 0).contains(
      "; no report of its events in the window is stored: "))
  #expect(
    answer(reports: 0, isCut: false, skipped: 0, counted: 0).contains(
      "; no data: no event of the group "))
}
