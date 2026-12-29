import Domain
import Foundation
import Testing

@testable import Ingest
@testable import Service
@testable import Store

private let noon = morning.adding(12 * anHour)

/// A flow that failed has a problem by itself, and so has a refusal that its code says is a fault; a usual refusal has none, nor has
/// a run that a stop or a caller who left ended, nor a request, whose flow or error is told.
@Test func aFlowThatFailedOpensAProblem() async throws {
  try await withService { service, _, _ in
    try await service.take(
      ShopProcess().sent(
        [
          ran("order", at: noon, trace: 1), ran("order", .failed, "db", at: noon, trace: 2),
          ran("order", .refused, "soldOut", at: noon, trace: 3),
          ran("order", .refused, "noPrice", at: noon, trace: 4),
          ran("order", .failed, cancelledWord, at: noon, trace: 5),
          ran("POST /orders", .failed, "500", kind: .request, at: noon, trace: 6),
          ran("order", .failed, "db", at: noon, trace: 7),
        ], rules: [rule("order", faults: ["noPrice"])]), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    #expect(try await service.told() == [])
    try await service.lookFor(minutes: 2, after: noon.adding(aMinute))
    #expect(try await service.told() == [Told(.failed, of: "order"), Told(.failed, of: "order")])
    let problems = try await service.allProblems()
    #expect(
      problems.map(\.facts) == [
        .failed(
          .init(
            share: Share(2, of: 6), before: Share(0, of: 0), trace: lowercaseHex(id(2, bytes: 16)))),
        .failed(
          .init(
            share: Share(1, of: 6), before: Share(0, of: 0), trace: lowercaseHex(id(4, bytes: 16)))),
      ])
  }
}

/// What failed a flow is its error, in the same batch or in one some seconds later; or the flow that ran inside it.
@Test func aFlowThatFailedByWhatHasAProblemOpensNone() async throws {
  try await withService { service, _, _ in
    try await service.take(
      ShopProcess().sent(
        [
          ran("order", .failed, "db", at: noon, trace: 1),
          ran("ship", .failed, "db", at: noon, trace: 2),
          ran("charge", .failed, "bank", at: noon, trace: 3, span: 9, inside: 8),
          ran("call bank", kind: .work, at: noon, trace: 3, span: 8, inside: 7),
          ran("buy", .failed, "bank", at: noon, trace: 3, span: 7),
        ], errors: [logged("order()", at: noon, trace: 1)]), at: noon)
    try await service.lookFor(minutes: 1, after: noon)
    try await service.take(
      ShopProcess().sent(errors: [logged("ship()", at: noon, trace: 2)]),
      at: noon.adding(65 * aSecond))
    try await service.lookFor(minutes: 3, after: noon.adding(aMinute))
    #expect(
      try await service.told() == [
        Told(.error, of: "Shop/Orders.swift order(): order()"),
        Told(.error, of: "Shop/Orders.swift ship(): ship()"), Told(.failed, of: "charge"),
      ])
  }
}

/// An error that came later than the look waited for takes over the problem that its trace's end opened; and where its group has one,
/// that one tells of both, and the end's opens again once the flow fails with no error.
@Test func anErrorThatComesLateTakesOverTheProblemOfItsEnd() async throws {
  try await withService { service, _, _ in
    try await service.take(
      ShopProcess().sent([ran("order", .failed, "db", at: noon, trace: 1)]), at: noon)
    var now = try await service.lookFor(after: noon)
    let id = try #require(try await service.allProblems().first).id
    let late = try await service.take(
      ShopProcess().sent(errors: [logged("order()", at: noon, trace: 1)]), at: now)
    #expect(late.problems.map(\.what) == [.takenOver])
    let title = "Shop/Orders.swift order(): order()"
    #expect(try await service.told() == [Told(.error, of: title)])
    let (_, changes, _) = try #require(try await service.problem(id, changes: 9, now: now))
    #expect(changes.count == 2)
    guard case .takenOver(from: .end(_, .failed, word: SentText("db")))? = changes.first?.change
    else {
      Issue.record(
        "wanted the newest change to say that it was taken over from the end `db`: \(changes)")
      return
    }

    // the same again: now the group has its own
    try await service.take(
      ShopProcess().sent([ran("order", .failed, "db", at: now, trace: 2)]), at: now)
    now = try await service.lookFor(after: now)
    #expect(try await service.told() == [Told(.error, of: title), Told(.failed, of: "order")])
    let next = try await service.take(
      ShopProcess().sent(errors: [logged("order()", at: now, trace: 2)]), at: now)
    #expect(next.problems.map(\.what) == [.toldByAnother])
    #expect(
      try await service.told() == [
        Told(.error, of: title), Told(.failed, state: .gone, of: "order"),
      ])
    try await service.take(
      ShopProcess().sent([ran("order", .failed, "db", at: now, trace: 3)]), at: now)
    now = try await service.lookFor(after: now)
    #expect(try await service.told() == [Told(.error, of: title), Told(.failed, of: "order")])
  }
}

