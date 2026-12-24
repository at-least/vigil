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
    ], fixes: fixes, setupGaps: (setupGaps, false), fullOfNewGroups: nil, fullDays: [])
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

/// What a service stored of a day: `sampled` rows by the rate of `origin`, beside `others` that come whatever it is, a byte each.
private func stored(
  _ service: String, by origin: String? = nil, now rate: SamplingRate = .whole, _ sampled: Int,
  others: Int = 0, bytesEach: Int = 1
) -> ServiceDay {
  var use = DayUse.none
  use.add(rows: sampled, bytes: sampled * bytesEach, isSampled: true)
  use.add(rows: others, bytes: others * bytesEach, isSampled: false)
  return ServiceDay(service: service, origin: origin ?? service, rate: rate, use: use)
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
@Test func aFullDayNamesTheServiceThatSentMostAndTheOriginOfMostOfIt() throws {
  let quarter = try #require(SamplingRate(rawValue: 0.25))
  let found = try #require(
    fullDay(
      full([
        stored("api", 50_000, others: 9),
        stored("api", by: "ios", now: quarter, 600_000),
        stored("ios", now: quarter, 100_000),
      ])))
  let ofApi = DayUse(
    rows: Portion(all: 650_009, sampled: 650_000), bytes: Portion(all: 650_009, sampled: 650_000))
  #expect(
    found.ofRows
      == FullDaySender(service: "api", use: ofApi, origin: .init(service: "ios", rate: quarter)))
  #expect(found.ofBytes == nil)
  #expect(!found.isOfDroppedBodies)
}

/// A rate that sampled nothing of what came lowers none of it, whichever service has the first name.
@Test func aFullDayOfWhichNothingWasSampledHasNoOrigin() throws {
  let found = try #require(
    fullDay(full([stored("api", 0, others: 750_000), stored("api", by: "ios", 0, others: 9)])))
  #expect(try #require(found.ofRows).origin == nil)
}

/// The most of the rows or of the bytes is named where those reached the bound: a service that sent the most of what left
/// the day room did not fill it. Bodies that the worker dropped since were bytes.
@Test func aFullDayNamesTheServiceOfTheMostOfWhatReachedTheBound() throws {
  func named(_ services: [ServiceDay], countsAlone: Int64? = nil) throws -> [String?] {
    let found = try #require(fullDay(full(services, countsAlone: countsAlone)))
    return [found.ofRows?.service, found.ofBytes?.service]
  }
  let crashing = stored("ios", 50, others: 1, bytesEach: bytesPerProjectDay / 50)
  #expect(try named([stored("api", 750_000), crashing]) == ["api", "ios"])
  #expect(try named([stored("api", 749_000), crashing]) == [nil, "ios"])
  #expect(
    try named([stored("api", 750_000), stored("ios", 9, bytesEach: 1_000_000)]) == ["api", nil])
  // of a day that stored nothing past its whole number, three quarters of the rows did not fill it
  #expect(try named([stored("api", 750_000), crashing], countsAlone: 12) == [nil, "ios"])
  let dropped = [stored("api", 40_000), stored("ios", 50, bytesEach: 1_000_000)]
  #expect(try named(dropped) == [nil, "ios"])
}

/// A bound that was reached stays so, though the bodies that reached it are dropped.
@Test func aFullDayThatHoldsLessThanItsBoundWasFilledByBodiesThatAreDroppedSince() throws {
  func isOfDroppedBodies(_ rows: Int, countsAlone: Int64? = nil) throws -> Bool {
    try #require(fullDay(full([stored("ios", rows)], countsAlone: countsAlone))).isOfDroppedBodies
  }
  #expect(try !isOfDroppedBodies(750_000))
  #expect(try isOfDroppedBodies(749_999))
  #expect(try !isOfDroppedBodies(1_000_000, countsAlone: 12))
  #expect(try isOfDroppedBodies(999_999, countsAlone: 12))
}

@Test func aFullDayIsToldTheDayItIsAndTheNext() {
  func days(_ days: [FullDayFacts]) -> [Int64] {
    var project = sending("shop")
    project.fullDays = days
    return standingStatus(backlog: quiet, projects: [project], now: now).compactMap {
      if case .dayFull(shop, let full) = $0 { full.day.day } else { nil }
    }
  }
  let (today, yesterday) = (
    full([stored("ios", 750_000)]), full([stored("ios", 750_000)], daysAgo: 1)
  )
  #expect(days([yesterday]) == [now.day - 1])
  #expect(days([today, yesterday]) == [now.day])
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
    newestUnreadable: ReportID(rawValue: 7), areReleasesUnread: false)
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
    slug: "empty", services: [], fixes: [], setupGaps: (0, false), fullOfNewGroups: nil,
    fullDays: [])
  let never = ProjectFacts(
    slug: "new",
    services: [
      ServiceFacts(
        name: "api", lastBatchAt: nil, hasDeploy: false, unregistered: nil,
        unsymbolicatedWeek: .none,
        newestPastTheNames: nil, fullOfNewReleases: nil,
        fullReleases: nil)
    ], fixes: [], setupGaps: (0, false), fullOfNewGroups: nil, fullDays: [])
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
