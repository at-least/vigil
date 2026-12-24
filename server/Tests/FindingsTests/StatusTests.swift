import Domain
import Testing

@testable import Findings

private let quiet = Backlog(waiting: 0, oldestWaitingAt: nil, failed: 0)

private let ios = StatusPlace(project: "shop", service: "ios")
private let shop = StatusPlace(project: "shop", service: nil)

/// A project of the service `ios`, which sent `secondsAgo`.
private func sending(
  _ slug: String, secondsAgo: Int64 = 60, hasDeploy: Bool = true, fixes: [FixFacts] = [],
  setupGaps: Int = 0
) -> ProjectFacts {
  ProjectFacts(
    slug: slug,
    services: [
      ServiceFacts(
        name: "ios", lastBatchAt: now.adding(-secondsAgo * 1_000_000), hasDeploy: hasDeploy,
        unregistered: nil, unsymbolicatedWeek: nil, newestPastTheNames: nil, rowsByDay: [],
        fullOfNewReleases: nil, fullReleases: nil)
    ], fixes: fixes, setupGaps: (setupGaps, false))
}

@Test func aServicePastTheOperationNamesIsAStatusLine() {
  var project = sending("shop")
  project.services[0].newestPastTheNames = ["GET /orders/17"]
  #expect(
    standingStatus(backlog: quiet, projects: [project], now: now) == [
      .tooManyOperationNames(ios, newest: ["GET /orders/17"])
    ])
}

@Test func aDayFullOfNewReleasesIsAStatusLine() {
  var project = sending("shop")
  project.services[0].fullOfNewReleases = now.day - 1
  #expect(
    standingStatus(backlog: quiet, projects: [project], now: now) == [
      .tooManyNewReleases(ios, day: now.day - 1)
    ])
  // the first batch of an app that a stranger filled the day of is refused, which is why none ever arrived
  project.services[0].lastBatchAt = nil
  #expect(
    standingStatus(backlog: quiet, projects: [project], now: now) == [
      .noSignal(ios), .tooManyNewReleases(ios, day: now.day - 1),
    ])
}

@Test func releasesFullOfDebugIDsAreAStatusLine() {
  var project = sending("shop")
  let full: Listed = [ReleaseName(version: "2.0", build: "212")]
  project.services[0].fullReleases = full
  #expect(
    standingStatus(backlog: quiet, projects: [project], now: now) == [.tooManyDebugIDs(ios, full)])
}

/// Rows sampled at `rate`, beside `others` that come whatever it is.
private func rows(_ sampled: Int, at rate: SamplingRate, others: Int = 0) -> RowsWritten {
  var rows = RowsWritten.none
  rows.add(sampled, sampledAt: rate)
  rows.add(others, sampledAt: nil)
  return rows
}

/// A server whose app sends it most of its traces lowers its rows by the app's rate, not its own, and by no rate those
/// that come whatever it is.
@Test func aDayPastTheRowsBudgetNamesTheRateOfTheOriginOfMostOfThem() throws {
  let quarter = try #require(SamplingRate(rawValue: 0.25))
  func past(_ origins: [DayOfRows.Origin]) -> RowsPastBudget? {
    rowsPastBudget(DayOfRows(day: 20_000, origins: origins))
  }
  let own = DayOfRows.Origin(
    service: "api", rate: .whole, rows: rows(100_000, at: .whole, others: 100_000))
  #expect(
    past([
      .init(service: "ios", rate: quarter, rows: rows(rowsPerDayBudget - 200_000, at: quarter)),
      own,
    ]) == nil)
  let app = DayOfRows.Origin(
    service: "ios", rate: quarter, rows: rows(1_600_000, at: quarter, others: 400_000))
  let found = try #require(past([app, own]))
  #expect(found.rows == 2_200_000)
  #expect(found.origin == "ios")
  #expect(found.rate == quarter)
  // what is not sampled of the app's, and the server's own
  #expect(found.otherRows == 600_000)
  // 400,000 of the app's sampled rows are left room for, a quarter of them
  #expect(found.rateToHold == SamplingRate(rawValue: 0.0625))
  // what no rate leaves out is past it alone
  let problems = DayOfRows.Origin(
    service: "ios", rate: .whole, rows: rows(10, at: .whole, others: rowsPerDayBudget))
  #expect(try #require(past([problems])).rateToHold == nil)
  let none = DayOfRows.Origin(
    service: "ios", rate: .whole, rows: rows(0, at: .whole, others: rowsPerDayBudget + 1))
  #expect(try #require(past([none])).rateToHold == nil)
}