/// The error that the app logged in the trace.
private func ofTheApp(_ function: String, trace: Int) -> PlannedBatch {
  phone(crashes: [logged(function, at: noon, trace: trace)])
}

private func title(_ function: String) -> String { "Shop/Orders.swift \(function): \(function)" }

/// Whoever has a copy of the app chooses the trace that their request brings to the server, so an error of the app leaves the
/// problem of a server's flow as it is: whether it is the first of its group, or its group has a problem, or one that was dismissed.
@Test(arguments: ["none", "a problem", "a dismissed one"])
func anAppsErrorLeavesTheProblemOfAServersFlow(before: String) async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    if before != "none" {
      try await service.take(ofTheApp("cart()", trace: 1), at: noon)
      try await service.readAll(now: noon)
    }
    if before == "a dismissed one" {
      let ofTheApp = try #require(try await service.allProblems().first)
      try await service.store.write { tx in
        try tx.dismiss(
          ofTheApp.id, rate: tx.read.rate(of: ofTheApp, at: noon), reason: "made up",
          who: "claude", at: noon)
      }
    }
    try await service.take(
      ShopProcess().sent([ran("order", .failed, "db", at: noon, trace: 10)]), at: noon)
    let now = try await service.lookFor(after: noon)
    try await service.take(ofTheApp("cart()", trace: 10), at: now)
    try await service.readAll(now: now)
    let ofTheError = Told(
      .error, state: before == "a dismissed one" ? .dismissed : .open, of: title("cart()"))
    #expect(
      try await service.told()
        == (before == "none"
          ? [Told(.failed, of: "order"), ofTheError] : [ofTheError, Told(.failed, of: "order")]))
    let ofTheFlow = try await service.allProblems().first { $0.title.rawValue == "order" }
    let order = try #require(ofTheFlow)
    let kind = try await service.store.read { try $0.service(order.service).kind }
    #expect(kind == .server)
  }
}

/// A server's flow that failed has a problem though an error of an app in its trace has one, or a flow of an app says that it ran inside
/// it.
@Test func whatAnAppSaysFailedInAServersTraceTellsNothingOfTheServer() async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    try await service.take(ofTheApp("cart()", trace: 10), at: noon)
    try await service.readAll(now: noon)
    try await service.take(
      phone([ran("send", .failed, "offline", at: noon, trace: 11, span: 2, inside: 1)]), at: noon)
    try await service.take(
      ShopProcess().sent([
        ran("order", .failed, "db", at: noon, trace: 10),
        ran("ship", .failed, "db", at: noon, trace: 11),
      ]), at: noon)
    try await service.lookFor(after: noon)
    #expect(
      try await service.told() == [
        Told(.error, of: title("cart()")), Told(.failed, of: "send"), Told(.failed, of: "order"),
        Told(.failed, of: "ship"),
      ])
  }
}

/// What an app's flow failed by may be its own error or the server's, whichever came first, or a flow of the server's inside it.
@Test func anAppsFlowIsToldByItsOwnErrorAndByTheServers() async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    func failed(_ name: String, trace: Int) -> PlannedRun {
      ran(name, .failed, "offline", at: noon, trace: trace)
    }
    try await service.take(ofTheApp("cart()", trace: 1), at: noon)
    try await service.readAll(now: noon)
    try await service.take(
      ShopProcess().sent(
        [ran("charge", .failed, "bank", at: noon, trace: 3, span: 2, inside: 1)],
        errors: [logged("order()", at: noon, trace: 2)]), at: noon)
    try await service.take(
      phone([
        failed("load", trace: 1), failed("send", trace: 2), failed("pay", trace: 3),
        failed("open", trace: 4), failed("save", trace: 5),
      ]), at: noon)
    let now = try await service.lookFor(after: noon)
    let told = [
      Told(.error, of: title("cart()")), Told(.error, of: title("order()")),
      Told(.failed, of: "charge"),
    ]
    #expect(
      try await service.told() == told + [Told(.failed, of: "open"), Told(.failed, of: "save")])
    try await service.take(ofTheApp("late()", trace: 4), at: now)
    try await service.readAll(now: now)
    try await service.take(
      ShopProcess().sent(errors: [logged("ship()", at: noon, trace: 5)]), at: now)
    #expect(
      try await service.told()
        == told + [Told(.error, of: title("late()")), Told(.error, of: title("ship()"))])
  }
}

