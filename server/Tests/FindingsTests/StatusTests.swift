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
        unregistered: nil, unsymbolicatedWeek: nil, newestPastTheNames: nil,
        fullOfNewReleases: nil, fullReleases: nil)
    ], fixes: fixes, setupGaps: (setupGaps, false), fullDays: [])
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

/// What a service stored of a day: rows sampled at `rate`, beside `others` that come whatever it is, a byte each.
private func stored(
  _ service: String, by origin: String? = nil, now rateNow: SamplingRate, _ sampled: Int,
  at rate: SamplingRate, others: Int = 0
) -> ServiceDay {
  var use = DayUse.none
  use.add(rows: sampled, bytes: sampled, sampledAt: rate)
  use.add(rows: others, bytes: others, sampledAt: nil)
  return ServiceDay(service: service, origin: origin ?? service, rate: rateNow, use: use)
}

private let hour: Int64 = 3_600_000_000

/// The day `daysAgo` that was full for everything `hours` after it began, and for problems after `countsAlone`.
private func full(
  _ services: [ServiceDay], daysAgo: Int64 = 0, hours: Int64 = 6, countsAlone: Int64? = nil
) -> FullDayFacts {
  let day = now.day - daysAgo
  let start = Timestamp(rawValue: day * 24 * hour)
  let all = services.reduce(DayUse.none) { $0 + $1.use }
  return FullDayFacts(
    day: ProjectDay(
      day: day, rows: all.rows.all, bytes: all.bytes.all,
      problemsAloneSince: start.adding(hours * hour),
      countsAloneSince: countsAlone.map { start.adding($0 * hour) }), services: services)
}

/// A server whose app sends it most of its traces lowers what it stores by the app's rate, not its own.
@Test func aFullDayNamesTheServiceThatSentMostAndTheRateOfTheOriginOfMostOfIt() throws {
  let quarter = try #require(SamplingRate(rawValue: 0.25))
  let end = Timestamp(rawValue: (now.day + 1) * 24 * hour)
  let found = try #require(
    fullDay(
      full([
        stored("api", now: .whole, 50_000, at: .whole),
        stored("api", by: "ios", now: quarter, 600_000, at: quarter),
        stored("ios", now: quarter, 100_000, at: quarter),
      ]), now: end))
  #expect(found.service == "api")
  #expect(found.servicesOwn == 650_000)
  #expect(found.origin == "ios")
  #expect(found.rate == quarter)
  #expect(found.bound == .rows)
  #expect(found.stored == 750_000)
  // in a quarter of the day 700,000 rows at a rate of 1/4 are 11,200,000 a day at 1, and the server's own took 50,000
  #expect(found.rateToHold == SamplingRate(rawValue: 0.0625))
}

/// What comes whatever the rate went on until nothing was stored, and where it fills a day alone no rate holds it.
@Test func noRateHoldsADayThatReportsFill() throws {
  let reports = stored("ios", now: .whole, 10, at: .whole, others: rowsPerProjectDay)
  let end = Timestamp(rawValue: (now.day + 1) * 24 * hour)
  #expect(try #require(fullDay(full([reports], countsAlone: 12), now: end)).rateToHold == nil)
  let none = stored("ios", now: .whole, 0, at: .whole, others: rowsPerProjectDay)
  #expect(try #require(fullDay(full([none], countsAlone: 12), now: end)).rateToHold == nil)
}

/// Its bytes are the bound that a day is told by where it is fuller of them, and the rate holds both.
@Test func aDayFullOfBytesIsToldByItsBytes() throws {
  var use = DayUse.none
  use.add(rows: 1_000, bytes: bytesPerProjectDay, sampledAt: .whole)
  let found = try #require(
    fullDay(
      full([ServiceDay(service: "ios", origin: "ios", rate: .whole, use: use)], hours: 24),
      now: now.adding(48 * hour)))
  #expect(found.bound == .bytes)
  #expect(found.stored == bytesPerProjectDay)
  #expect(found.rateToHold == SamplingRate(rawValue: shareForEverything))
}

/// What today did not store is missing till it is over, whatever mends the next. Yesterday's is told until the rate is one
/// that would have held it: the day's rows stay and say what they would have been at a rate of 1, so a rate lowered enough is not
/// asked to be lowered again.
@Test func aFullDayIsToldWhileItLastsAndThenTillTheRateIsLowEnough() throws {
  let tenth = try #require(SamplingRate(rawValue: 0.1))
  let half = try #require(SamplingRate(rawValue: 0.5))
  func day(_ rate: SamplingRate, daysAgo: Int64) -> FullDayFacts {
    // the whole share in a quarter of the day: a quarter of it holds
    full([stored("ios", now: rate, 750_000, at: .whole)], daysAgo: daysAgo)
  }
  func days(_ days: [FullDayFacts]) -> [Int64] {
    var project = sending("shop")
    project.fullDays = days
    return standingStatus(backlog: quiet, projects: [project], now: now).compactMap {
      if case .dayFull(shop, let full) = $0 { full.day } else { nil }
    }
  }
  #expect(try #require(fullDay(day(half, daysAgo: 1), now: now)).rateToHold?.rawValue == 0.25)
  #expect(days([day(half, daysAgo: 1)]) == [now.day - 1])
  #expect(days([day(tenth, daysAgo: 1)]) == [])
  #expect(days([day(tenth, daysAgo: 0)]) == [now.day])
  #expect(days([day(half, daysAgo: 0), day(half, daysAgo: 1)]) == [now.day])
  #expect(days([]) == [])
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
  let empty = ProjectFacts(
    slug: "empty", services: [], fixes: [], setupGaps: (0, false), fullDays: [])
  let never = ProjectFacts(
    slug: "new",
    services: [
      ServiceFacts(
        name: "api", lastBatchAt: nil, hasDeploy: false, unregistered: nil,
        unsymbolicatedWeek: .none,
        newestPastTheNames: nil, fullOfNewReleases: nil,
        fullReleases: nil)
    ], fixes: [], setupGaps: (0, false), fullDays: [])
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
