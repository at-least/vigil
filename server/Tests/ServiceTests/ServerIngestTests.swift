import Budget
import Domain
import Foundation
import Reports
import Testing
import VigilServerWire

@testable import Ingest
@testable import Service
@testable import Store

// What a server's batch's runs and errors are counted as where a name, a word or the day has no more places.

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)

private func rule(_ flow: String) -> API.ServerSent {
  .flow(API.FlowRule(name: flow, faults: ["down"], repeatedAfter: 3, followedBy: []))
}

extension Service {
  fileprivate func send(
    _ records: [API.ServerSent], version: String = "c1",
    environment: API.ServerEnvironment = .production, daysLater: Int64 = 0,
    of service: String = "shop-api"
  ) async throws -> StoredBatch {
    let arrival = now.adding(daysLater * 86_400_000_000)
    return try await store(
      try serverBatch(
        records, version: version, environment: environment, of: service, at: arrival),
      of: shop, at: arrival)
  }

  /// Each row of runs by the hour: the name, the outcome, the word, the hours ago, the release and the runs.
  fileprivate func hours() async throws -> [String] {
    let names = try await texts("run_names", ["id", "name"], by: "id")
    let ends = try await texts("run_ends", ["id", "name_id", "outcome", "word"], by: "id")
    let releases = try await texts("releases", ["id", "version"], by: "id")
    return try await texts(
      "run_hours", ["end_id", "release_id", "hour", "runs"], by: "end_id"
    ).map { hour in
      func row(_ id: String, of rows: [[String]]) throws -> [String] {
        let found = rows.first { $0[0] == id }
        return try #require(found)
      }
      let end = try row(hour[0], of: ends)
      let name = try row(end[1], of: names)
      let release = try row(hour[1], of: releases)
      let ago = now.hour - (try #require(Int64(hour[2])))
      return [name[1], end[2], end[3], "\(ago)", release[1], hour[3]].joined(separator: "|")
    }.sorted()
  }

  /// The names with their kinds and whether production ran them.
  fileprivate func names() async throws -> [String] {
    try await texts("run_names", ["name", "kind", "counts"], by: "name").map {
      $0.joined(separator: "|")
    }
  }

  /// Without the storage class of each value.
  fileprivate func texts(_ table: String, _ columns: [String], by first: String) async throws
    -> [[String]]
  {
    try await store.storedRows(table, columns, by: first).map {
      $0.map { value in
        value.firstIndex(of: " ").map { String(value[value.index(after: $0)...]) } ?? value
      }
    }
  }

  /// Makes rows of counts on the servers' day until it has made `most`, by launches of an hour each long ago, and `past` more.
  fileprivate func fillTheDaysCounts(to most: Int, past: Int = 0, of server: ServiceID) async throws
  {
    let made = try await texts("sender_days", ["new_counts"], by: "day").first.map { Int($0[0]) }
    let there = try #require(made ?? 0)
    let rows = try await texts("launch_hours", ["hour"], by: "hour").count
    try await store.write { tx in
      let release = try tx.ensureRelease(service: server, version: "full", build: "", at: now)
      let day = ArrivalDay(service: server, sender: .server, at: now)
      for number in rows..<rows + most - there + past {
        try tx.countLaunch(
          of: release, at: Timestamp(rawValue: Int64(number) * 3_600_000_000), isCrashed: false,
          on: day)
      }
    }
  }
}

/// On a day that has made its new rows of counts, what comes under names, words, releases and hours of its own makes no row
/// of its own: each run is counted under `(other)` by its outcome, in its release and its hour, so that no run is lost. One
/// whose row is there is counted in it, and the batch that finds the day so is the one that says it. The next day has places.
@Test func pastTheDaysCountsARunIsCountedUnderOtherByItsOutcome() async throws {
  try await withService { service, _, server in
    _ = try await service.send([run("kept")])
    try await service.fillTheDaysCounts(to: maxNewRunCountsPerDay - 1, of: server)
    let last = try await service.send([run("last")])
    #expect(last.isFirstPastTheCounts)
    #expect(last.runsPastTheCounts == 0)
    let past = try await service.send(
      [run("kept"), run("kept"), run("kept", hoursAgo: 2)]
        + (0..<30).map { run("a \($0)") }
        + (0..<20).map { run("last", .work, .failed, word: "w \($0)") }
        + [run("b", .work, .refused, word: "no", hoursAgo: 1)])
    #expect(past.runsPastTheCounts == 52)
    #expect(past.runs == 54, "each has its own row, with its own name")
    #expect(!past.isFirstPastTheCounts, "said once a day")
    let ofANewRelease = try await service.send([run("kept"), run("last")], version: "c2")
    #expect(ofANewRelease.runsPastTheCounts == 2)
    #expect(
      try await service.hours() == [
        "(other)|failed||0|c1|20", "(other)|ok||0|c1|30", "(other)|ok||0|c2|2",
        "(other)|ok||2|c1|1", "(other)|refused||1|c1|1", "kept|ok||0|c1|3", "last|ok||0|c1|1",
      ])
    #expect(
      try await service.texts("sender_days", ["new_counts"], by: "day")
        == [["\(maxNewRunCountsPerDay)"]])
    let ofTheNextDay = try await service.send([run("kept", hoursAgo: 2)], daysLater: 1)
    #expect(ofTheNextDay.runsPastTheCounts == 0)
    #expect(try await service.hours().contains("kept|ok||2|c1|1"))
  }
}