/// Where two flows of the trace have a problem each, a late error takes over the first and tells of the next.
@Test func anErrorThatComesLateTellsOfEachFlowOfItsTrace() async throws {
  try await withService { service, _, _ in
    try await service.take(
      ShopProcess().sent([
        ran("order", .failed, "db", at: noon, trace: 1),
        ran("ship", .failed, "db", at: noon, trace: 1, span: 2),
      ]), at: noon)
    let now = try await service.lookFor(after: noon)
    #expect(try await service.told() == [Told(.failed, of: "order"), Told(.failed, of: "ship")])
    let late = try await service.take(
      ShopProcess().sent(errors: [logged("pay()", at: noon, trace: 1)]), at: now)
    #expect(late.problems.map(\.what) == [.takenOver, .toldByAnother])
    #expect(
      try await service.told() == [
        Told(.error, of: title("pay()")), Told(.failed, state: .gone, of: "ship"),
      ])
  }
}

/// A `warn` says that nothing failed, so one that rose once keeps no flow from its problem, whatever became of its own.
@Test(arguments: ProblemState.allCases)
func aWarnTellsOfNoFailure(state: ProblemState) async throws {
  try await withService { service, _, _ in
    try await service.take(
      ShopProcess().sent(
        [ran("order", .failed, "db", at: noon, trace: 1)],
        errors: [logged("stock()", .warn, at: noon, trace: 1)]), at: noon)
    try await service.store.write { tx in
      // the one group there is
      let group = try tx.read.askOfGroups(after: nil, limit: 1, at: noon).last?
        .group
      try tx.rose(.group(try #require(group)), titled: "stock()", in: state)
    }
    try await service.lookFor(after: noon)
    #expect(
      try await service.told() == [
        Told(.more, state: state, of: "stock()"), Told(.failed, of: "order"),
      ])
  }
}

/// Two projects have a failed flow each of one trace, as where the one calls the other and passes its `traceparent` on, and a look
/// meets both in one page. Each is judged by its own project's errors and runs, whichever came first: the one whose error has a problem
/// is told by that, and the other's failure is told by itself.
@Test(arguments: [true, false])
func aTraceOfTwoProjectsIsLookedAtForEach(isTheOneWithAnErrorFirst: Bool) async throws {
  try await withService { service, _, _ in
    let made = try await service.store.write { try $0.insertProject(slug: "bank") }
    let bank = try #require(made)
    let failed = ran("order", .failed, "db", at: noon, trace: 1)
    func take(in project: ProjectID) async throws {
      let errors = project == theShop ? [logged("order()", at: noon, trace: 1)] : []
      _ = try await service.store(
        ShopProcess().sent([failed], errors: errors), of: project, at: noon)
    }
    for project in isTheOneWithAnErrorFirst ? [theShop, bank] : [bank, theShop] {
      try await take(in: project)
    }
    try await service.lookFor(after: noon)
    #expect(try await service.told() == [Told(.error, of: title("order()"))], "of the shop")
    let ofTheBank = try await service.problems(of: bank, limit: 1_000).map(Told.init)
    #expect(ofTheBank == [Told(.failed, of: "order")], "of the bank")
  }
}

/// How many rows of others stand before the project's own in a trace.
private let ofOthers = maxLookedAtOfATrace + 10

/// What others sent under the trace of a server's flow hides nothing of it, however much: another project's, the app's, nor a debug
/// build's of the server.
@Test(arguments: ["another project", "the app", "a debug build"])
func whatOthersSentUnderATraceHidesNothing(of whom: String) async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    let runs = (0..<ofOthers).map {
      ran("list", at: noon, trace: 1 + $0 % 2, span: 100 + $0)
    }
    let errors = (0..<ofOthers).map { _ in logged("other()", .warn, at: noon, trace: 1) }
    switch whom {
    case "another project":
      let bank = try await service.store.write { try $0.insertProject(slug: "bank") }
      let other = try #require(bank)
      _ = try await service.store(
        ShopProcess().sent(runs + runs, errors: errors), of: other, at: noon)
    case "the app":
      try await service.take(phone(runs + runs, crashes: errors), at: noon)
      try await service.readAll(now: noon)
    default:
      var batch = ShopProcess().sent(runs + runs, errors: errors)
      batch.counts = false
      try await service.take(batch, at: noon)
    }
    try await service.take(
      ShopProcess().sent(
        [
          ran("order", .failed, "db", at: noon, trace: 1),
          ran("buy", .failed, "bank", at: noon, trace: 2),
          ran("charge", .failed, "bank", at: noon, trace: 2, span: 2, inside: 1),
        ], errors: [logged("order()", at: noon, trace: 1)]), at: noon)
    try await service.lookFor(after: noon)
    #expect(
      try await service.told() == [
        Told(.error, of: title("order()")), Told(.failed, of: "charge"),
      ])
  }
}

