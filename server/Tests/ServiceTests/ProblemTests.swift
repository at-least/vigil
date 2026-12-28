import Domain
import Foundation
import Reports
import Testing

@testable import Ingest
@testable import Service
@testable import Store

private let noon = morning.adding(12 * anHour)

/// A server's error is told as its batch arrives, once, with how many of how many requests it was; a second says nothing more, in
/// another release neither.
@Test func anErrorOpensAProblemOfItsGroupOnce() async throws {
  try await withService { service, _, _ in
    let requests = (0..<10).map { ran("GET /orders", kind: .request, at: noon, trace: $0) }
    try await service.take(ShopProcess().sent(requests), at: noon)
    var first = try await service.take(
      ShopProcess(release: "c2").sent(
        Array(requests.prefix(4)), errors: [logged("pay()", at: noon, trace: 3)]), at: noon)
    let news = try #require(first.problems.first)
    #expect(news.what == .opened)
    #expect(news.rule == .error)
    first = try await service.take(
      ShopProcess(release: "c3").sent(errors: [logged("pay()", at: noon)]), at: noon)
    #expect(first.problems == [])
    let id = try #require(news.problem)
    let (problem, changes, fix) = try #require(
      try await service.problem(id, changes: 10, now: noon))
    let facts = ProblemFacts.error(
      .init(
        share: Share(1, of: 4), before: Share(0, of: 10),
        trace: String(repeating: "0", count: 31) + "3"))
    #expect(problem.facts == facts)
    #expect(problem.title.rawValue == "Shop/Orders.swift pay(): pay()")
    #expect(problem.release == ReleaseID(rawValue: 2))
    #expect(changes == [LoggedChange(at: noon, who: nil, change: .opened(facts))])
    #expect(fix == nil)
  }
}

/// A `warn` is no fault by itself, and the errors past those that a minute sends whole are as good as one that is.
@Test func aWarnOpensNoneAndMoreErrorsDo() async throws {
  try await withService { service, _, _ in
    try await service.take(ShopProcess().sent(errors: [logged("pay()", .warn, at: noon)]), at: noon)
    #expect(try await service.told() == [])
    let error = LoggedError(
      atMilliseconds: noon.milliseconds, severity: .fatal, message: "m", count: 1,
      site: .swift(SourceFrame(fileID: "Shop/Orders.swift", function: "ship()", line: 1)))
    try await service.take(
      ShopProcess().sent(more: [MoreErrors(at: noon, error: error, count: 5)]), at: noon)
    #expect(try await service.told() == [Told(.error, of: "Shop/Orders.swift ship(): m")])
  }
}

/// What a release met before it was live opens its problem at the next hourly look, and what it meets after as it is read.
@Test func aCrashOpensAProblemOfALiveReleaseAlone() async throws {
  try await withService { service, _, _ in
    for install in ["p1", "p2"] {
      try await service.take(
        phone(crashes: [crashed(in: "save", at: noon)], install: install, launched: noon), at: noon)
    }
    try await service.readAll(now: noon)
    try await service.lookFor(after: noon)
    try await service.lookHourly(at: noon)
    #expect(try await service.told() == [])
    #expect(try await service.whatIsNotTold(of: theShop, now: noon).groupsWithNone == 1)
    try await service.goLive("1", at: noon.adding(aMinute))
    #expect(try await service.told() == [])
    let look = try await service.lookHourly(at: noon.adding(anHour))
    #expect(look.problems.map(\.what) == [.opened])
    try await service.take(
      phone(crashes: [crashed(in: "load", at: noon)]), at: noon.adding(anHour))
    let title = "java.lang.Error: gone"
    #expect(try await service.told() == [Told(.crash, of: title)])
    try await service.readAll(now: noon.adding(anHour))
    #expect(try await service.told() == [Told(.crash, of: title), Told(.crash, of: title)])
  }
}

/// Whoever has a copy of the app can make up crashes of a live release. A day opens so many problems of them, takes none of the server's
/// for it, says once that it was full and how many groups wait, and the next day's look opens what it has room for.
@Test func anAppsDayOpensSoManyProblemsAndLeavesTheServersAlone() async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    let crashes = (0..<maxNewAppProblemsPerDay + 3).map { crashed(in: "made\($0)", at: noon) }
    try await service.take(phone(crashes: crashes), at: noon)
    var full = 0
    while case .symbolicated(_, _, _, let problems)? = try await service.symbolicateNext(now: noon)
    {
      full += problems.count { $0.what == .dayFull }
    }
    #expect(full == 1)
    try await service.take(
      ShopProcess().sent(errors: [logged("pay()", at: noon)], stoppedAt: noon), at: noon)
    var opened = try await service.allProblems().count
    #expect(opened == maxNewAppProblemsPerDay + 1)
    let notTold = try await service.whatIsNotTold(of: theShop, now: noon)
    #expect(notTold.groupsWithNone == 3)
    #expect(notTold.days.map(\.problemsFullSince) == [noon])
    try await service.lookFor(after: noon)
    try await service.lookHourly(at: noon.adding(anHour))
    opened = try await service.allProblems().count
    #expect(opened == maxNewAppProblemsPerDay + 1)
    try await service.lookHourly(at: noon.adding(aDay))
    opened = try await service.allProblems().count
    #expect(opened == maxNewAppProblemsPerDay + 4)
    #expect(
      try await service.whatIsNotTold(of: theShop, now: noon.adding(aDay)).groupsWithNone == 0)
  }
}

/// Batches side by side, and the looks beside them, open one problem of one cause.
@Test func whatFindsACauseAtOneMomentOpensOneProblem() async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon)
    try await withThrowingTaskGroup { group in
      for number in 0..<12 {
        group.addTask {
          _ = try await service.take(
            ShopProcess(instance: "i\(number)").sent(
              [ran("order", .failed, "db", at: noon, trace: 100 + number)],
              errors: [logged("pay()", at: noon)]), at: noon)
        }
      }
      for look in 2..<5 {
        group.addTask {
          _ = try await service.lookEachMinute(
            now: noon.adding(Int64(look) * aMinute), isTheFirst: false, wentOn: {})
        }
      }
      try await group.waitForAll()
    }
    try await service.lookFor(minutes: 3, after: noon.adding(5 * aMinute))
    let told = try await service.told()
    #expect(told.count == 2)
    #expect(Set(told.map(\.title)) == ["Shop/Orders.swift pay(): pay()", "order"])
  }
}