/// Where the day has fewer places than a batch wants, the ends that ran most have them, then the ones that are there longest, and
/// of one end the older hour: so what is counted by its own name is no matter of chance.
@Test func theDaysLastPlacesGoToWhatRanMost() async throws {
  try await withService { service, _, server in
    try await service.fillTheDaysCounts(to: maxNewRunCountsPerDay - 5, of: server)
    // each twice in its hour, the one with the most runs last, and one end in two hours
    let past = try await service.send(
      (1...9).flatMap { [run("\($0)"), run("\($0)")] }
        + [run("3", hoursAgo: 4), run("3", hoursAgo: 4)] + (0..<3).map { _ in run("most") }
        + [run("once")])
    #expect(past.runsPastTheCounts == 13)
    #expect(
      try await service.hours() == [
        "(other)|ok||0|c1|13", "1|ok||0|c1|2", "2|ok||0|c1|2", "3|ok||0|c1|2", "3|ok||4|c1|2",
        "most|ok||0|c1|3",
      ])
  }
}

/// What is counted under `(other)` is written by its outcome and its hour, so a batch writes the same rows in the same order in
/// every process.
@Test func whatIsPastTheDaysPlacesIsWrittenInAnOrder() async throws {
  try await withService { service, _, server in
    try await service.fillTheDaysCounts(to: maxNewRunCountsPerDay, of: server)
    // the ends of each service are made as they are first written; an hour of its own gives each batch other keys
    for hours in 0..<8 {
      _ = try await service.send(
        [API.Outcome.refused, .ok, .failed].map { run("a", .work, $0, hoursAgo: hours) },
        of: "api-\(hours)")
    }
    let others = try await service.texts("run_names", ["id", "name"], by: "id")
      .filter { $0[1] == "(other)" }.map { $0[0] }
    #expect(others.count == 8)
    let ends = try await service.texts("run_ends", ["name_id", "outcome"], by: "id")
    for name in others {
      let outcomes = ends.filter { $0[0] == name }.map { $0[1] }
      #expect(outcomes == ["failed", "ok", "refused"])
    }
  }
}

/// The errors have the last quarter of the day's new rows of counts, which no run takes. Past those one is counted where its
/// group has a row of its release and hour, and in no group else; a launch is counted whatever the day made.
@Test func anErrorPastTheDaysCountsIsCountedInNoGroupAndALaunchStill() async throws {
  try await withService { service, _, server in
    try await service.fillTheDaysCounts(to: maxNewRunCountsPerDay, of: server)
    #expect(try await service.send([error("a"), run("r")]).inNoGroup == 0)
    try await service.fillTheDaysCounts(to: maxNewCountsPerDay, past: 5, of: server)
    let past = try await service.send([error("a"), error("a", hoursAgo: 1), error("b")])
    #expect(past.inNoGroup == 2)
    #expect(past.reports == 3)
    #expect(try await service.texts("group_hours", ["events"], by: "hour") == [["2"]])
    #expect(try await service.texts("groups", ["title"], by: "id").count == 1)
    let launches = try await service.texts("launch_hours", ["hour"], by: "hour").count
    // the error's hour has the place of one, and the run got none
    #expect(launches == maxNewCountsPerDay - 1 + 5)
  }
}