/// Of an app's flow the server's runs and errors are read beside the app's, whose own fill no place of theirs.
@Test func whatAnAppSentHidesNoServersFailureFromItsFlow() async throws {
  try await withService { service, _, _ in
    try await service.goLive("1", at: noon)
    let runs = (0..<ofOthers).map { ran("list", at: noon, trace: 1, span: 100 + $0) }
    let errors = (0..<ofOthers).map { logged("made\($0)()", .warn, at: noon, trace: 2) }
    try await service.take(phone(runs, crashes: errors), at: noon)
    try await service.readAll(now: noon)
    try await service.take(
      ShopProcess().sent(
        [ran("charge", .failed, "bank", at: noon, trace: 1, span: 2, inside: 1)],
        errors: [logged("order()", at: noon, trace: 2)]), at: noon)
    try await service.take(
      phone([
        ran("buy", .failed, "bank", at: noon, trace: 1),
        ran("send", .failed, "500", at: noon, trace: 2),
      ]), at: noon)
    try await service.lookFor(after: noon)
    #expect(
      try await service.told() == [
        Told(.error, of: title("order()")), Told(.failed, of: "charge"),
      ])
  }
}

/// A server that warns again and again before its error, in one trace, hides that error by none of them.
@Test func aWarnThatIsLoggedAgainAndAgainHidesNoError() async throws {
  try await withService { service, _, _ in
    let warnings = (0..<ofOthers).map { _ in logged("stock()", .warn, at: noon, trace: 1) }
    try await service.take(
      ShopProcess().sent(
        [ran("order", .failed, "db", at: noon, trace: 1)],
        errors: warnings + [logged("order()", at: noon, trace: 1)]), at: noon)
    try await service.lookFor(after: noon)
    #expect(try await service.told() == [Told(.error, of: title("order()"))])
  }
}

/// Of a caller's refusals those of production count alone: a debug build's bring no problem nearer, and keep none closed.
@Test(arguments: [(debug: 4, production: 1), (debug: 5, production: 5)])
func aDebugBuildsRefusalsCountForNoCaller(debug: Int, production: Int) async throws {
  try await withService { service, _, _ in
    func refused(_ count: Int, from trace: Int) -> PlannedBatch {
      ShopProcess().sent(
        (0..<count).map {
          ran(
            "coupon", .refused, "expired", at: noon.adding(Int64(trace + $0)), trace: trace + $0,
            caller: "browser:a")
        }, rules: [rule("coupon", repeatedAfter: 5)])
    }
    var ofDebug = refused(debug, from: 0)
    ofDebug.counts = false
    try await service.take(ofDebug, at: noon)
    try await service.take(refused(production, from: 100), at: noon)
    try await service.lookFor(after: noon)
    #expect(
      try await service.told() == (production < 5 ? [] : [Told(.repeated, of: "coupon")]))
  }
}