/// The rate is changed at once and the day's rows stay: what they say is of the rate they were sampled at, so a rate that
/// was lowered enough is not asked to be lowered again, and one not lowered enough is asked for the same rate.
@Test func aDayPastTheRowsBudgetIsToldTillTheRateIsLowEnough() throws {
  let tenth = try #require(SamplingRate(rawValue: 0.1))
  let half = try #require(SamplingRate(rawValue: 0.5))
  func toHold(now rate: SamplingRate) -> SamplingRate? {
    rowsPastBudget(
      DayOfRows(
        day: 20_000,
        origins: [
          .init(service: "ios", rate: rate, rows: rows(4 * rowsPerDayBudget, at: .whole))
        ]))?.rateToHold
  }
  #expect(toHold(now: .whole) == SamplingRate(rawValue: 0.25))
  #expect(toHold(now: half) == SamplingRate(rawValue: 0.25))
  #expect(toHold(now: tenth) == nil)
}

@Test func theNewestDayPastTheRowsBudgetIsTheOneLine() {
  func day(_ day: Int64, _ count: Int) -> DayOfRows {
    DayOfRows(
      day: day, origins: [.init(service: "ios", rate: .whole, rows: rows(count, at: .whole))])
  }
  func days(_ days: [DayOfRows]) -> [Int64] {
    var project = sending("shop")
    project.services[0].rowsByDay = days
    return standingStatus(backlog: quiet, projects: [project], now: now).compactMap {
      if case .rowsPastBudget(ios, let past) = $0 { past.day } else { nil }
    }
  }
  let (over, under) = (rowsPerDayBudget + 1, rowsPerDayBudget)
  #expect(days([day(8, over), day(7, over)]) == [8])
  #expect(days([day(8, under), day(7, over)]) == [7])
  #expect(days([day(8, under), day(7, under)]) == [])
}

@Test func aProjectThatSendsAndWasDeployedHasNoStatusLine() {
  #expect(standingStatus(backlog: quiet, projects: [sending("shop")], now: now) == [])
}

@Test func reportsWaitingLessThanTenMinutesAreNoBacklog() {
  func lines(minutes: Int64) -> [StatusLine] {
    standingStatus(
      backlog: Backlog(
        waiting: 3, oldestWaitingAt: now.adding(-minutes * 60_000_000), failed: 0),
      projects: [], now: now)
  }
  #expect(lines(minutes: 9) == [])
  #expect(lines(minutes: 10) == [.reportsWaiting(3, oldestAt: now.adding(-10 * 60_000_000))])
}

@Test func aSignalIsStaleFromADayOld() {
  func lines(secondsAgo: Int64) -> [StatusLine] {
    standingStatus(backlog: quiet, projects: [sending("shop", secondsAgo: secondsAgo)], now: now)
  }
  #expect(lines(secondsAgo: 24 * 3_600 - 1) == [])
  #expect(
    lines(secondsAgo: 24 * 3_600) == [
      .staleSignal(ios, lastAt: now.adding(-24 * 3_600_000_000))
    ])
}

@Test func oneUnsymbolicatedErrorOfTheWeekIsAStatusLine() {
  let week = UnsymbolicatedWeek(
    errors: 1, missing: [DebugID(kind: .elf, id: "c0ffee")], awaited: 1, lastMinute: now.minute,
    newestUnreadable: ReportID(rawValue: 7))
  func lines(_ week: UnsymbolicatedWeek?) -> [StatusLine] {
    var project = sending("shop")
    project.services[0].unsymbolicatedWeek = week
    return standingStatus(backlog: quiet, projects: [project], now: now)
  }
  #expect(lines(nil) == [])
  #expect(lines(week) == [.unsymbolicated(ios, week)])
  // the minute is counted while any of it is within the week
  #expect(
    week.endsAt
      == Timestamp(rawValue: (now.minute + 1) * 60_000_000).adding(untrackedWeek))
}