/// The names, the parts and the words that debug builds alone ran take none of production's places, and have as many of their
/// own; a debug batch past them names nothing, as it counts in nothing. The first run in production makes one production's,
/// where that has a place.
@Test func whatDebugBuildsRanTakesNoPlaceOfProductions() async throws {
  try await withService { service, _, _ in
    let words = (1...maxWordsPerName + 5).map { run("a", .work, .failed, word: "debug \($0)") }
    let ofDebug = try await service.send(
      words + (2...maxRunNames + 5).map { run("debug \($0)") }, environment: .debug)
    #expect(ofDebug.others == PastTheBounds(), "it counts in nothing")
    #expect(ofDebug.runs == words.count + maxRunNames + 4)
    #expect(try await service.hours() == [])
    let names = try await service.names()
    let ofProduction = names.filter { $0.hasSuffix("|1") }
    #expect(ofProduction == [])
    #expect(names.count == maxRunNames + 1)

    let first = try await service.send([
      run("a", .work, .failed, word: "own"), run("a", .work, .failed, word: "debug 1"),
      run("debug 2", .request),
    ])
    #expect(first.others == PastTheBounds())
    #expect(
      try await service.hours() == [
        "a|failed|debug 1|0|c1|1", "a|failed|own|0|c1|1", "debug 2|ok||0|c1|1",
      ])
    let ofProductionNow = try await service.names().filter { $0.hasSuffix("|1") }
    #expect(ofProductionNow == ["a|work|1", "debug 2|request|1"])

    let filling = try await service.send((3...maxRunNames).map { run("own \($0)") })
    #expect(filling.others == PastTheBounds())
    let past = try await service.send([run("debug 3"), run("one more")])
    #expect(past.others.names == 2)
    #expect(past.others.first == "debug 3")
    #expect(try await service.hours().contains("(other)|ok||0|c1|2"))
    #expect(try await service.names().contains("debug 3|work|0"))
  }
}

/// `(other)` has the kind of its sender's work, whatever kind comes past the bound first or after, and a rule makes no row of
/// it, neither one past the bound nor one that names it: were it a flow, its `ok` runs would be kept as long as a flow's.
@Test(arguments: [API.OperationKind.flow, .request])
func theNameOfTheOthersKeepsItsKind(first: API.OperationKind) async throws {
  try await withService { service, _, _ in
    _ = try await service.send([rule("(other)")])
    #expect(try await service.names() == [])
    _ = try await service.send((1...maxRunNames).map { run("own \($0)") })
    let ofARule = try await service.send([rule("a flow past the bound")])
    #expect(ofARule.others.names == 1)
    #expect(try await service.names().count == maxRunNames)
    for kind in [first, .flow, .work, .request] {
      _ = try await service.send([run("past", kind), run("(other)", kind), rule("(other)")])
      #expect(try await service.names().first == "(other)|work|1")
    }
    #expect(try await service.hours().first == "(other)|ok||0|c1|8")
    #expect(Set(try await service.texts("run_names", ["rule"], by: "name")) == [["NULL"]])
  }
}

/// What the process says that started last stands, however much longer a later batch of one that started before it was on its way: by the start
/// that this batch gives, the process would have started last.
@Test func aSlowerBatchOfAnEarlierProcessReplacesNoRule() async throws {
  func rule(repeatedAfter count: Int) -> PlannedRule {
    PlannedRule(
      flow: "order",
      rule: FlowRule(
        faults: [], repeatedAfter: count, longestSilenceSeconds: nil, followedBy: []))
  }
  func held(by service: Service) async throws -> [[String]] {
    try await service.texts("run_names", ["rule"], by: "name")
  }
  try await withService { service, _, _ in
    var earlier = ShopProcess(instance: "earlier", startedAt: morning.adding(-10_000))
    let later = ShopProcess(release: "c2", instance: "later", startedAt: morning)
    let now = morning.adding(aMinute)
    try await service.take(earlier.sent(rules: [rule(repeatedAfter: 5)]), at: now)
    let saidFirst = try await held(by: service)
    try await service.take(later.sent(rules: [rule(repeatedAfter: 7)]), at: now)
    let saidLast = try await held(by: service)
    try #require(saidLast != saidFirst)
    earlier.startedAt = earlier.startedAt.adding(18_000)
    try await service.take(earlier.sent(rules: [rule(repeatedAfter: 5)]), at: now.adding(aMinute))
    #expect(try await held(by: service) == saidLast)
  }
}