/// One caller who is refused as often as the flow bears within ten minutes, and not one more slowly, nor as many callers once each.
@Test func aCallerRefusedAgainAndAgainOpensAProblem() async throws {
  func refusals(_ word: String, by caller: (Int) -> String, every: Int64, trace: Int)
    -> [PlannedRun]
  {
    (0..<12).map {
      ran(
        "coupon", .refused, word, at: noon.adding(Int64($0) * every), trace: trace + $0,
        caller: caller($0), part: "part\($0 % 2)")
    }
  }
  try await withService { service, _, _ in
    let now = noon.adding(anHour)
    try await service.take(
      ShopProcess().sent(
        refusals("expired", by: { _ in "browser:a" }, every: 2 * aMinute, trace: 0)
          + refusals("used", by: { _ in "browser:a" }, every: 3 * aMinute, trace: 100)
          + refusals("unknown", by: { "browser:\($0)" }, every: aSecond, trace: 200)
          + refusals(otherRuns, by: { _ in "browser:a" }, every: aSecond, trace: 300),
        rules: [rule("coupon", repeatedAfter: 5)]), at: now)
    try await service.lookFor(after: now)
    let problems = try await service.allProblems()
    #expect(problems.map(Told.init) == [Told(.repeated, of: "coupon")])
    guard case .end(_, .refused, word: SentText("expired"))? = problems.first?.cause else {
      Issue.record("wanted the first problem to be of the refusals by `expired`: \(problems)")
      return
    }
    #expect(
      problems.first?.facts
        == .repeated(
          .init(caller: SentText("browser:a"), times: 5, from: noon, to: noon.adding(8 * aMinute))))
    // of a caller who goes on it is said once
    #expect(problems.first?.found == 1)
    try await service.take(
      ShopProcess().sent(
        (0..<5).map {
          ran(
            "coupon", .refused, "expired", at: now.adding(Int64($0)), trace: 400 + $0,
            caller: "browser:b")
        }), at: now)
    try await service.lookFor(after: now.adding(3 * aMinute))
    #expect(try await service.allProblems().first?.found == 2)
  }
}

/// A process that another one came after without a word of its end was killed; not one that said that it stops, nor one that
/// goes on beside the next for a while, nor one on another host.
@Test func aProcessThatWasReplacedWithoutAWordOpensAProblem() async throws {
  for (what, isToldOf) in [
    ("killed", true), ("stopped", false), ("goes on", false), ("another host", false),
    ("long ago", false),
  ] {
    try await withService { service, _, _ in
      try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
      try await service.take(
        ShopProcess().sent(stoppedAt: what == "stopped" ? noon : nil), at: noon)
      let start = noon.adding(what == "long ago" ? 16 * aMinute : 10 * aSecond)
      let next = ShopProcess(
        release: "c2", instance: "i2", host: what == "another host" ? "web-2" : "web-1",
        startedAt: start)
      var now = noon
      for minute in 1...22 {
        now = noon.adding(Int64(minute) * aMinute)
        if now > start { try await service.take(next.sent(), at: now) }
        if what == "goes on" { try await service.take(ShopProcess().sent(), at: now) }
        _ = try await service.lookEachMinute(now: now, isTheFirst: false, wentOn: {})
        // told as soon as a live one would have sent
        if minute == 5 { #expect(try await service.told() == [], "\(what)") }
        if minute == 7 { #expect(try await service.told().count == (isToldOf ? 1 : 0), "\(what)") }
      }
      #expect(
        try await service.told() == (isToldOf ? [Told(.restarted, of: "web-1")] : []), "\(what)")
    }
  }
}

/// While vigil was down a server could not say that it stops, so what started meanwhile says nothing of the one before it. The
/// same where the door refused it.
@Test(arguments: [false, true])
func whatStoppedWhileVigilWasAwayWasNotKilled(isRefused: Bool) async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 2, after: noon.adding(-2 * aMinute))
    try await service.take(ShopProcess().sent(), at: noon)
    if isRefused { await service.refusedAServer(of: "shop", at: noon.adding(20 * aSecond)) }
    let back = noon.adding(aMinute)
    let look = try await service.lookEachMinute(now: back, isTheFirst: !isRefused, wentOn: {})
    #expect(
      look.absences == [
        isRefused
          ? ServersNotHeard(
            project: "shop",
            time: Absence(from: noon.adding(20 * aSecond), to: noon.adding(20 * aSecond)))
          : ServersNotHeard(project: nil, time: Absence(from: noon, to: back))
      ])
    for minute in 1...30 {
      let now = back.adding(Int64(minute) * aMinute)
      try await service.take(
        ShopProcess(release: "c2", instance: "i2", startedAt: noon.adding(30 * aSecond)).sent(),
        at: now)
      _ = try await service.lookEachMinute(now: now, isTheFirst: false, wentOn: {})
    }
    try await service.lookHourly(at: back.adding(31 * aMinute))
    #expect(try await service.told() == [])
  }
}

