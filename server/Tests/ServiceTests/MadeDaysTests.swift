import Domain
import Foundation
import Testing
import VigilHarness

@testable import Blobs
@testable import Service
@testable import Store

// The rules tried on made days: with nothing wrong they open nothing, and each planted fault opens its one problem. A shop of less
// traffic is what the gate has time for; server/SPEC.md 8 names the command for the whole one, for a month of many seeds, and for the costs.

private func setting(_ name: String) -> Int? {
  ProcessInfo.processInfo.environment[name].flatMap(Int.init)
}

private let perDay = Double(setting("VIGIL_MADE_PER_DAY") ?? 5_000)

/// What came of the days, as the test's message.
private func text(_ made: MadeWhile, from start: Timestamp) -> String {
  func when(_ time: Timestamp) -> String {
    let minutes = (time.rawValue - start.rawValue) / aMinute
    return "day \(minutes / 1_440) \(minutes % 1_440 / 60):\(minutes % 60)"
  }
  let hourly = made.hourly.sorted()
  return """
    \(made.runs) runs, storing \(made.storing) reading \(made.reading), the minute's looks \(made.minutely), the hour's \
    \(hourly.reduce(.zero, +)), their median \(hourly[hourly.count / 2]) and the longest \(hourly[hourly.count - 1]) of \(made.asked) asked, \
    the longest transaction \(made.longestTransaction), that of the minute's looks \(made.longestOfTheMinutes); opened \
    \(made.opened.map { "\(when($0.at)) \($0.told)" }.joined(separator: "; ")) | changed \
    \(made.changed.map { "\(when($0.at)) \($0.what)" }.joined(separator: "; "))
    """
}

/// A month of the whole shop for each of so many seeds, by hand: at the most one problem in it that nobody planted.
@Test(
  .enabled(if: setting("VIGIL_MADE_MONTHS") != nil),
  arguments: 0..<(setting("VIGIL_MADE_MONTHS") ?? 0))
func aMonthWithNothingWrongOpensOneProblemAtTheMost(seed: Int) async throws {
  try await withService { service, _, _ in
    var shop = MadeShop(
      seed: UInt64(seed), perDay: perDay, perLaunch: Double(setting("VIGIL_MADE_PER_LAUNCH") ?? 7),
      from: morning)
    let end = morning.adding(Int64(setting("VIGIL_MADE_DAYS") ?? 30) * aDay)
    let made = try await service.go(on: &shop, until: end, each: { asUsual(&$0) })
    print("made month of seed \(seed): \(text(made, from: morning))")
    #expect(made.opened.count <= 1)
  }
}

/// Two rises of the whole shop for each of so many seeds, by hand, each mended by a fix that leaves nothing of it, and the usual days with their
/// deploys after that: a fixed rise is asked of each release that holds the fix, hour by hour, and none is back by chance.
@Test(
  .enabled(if: setting("VIGIL_MADE_FIXES") != nil),
  arguments: 0..<(setting("VIGIL_MADE_FIXES") ?? 0))
func aRiseThatIsMendedIsNotBackByChance(seed: Int) async throws {
  try await withService { service, _, _ in
    var shop = MadeShop(seed: UInt64(seed), perDay: perDay, from: morning)
    _ = try await service.go(on: &shop, until: morning.adding(5 * aDay), each: { asUsual(&$0) })
    var fixed: [ProblemID] = []
    for (fault, told) in [
      (ShopFault.aRefusalDoubles, Told(.more, of: "logIn")),
      (.ordersAreSlower, Told(.slower, of: "GET /orders")),
    ] {
      shop.deploy()
      shop.fault = fault
      let latest = shop.now.adding(5 * aDay)
      var found: StoredProblem?
      while found == nil, shop.now < latest {
        _ = try await service.go(on: &shop, until: shop.now.adding(anHour))
        found = try await service.allProblems().first { Told($0) == told }
      }
      let problem = try #require(found, "\(told) of seed \(seed)")
      try await service.markFixed(
        problem.id, by: shop.nextCommit, who: "claude", now: shop.now)
      fixed.append(problem.id)
      shop.deploy()
      shop.fault = nil
    }
    let mended = shop.now
    let end = mended.adding(Int64(setting("VIGIL_MADE_DAYS") ?? 14) * aDay)
    let made = try await service.go(on: &shop, until: end, each: { asUsual(&$0) })
    var logs: [String] = []
    for problem in fixed {
      let (_, changes, _) = try #require(try await service.problem(problem, changes: 9, now: end))
      logs += changes.reversed().map { "\($0.change)" }
    }
    let came = Comment(
      rawValue:
        "fixes of seed \(seed): \(text(made, from: mended)) | \(logs.joined(separator: "; "))")
    print("made \(came)")
    let isBack = made.changed.contains { $0.what == .back }
    #expect(!isBack, came)
    for problem in try await service.allProblems() where fixed.contains(problem.id) {
      #expect(problem.state == .gone, came)
    }
  }
}

/// What goes wrong with the shop at the start of its last days, and what is to come of it.
private struct Planted: Sendable, CustomStringConvertible {
  var description: String
  /// What opens, as its rules, its state at the end and what it is of.
  var told: [Told]
  /// Within how many hours it is to be opened.
  var hours: Int64
  /// For how many hours the shop goes on with it: twelve for what shows within a few, and else a day.
  var lasting: Int64 = 12
  /// Which of the server's releases is said to have brought it, counted from the last of the usual days: nil where it is not of one.
  var release: Int?
  /// Asked before each slice, with how long it is since the start and what the shop has for problems.
  var each: @Sendable (inout MadeShop, _ since: Int64, Service, Timestamp) async throws -> Void
}