/// Two texts whose characters are the same to a reader and whose bytes are not are two names and two words, as the database
/// has them, whether they come in one batch or in two.
@Test func aNameAndAWordAreToldApartByTheirBytes() async throws {
  let (composed, decomposed) = ("caf\u{e9}", "cafe\u{301}")
  try await withService { service, _, _ in
    let runs = [composed, decomposed].flatMap {
      [run($0), run("a", .work, .failed, word: $0)]
    }
    for times in 1...2 {
      _ = try await service.send(runs)
      let hours = try await service.hours()
      #expect(hours.count == 4, "\(hours)")
      let countedSo = hours.count { $0.hasSuffix("|\(times)") }
      #expect(countedSo == 4, "\(hours)")
    }
  }
}

/// Its read made to fail, as no error a server sends does: what is said names its site and not its message.
@Test func aServersErrorThatIsNotReadIsNamedByItsSite() throws {
  let batch = try serverBatch([error("place(_:)", saying: "card 4242 declined")], at: now)
  guard case .logged(let error)? = batch.reports.first?.content else {
    Issue.record("the batch has no error")
    return
  }
  #expect(try readServerError(error).read.exceptions.map(\.message) == ["card 4242 declined"])
  let refused = #expect(throws: ServerErrorNotGrouped.self) {
    _ = try readServerError(error, budget: WorkBudget(bytes: 0, steps: 0))
  }
  #expect(refused == ServerErrorNotGrouped(site: error.site, unread: .tooMuchWork))
  #expect(
    refused?.description
      == "a fault of vigil's: a server's logged error at Shop/Orders.swift:1 was not read (tooMuchWork), so its "
      + "batch is not stored")
}

/// No server's record holds such an error, as its site is a source's place: the frame of a class R8 renamed, read without
/// its mapping, makes no group. Its batch fails whole, and is stored under the same id once each of its errors is grouped.
@Test func aServersErrorThatMakesNoGroupFailsItsBatch() async throws {
  try await withService { service, _, _ in
    let sound = try serverBatch([error("a"), error("b")], at: now)
    var ungrouped = sound
    guard case .logged(var second) = ungrouped.reports[1].content else {
      Issue.record("the second is no error")
      return
    }
    second.site = .jvm([
      LoggedError.JVMFrame(className: "a.b", method: "c", file: "r8-map-id-0a1b", line: 1)
    ])
    ungrouped.reports[1].content = .logged(second)
    let failure = await #expect(throws: IngestFailure.self) {
      _ = try await service.ingest(ungrouped, project: shop, now: now)
    }
    guard case .unexpected(let failed)? = failure else {
      Issue.record("wanted IngestFailure.unexpected, got \(String(describing: failure))")
      return
    }
    #expect(
      failed as? ServerErrorNotGrouped == ServerErrorNotGrouped(site: second.site, unread: nil))
    #expect(
      "\(failed)"
        == "a fault of vigil's: a server's logged error at a.b.c was read and made no group, so its batch is not stored"
    )
    for table in ["batches", "releases", "instances", "groups", "reports", "group_hours"] {
      #expect(try await service.store.countedRows(of: table) == 0, "\(table)")
    }
    #expect(try await service.store(sound, of: shop, at: now).reports == 2)
  }
}

/// A batch is stored once a project, so another project's key may send the same: each has its own rows and its own counts.
@Test func theSameBatchOfTwoProjectsIsStoredInEach() async throws {
  try await withService { service, _, _ in
    let notes = try await service.store.write { tx in
      try #require(try tx.insertProject(slug: "notes"))
    }
    let batch = try serverBatch([run("pay"), error("a")], at: now)
    for project in [shop, notes] {
      let stored = try await service.store(batch, of: project, at: now)
      #expect(stored.runs == 1)
      #expect(stored.reports == 1)
      #expect(try await service.ingest(batch, project: project, now: now) == .alreadyStored)
    }
    #expect(try await service.hours() == ["pay|ok||0|c1|1", "pay|ok||0|c1|1"])
    #expect(try await service.texts("group_hours", ["events"], by: "group_id") == [["1"], ["1"]])
    #expect(try await service.texts("reports", ["group_id"], by: "id") == [["1"], ["2"]])
  }
}

/// It is stored and shown, and counted in nothing.
@Test func aDebugServersErrorJoinsNoGroup() async throws {
  try await withService { service, _, _ in
    let sent = try await service.send([error("a")], environment: .debug)
    #expect(sent.reports == 1)
    #expect(sent.inNoGroup == 0)
    #expect(try await service.texts("reports", ["group_id"], by: "id") == [["NULL"]])
    for table in ["groups", "group_hours"] {
      #expect(try await service.store.countedRows(of: table) == 0, "\(table)")
    }
  }
}