/// A process says that it stopped by when a live one would have sent again, so a refusal in that time may have been of that word, whether the
/// one in its place started before its last sign, as in a deploy, or after it. One before or after that time takes nothing from what is told.
@Test(
  arguments: [-30 * aSecond, 10 * aSecond],
  [nil, -10 * aMinute, 20 * aSecond, 4 * aMinute, 8 * aMinute])
func aRefusalByTheLastSignOfAReplacedProcessMayHaveBeenItsStop(start: Int64, refusal: Int64?)
  async throws
{
  try await withService { service, _, _ in
    let next = ShopProcess(release: "c2", instance: "i2", startedAt: noon.adding(start))
    for minute in -12...12 {
      let now = noon.adding(Int64(minute) * aMinute)
      if minute <= 0 { try await service.take(ShopProcess().sent(), at: now) }
      if minute > 0 { try await service.take(next.sent(), at: now) }
      if let refusal, now <= noon.adding(refusal), noon.adding(refusal) < now.adding(aMinute) {
        await service.refusedAServer(of: "shop", at: noon.adding(refusal))
      }
      _ = try await service.lookEachMinute(
        now: now.adding(30 * aSecond), isTheFirst: false, wentOn: {})
    }
    let mayHaveSaidIt = refusal.map { (0...6 * aMinute).contains($0) } ?? false
    #expect(try await service.told() == (mayHaveSaidIt ? [] : [Told(.restarted, of: "web-1")]))
  }
}

/// A server that was refused may have said in that call that it stops, and no server of another project may have: a refusal of which the door
/// knew the project takes nothing from what is told of the others, and one of which it did not may have been anybody's.
@Test(arguments: ["shop", "bakery", "a project that was deleted", nil])
func aRefusalIsAnAbsenceForItsOwnProjectAlone(refused: String?) async throws {
  try await withService { service, _, _ in
    let bakery = try await service.store.write { tx in try tx.insertProject(slug: "bakery") }
    try #require(bakery != nil)
    try await service.lookFor(minutes: 2, after: noon.adding(-2 * aMinute))
    try await service.take(ShopProcess().sent(), at: noon)
    await service.refusedAServer(of: refused, at: noon.adding(20 * aSecond))
    let next = ShopProcess(
      release: "c2", instance: "i2", startedAt: noon.adding(30 * aSecond))
    for minute in 1...12 {
      let now = noon.adding(Int64(minute) * aMinute)
      try await service.take(next.sent(), at: now)
      _ = try await service.lookEachMinute(now: now, isTheFirst: false, wentOn: {})
    }
    let mayHaveBeenTheShops = refused == nil || refused == "shop"
    #expect(
      try await service.told() == (mayHaveBeenTheShops ? [] : [Told(.restarted, of: "web-1")]))
  }
}

/// The looks go on from where they ended: what came while none was made is looked at once it is, however long ago, and once
/// alone.
@Test func aLookThatDidNotRunIsMadeUpFor() async throws {
  try await withService { service, _, _ in
    var now = try await service.lookFor(after: noon)
    try await service.take(
      ShopProcess().sent([ran("order", .failed, "db", at: now, trace: 1)], stoppedAt: now), at: now)
    now = now.adding(20 * anHour)
    // a phone's day without a network, a server's batch that waited: it happened before the last look and comes now
    try await service.take(
      ShopProcess().sent([ran("ship", .failed, "db", at: noon, trace: 2)]), at: now)
    let look = try await service.lookEachMinute(now: now, isTheFirst: true, wentOn: {})
    #expect(look.absences.count == 1)
    now = try await service.lookFor(after: now)
    #expect(try await service.told() == [Told(.failed, of: "order"), Told(.failed, of: "ship")])
    // of what was looked at nothing is looked at again
    let again = try await service.lookEachMinute(
      now: now.adding(aMinute), isTheFirst: false, wentOn: {})
    #expect(again.asked == 0)
  }
}

/// Many runs are looked at in pages, each a transaction, and none twice or never.
@Test func theMinutesLookGoesByPages() async throws {
  try await withService { service, _, _ in
    let runs = (0..<runsAPage * 2 + 7).map { ran("order", at: noon, trace: $0) }
    try await service.take(ShopProcess().sent(runs), at: noon)
    _ = try await service.lookEachMinute(now: noon, isTheFirst: true, wentOn: {})
    let look = try await service.lookEachMinute(
      now: noon.adding(aMinute), isTheFirst: false, wentOn: {})
    #expect(look.asked == runs.count)
    #expect(look.transactions == 1 + 3)
  }
}