/// A fault that a deploy brings, or that comes by itself.
private func planted(
  _ fault: ShopFault, deployed: Bool = false, _ told: Told, hours: Int64, lasting: Int64 = 12
) -> Planted {
  Planted(
    description: "\(fault)", told: [told], hours: hours, lasting: lasting,
    release: deployed ? 1 : nil
  ) { shop, since, _, _ in
    guard since == 0 else { return }
    if deployed { shop.deploy() }
    if fault == .theAppCrashes { shop.releaseTheApp() }
    if fault == .oneCallerTriesOn { shop.tryOn(54) }
    shop.fault = fault
  }
}

private let failedOrder = "Shop/Orders.swift total(): total()"

/// The error of 11 in 100 orders, marked as fixed by a release that leaves so much of it.
private func mended(leaving part: Double, _ state: ProblemState) -> Planted {
  Planted(
    description: "a fix that leaves \(part)", told: [Told(.error, state: state, of: failedOrder)],
    hours: 3, lasting: 24, release: nil
  ) { shop, since, service, now in
    if since == 0 {
      shop.deploy()
      shop.fault = .anOrderFails
    }
    guard since == 6 * anHour else { return }
    let problem = try #require(try await service.allProblems().first)
    try await service.markFixed(problem.id, by: shop.nextCommit, who: "claude", now: now)
    shop.deploy()
    shop.faultLeft = part
  }
}

private let plants: [Planted] = [
  planted(.anOrderFails, deployed: true, Told(.error, of: failedOrder), hours: 3),
  planted(.ordersAreSlower, deployed: true, Told(.slower, of: "GET /orders"), hours: 12),
  planted(.aRefusalDoubles, deployed: true, Told(.more, of: "logIn"), hours: 24, lasting: 24),
  planted(.oneCallerTriesOn, Told(.repeated, of: "logIn"), hours: 1),
  planted(.aFaultWord, Told(.failed, of: "pay"), hours: 6),
  planted(.aProcessIsKilled, Told(.restarted, of: "web-1"), hours: 1),
  planted(.theServerFallsSilent, Told(.silent, of: "web-1"), hours: 2),
  planted(.aJobDoesNotRun, Told(.silent, of: "tidyUp"), hours: 24, lasting: 24),
  planted(.anOrderIsNotFollowed, Told(.silent, of: "pay"), hours: 6),
  planted(.theAppCrashes, Told(.crash, of: "java.lang.Error: gone"), hours: 12),
  planted(
    .aRareOneIsSlower, deployed: true, Told(.slower, of: "returnOrder"), hours: 24, lasting: 24),
  Planted(
    description: "three releases of a day, the second bad",
    told: [Told(.slower, of: "GET /orders")], hours: 12, lasting: 24, release: 2
  ) { shop, since, _, _ in
    guard since % (3 * anHour) == 0, since <= 6 * anHour else { return }
    shop.deploy()
    shop.fault = since == 3 * anHour ? .ordersAreSlower : nil
  },
  mended(leaving: 0, .gone), mended(leaving: 0.5, .open), mended(leaving: 1, .open),
]

/// Five days of the shop with nothing wrong, a release of the app among them, and from each of them a copy that goes on with one thing that is.
@Test func madeDaysOpenNoProblemButThoseThatArePlanted() async throws {
  try await withFolder { folder in
    func service(_ name: String) throws -> URL {
      let own = folder.appending(path: name)
      try FileManager.default.createDirectory(at: own, withIntermediateDirectories: false)
      return own
    }
    let first = try service("usual")
    let path = first.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let usual = Service(store: try await Store(path: path), blobs: Blobs(root: first))
    try await usual.store.write { tx in _ = try tx.insertProject(slug: "shop") }
    var shop = MadeShop(seed: 1, perDay: perDay, from: morning)
    let start = morning.adding(5 * aDay + 10 * anHour)
    let made = try await usual.go(on: &shop, until: start, each: { asUsual(&$0) })
    print("made days: \(text(made, from: morning))")
    #expect(made.opened.isEmpty)

    let releaseBefore = try await usual.newestRelease()
    // its log goes into its one file, which is then copied
    try await usual.store.close()
    let usualShop = shop
    try await withThrowingTaskGroup { group in
      for (number, plant) in plants.enumerated() {
        let own = try service("\(number)")
        let copy = own.appending(path: "vigil.db").path
        try FileManager.default.copyItem(atPath: path, toPath: copy)
        group.addTask {
          let service = Service(store: try await Store(path: copy), blobs: Blobs(root: own))
          var shop = usualShop
          let made = try await service.go(on: &shop, until: start.adding(plant.lasting * anHour)) {
            shop in
            try await plant.each(&shop, shop.now.rawValue - start.rawValue, service, shop.now)
          }
          let came = Comment(rawValue: "\(plant): \(text(made, from: start))")
          print("made \(came)")
          #expect(try await service.told() == plant.told, came)
          let opened = try #require(made.opened.first, came)
          #expect(opened.at <= start.adding(plant.hours * anHour), came)
          if let number = plant.release {
            #expect(opened.release == releaseBefore + Int64(number), came)
          }
          try await service.store.close()
        }
      }
      try await group.waitForAll()
    }
  }
}

extension Service {
  /// The id of the newest release, all of which the server made since are counted from.
  fileprivate func newestRelease() async throws -> Int64 {
    Int64(try await store.countedRows(of: "releases"))
  }
}