/// Whether the service has a deploy or not: what runs beside it unregistered is judged by none.
@Test(arguments: [true, false]) func anUnregisteredReleaseIsAStatusLine(hasDeploy: Bool) {
  let releases = UnregisteredReleases(
    newest: [ReleaseName(version: "2.0", build: "212")], step: "register it")
  var project = sending("shop")
  project.services[0].hasDeploy = hasDeploy
  project.services[0].unregistered = releases
  #expect(
    standingStatus(backlog: quiet, projects: [project], now: now)
      == (hasDeploy ? [] : [.noDeploy(ios)]) + [.unregistered(ios, releases)])
}

@Test func aFixNoDeploySettledInAWeekIsAStatusLineWhileNoneThatHoldsItWatches() {
  let declared = Timestamp(rawValue: now.rawValue - 7 * 86_400_000_000)
  let decided = FixDeploy(
    deploy: DeployID(rawValue: 3), registeredAt: nil,
    verification: .decided(
      verdict: .inconclusive(reason: .deadline),
      evidence: Evidence(
        service: .app, lookedAt: declared.adding(-1),
        before: Exposure(units: .whole(0), crashed: .whole(0)),
        after: Exposure(units: .whole(0), crashed: .whole(0)),
        unitsToDecide: Sampled(records: 100),
        unsymbolicated: .none, pendingReports: 0), found: .nothing))
  let watching = FixDeploy(
    deploy: DeployID(rawValue: 4), registeredAt: now,
    verification: .made(firstLookAt: now))
  func lines(declaredAt: Timestamp, _ deploys: [FixDeploy]) -> [StatusLine] {
    standingStatus(
      backlog: quiet,
      projects: [
        sending(
          "shop",
          fixes: [
            FixFacts(
              finding: FindingID(rawValue: 1), rule: .anyEvent, commit: commit,
              declaredAt: declaredAt,
              deploys: deploys)
          ])
      ], now: now)
  }
  #expect(lines(declaredAt: declared.adding(1), [decided]) == [])
  #expect(
    lines(declaredAt: declared, [decided]) == [
      .unsettledFix(
        shop, finding: FindingID(rawValue: 1), commit: commit, declaredAt: declared,
        [UnsettledFix(deploy: DeployID(rawValue: 3), why: .decidedBefore)])
    ])
  #expect(lines(declaredAt: declared, [decided, watching]) == [])
}

@Test func theStatusLinesStandInOneOrderTheServersFirstThenEachProjects() {
  let empty = ProjectFacts(slug: "empty", services: [], fixes: [], setupGaps: (0, false))
  let never = ProjectFacts(
    slug: "new",
    services: [
      ServiceFacts(
        name: "api", lastBatchAt: nil, hasDeploy: false, unregistered: nil,
        unsymbolicatedWeek: .none,
        newestPastTheNames: nil, rowsByDay: [], fullOfNewReleases: nil,
        fullReleases: nil)
    ], fixes: [], setupGaps: (0, false))
  let stale = FixFacts(
    finding: FindingID(rawValue: 2), rule: .anyEvent, commit: commit,
    declaredAt: Timestamp(rawValue: now.rawValue - 8 * 86_400_000_000), deploys: [])
  #expect(
    standingStatus(
      backlog: Backlog(waiting: 0, oldestWaitingAt: nil, failed: 2),
      // a service nothing arrived for has no deploy either, and one line says so
      projects: [empty, never, sending("shop", hasDeploy: false, fixes: [stale], setupGaps: 2)],
      now: now)
      == [
        .reportsFailed(2), .noSignal(StatusPlace(project: "empty", service: nil)),
        .noSignal(StatusPlace(project: "new", service: "api")), .noDeploy(ios),
        .unsettledFix(
          shop, finding: FindingID(rawValue: 2), commit: commit,
          declaredAt: stale.declaredAt, []),
        .setupGap(shop, gaps: 2, isAtLeast: false),
      ])
}
