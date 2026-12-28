import Domain
import Foundation
import Reports

@testable import Ingest
@testable import Service
@testable import Store

// A shop of made days, the same ones of a seed: what its server and its app send, slice by slice, with a fault planted or none.

/// SplitMix64: the same numbers of a seed on every machine, and a value, so that a shop goes on alike wherever it is copied to.
struct Seeded: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var mixed = state
    mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
    mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
    return mixed ^ (mixed >> 31)
  }

  mutating func share() -> Double { Double(next() >> 11) / Double(1 << 53) }
  mutating func happens(_ chance: Double) -> Bool { share() < chance }
  mutating func among(_ count: Int) -> Int { Int(holding: share() * Double(count)) }

  /// Of a normal distribution.
  mutating func normal() -> Double {
    (-2 * log(1 - share())).squareRoot() * cos(2 * .pi * share())
  }

  /// How many of a mean of `mean` come.
  mutating func count(of mean: Double) -> Int {
    guard mean < 40 else {
      return max(0, Int(holding: (mean + normal() * mean.squareRoot()).rounded()))
    }
    var (count, left) = (0, exp(-mean))
    let place = share()
    var term = left
    while place > left, count < 400 {
      count += 1
      term *= mean / Double(count)
      left += term
    }
    return count
  }
}

/// What people do in the shop: an operation of the app, the request that it makes, and the flow that the server runs in it.
struct ShopWork {
  var operation: String
  var request: String
  var flow: String?
  /// Of all that is done.
  var part: Double
  var milliseconds: Double
  /// The words by which it is refused on a usual day, with their shares.
  var refusals: [(word: String, share: Double)] = []
}

let shopWork: [ShopWork] = [
  ShopWork(operation: "openHome", request: "GET /products", part: 0.24, milliseconds: 40),
  ShopWork(
    operation: "openProduct", request: "GET /products/{id}", part: 0.22, milliseconds: 25,
    refusals: [("notFound", 0.01)]),
  ShopWork(operation: "search", request: "GET /search", part: 0.12, milliseconds: 90),
  ShopWork(
    operation: "openOrders", request: "GET /orders", part: 0.08, milliseconds: 35),
  ShopWork(
    operation: "logIn", request: "POST /login", flow: "logIn", part: 0.07, milliseconds: 120,
    refusals: [("wrongPassword", 0.08), ("locked", 0.005)]),
  ShopWork(
    operation: "addToCart", request: "POST /cart", flow: "addToCart", part: 0.12, milliseconds: 30,
    refusals: [("soldOut", 0.05), ("tooMany", 0.004)]),
  ShopWork(
    operation: "useCoupon", request: "POST /coupons", flow: "useCoupon", part: 0.03,
    milliseconds: 25,
    refusals: [("expired", 0.2), ("unknown", 0.1), ("used", 0.03)]),
  ShopWork(
    operation: "order", request: "POST /orders", flow: "order", part: 0.04, milliseconds: 150,
    refusals: [("soldOut", 0.02), ("addressMissing", 0.01)]),
  ShopWork(
    operation: "pay", request: "POST /payments", flow: "pay", part: 0.035, milliseconds: 600,
    refusals: [("cardDeclined", 0.07), ("noFunds", 0.03)]),
  ShopWork(
    operation: "editProfile", request: "PUT /profile", flow: "editProfile", part: 0.02,
    milliseconds: 45, refusals: [("nameTaken", 0.03)]),
  ShopWork(
    operation: "review", request: "POST /reviews", flow: "review", part: 0.012, milliseconds: 40,
    refusals: [("tooShort", 0.1), ("notBought", 0.02)]),
  ShopWork(
    operation: "watch", request: "POST /watches", flow: "watch", part: 0.012, milliseconds: 20,
    refusals: [("tooMany", 0.01)]),
  // `rareADay`, of a shop of any size
  ShopWork(
    operation: "returnOrder", request: "POST /returns", flow: "returnOrder", part: 0,
    milliseconds: 80, refusals: [("tooLate", 0.1)]),
]

/// What goes wrong with the shop, one thing in each test.
enum ShopFault: Equatable, CaseIterable {
  /// Of the orders, 11 in 100 end in an error that the server never logged before.
  case anOrderFails
  /// `GET /orders` takes four times as long.
  case ordersAreSlower
  /// `wrongPassword` comes twice as often, the refusal that a shop of any size has enough of in a few days.
  case aRefusalDoubles
  /// One caller is refused 54 times in an hour.
  case oneCallerTriesOn
  /// `pay` ends once with the word that its code says is its own fault.
  case aFaultWord
  case aProcessIsKilled
  case theServerFallsSilent
  /// The night's job does not run.
  case aJobDoesNotRun
  /// One order is paid, and never sent.
  case anOrderIsNotFollowed
  /// The app's new version crashes in 4 of 100 launches.
  case theAppCrashes
  /// The ten returns a day each take four times as long.
  case aRareOneIsSlower
}

/// A shop as it goes on: a value, so that days without a fault are made once and each fault goes on from a copy of them.
struct MadeShop {
  static let sliceMinutes = 5
  /// How often a day the rarest of what is done is done.
  static let rareADay = 10.0
  var random: Seeded
  /// The start of the next slice.
  var now: Timestamp
  /// The fault that every run since is of: nil while all is well.
  var fault: ShopFault?
  /// How much of the fault there is.
  var faultLeft = 1.0
  /// Runs a day, of an app's operations and so of the requests that they make.
  var perDay: Double
  /// Of an app's launch, which sends one batch.
  private let perLaunch: Double
  private let people: Int

  private(set) var process: ShopProcess
  /// The app's versions with when each came out.
  private(set) var versions: [(name: String, at: Timestamp)]
  private var deploys: [Timestamp] = []
  private var releases = 1
  private var runs = 0
  private var isSilent = false
  /// How much more or less often than usual each word comes today, by the work and the word.
  private var today: [String: Double] = [:]
  /// What was paid and is not sent yet.
  private var toSend: [(order: String, at: Timestamp)] = []
  private var isOneNeverSent = false
  private var trying: (left: Int, word: ShopWork)?

  /// What came of a slice: the server's batches and the app's, and the releases that began in it, in the order in which vigil has them.
  enum Sent {
    case registered(version: Int, isTheApps: Bool)
    case batch(PlannedBatch)
  }

  init(seed: UInt64, perDay: Double, perLaunch: Double = 7, from start: Timestamp) {
    random = Seeded(state: seed)
    (now, self.perDay, self.perLaunch) = (start, perDay, perLaunch)
    people = max(60, Int(holding: perDay / perLaunch / 3))
    process = ShopProcess(release: "s1", instance: "p1", startedAt: start)
    versions = [("1", start.adding(-30 * aDay))]
  }

  /// How much is done in an hour of the day, a night's least and an evening's most, of a mean of 1.
  private static let ofAnHour = [
    0.23, 0.17, 0.12, 0.12, 0.17, 0.35, 0.7, 1.05, 1.28, 1.4, 1.5, 1.6, 1.75, 1.6, 1.5, 1.5, 1.6,
    1.75,
    1.95, 2.2, 2.3, 1.95, 1.3, 0.7,
  ].map { $0 / 1.2 }

  /// Has the server deployed at the start of the next slice, as `s<releases + 1>`.
  mutating func deploy() { deploys.append(now) }
  /// The hash of the commit that a version of either is made of.
  static func commit(of version: Int) -> String {
    let digits = String(version)
    return String(repeating: "0", count: 40 - digits.count) + digits
  }
  /// The commit that the next deploy brings.
  var nextCommit: String { Self.commit(of: releases + 1) }

  mutating func releaseTheApp() { versions.append(("\(versions.count + 1)", now)) }

  /// The slice that begins at `now`, as it has come when it ends.
  mutating func next() -> (at: Timestamp, sent: [Sent]) {
    let hour = Int(now.hour % 24)
    let day = now.day
    var sent: [Sent] = []
    if now.rawValue % aDay == 0 { beginDay() }
    let end = now.adding(Int64(Self.sliceMinutes) * aMinute)
    defer { now = end }

    if let version = versions.last, version.at == now {
      sent.append(.registered(version: versions.count, isTheApps: true))
    }
    // one that is killed says nothing, and its unit starts the next one
    let isKilled = fault == .aProcessIsKilled && !isSilent
    if deploys.contains(now) || isKilled {
      if isKilled { isSilent = true } else { sent.append(.batch(process.sent(stoppedAt: now))) }
      if deploys.contains(now) {
        releases += 1
        sent.append(.registered(version: releases, isTheApps: false))
      }
      process = ShopProcess(
        release: "s\(releases)", instance: "p\(now.rawValue)", startedAt: now.adding(aSecond))
      deploys.removeAll { $0 <= now }
    }

    var ofServer: [PlannedRun] = []
    var errors: [PlannedReport] = []
    let isServing = fault != .theServerFallsSilent
    let load = Self.ofAnHour[hour]
    for _ in 0..<random.count(of: perDay / perLaunch * load * Double(Self.sliceMinutes) / 1_440) {
      let person = random.among(people)
      let version = version(of: person)
      let at = now.adding(Int64(holding: random.share() * Double(Self.sliceMinutes) * 60) * aSecond)
      var ofApp: [PlannedRun] = []
      for _ in 0..<max(1, random.count(of: perLaunch)) {
        work(aWork(), by: person, at: at, load: load, isServing, &ofApp, &ofServer, &errors)
      }
      let crashes =
        fault == .theAppCrashes && version == versions.last?.name && random.happens(0.04)
        ? [crashed(in: "total", at: at)] : []
      sent.append(
        .batch(
          phone(ofApp, crashes: crashes, install: "phone\(person)", version: version, launched: at))
      )
    }
    if var one = trying, one.left > 0 {
      let count = min(one.left, 6)
      for _ in 0..<count {
        // the web's, whose requests no operation of the app holds
        serve(
          one.word, refused: "wrongPassword", by: "browser:one", at: now, load: load,
          trace: newTrace(), inside: nil, &ofServer, &errors)
      }
      one.left -= count
      trying = one
    }
    let rules = [
      rule(
        "pay", faults: ["ledgerMismatch"],
        followedBy: [FollowRule(word: nil, flow: "send", withinSeconds: 7_200)]),
      rule("logIn"), rule("tidyUp", longestSilence: 100_000), rule("order"),
    ]
    guard isServing else { return (end, sent) }
    // the night's job, and each order sent an hour after it was paid
    if hour == 3, now.rawValue % anHour == 0, fault != .aJobDoesNotRun {
      ofServer.append(
        ran(
          "tidyUp", at: now, trace: newTrace(), ms: 40_000 + Int64(random.among(20_000)),
          caller: "job:tidyUp"))
    }
    for (order, at) in toSend where at.adding(anHour) <= now {
      if fault == .anOrderIsNotFollowed, !isOneNeverSent {
        isOneNeverSent = true
      } else {
        ofServer.append(
          ran("send", at: now, trace: newTrace(), ms: 200, caller: "job:send", subject: order))
      }
    }
    toSend.removeAll { $0.at.adding(anHour) <= now }
    sent.append(
      .batch(process.sent(ofServer, errors: errors, rules: rules, id: "\(day) \(now.rawValue)")))
    return (end, sent)
  }

  private mutating func beginDay() {
    today = [:]
    for work in shopWork {
      // a word comes a tenth more or less often from day to day, as what is sold and who comes changes
      for (word, _) in work.refusals { today[work.request + word] = exp(random.normal() * 0.1) }
    }
  }

  /// Has one caller try on from here on.
  mutating func tryOn(_ times: Int) {
    trying = (times, shopWork[4])
  }

  private func version(of person: Int) -> String {
    // each phone takes a version some days after it came out: a third of them in the first, and most in a week
    let place = Double((person * 7_919) % people) / Double(people)
    let days = -3 * log(1 - place)
    return versions.last { $0.at.adding(Int64(holding: days * Double(aDay))) <= now }?.name
      ?? versions[0].name
  }

  private mutating func aWork() -> ShopWork {
    var place = random.share()
    if place < Self.rareADay / perDay { return shopWork[shopWork.count - 1] }
    place = random.share()
    for work in shopWork {
      if place < work.part { return work }
      place -= work.part
    }
    return shopWork[0]
  }

  private mutating func newTrace() -> Int {
    runs += 1
    return runs
  }

  private mutating func took(_ milliseconds: Double, load: Double) -> Int64 {
    Int64(holding: milliseconds * exp(random.normal() * 0.5) * (1 + 0.1 * load)) + 1
  }

  /// One piece of work, with the tries again of who was refused.
  private mutating func work(
    _ work: ShopWork, by person: Int, at time: Timestamp, load: Double, _ isServing: Bool,
    _ ofApp: inout [PlannedRun], _ ofServer: inout [PlannedRun], _ errors: inout [PlannedReport]
  ) {
    let who = "device:phone\(person)"
    var at = time
    while true {
      let trace = newTrace()
      guard isServing else {
        ofApp.append(
          ran(
            work.operation, .failed, "noConnection", kind: .app, at: at, trace: trace, ms: 5_000,
            caller: who))
        return
      }
      var refused: String?
      var place = random.share()
      for (word, share) in work.refusals {
        let part =
          share * (today[work.request + word] ?? 1)
          * (word == "wrongPassword" && fault == .aRefusalDoubles ? 1 + faultLeft : 1)
        if place < part {
          refused = word
          break
        }
        place -= part
      }
      let (outcome, word, ms) = serve(
        work, refused: refused, by: who, at: at, load: load, trace: trace, inside: 1, &ofServer,
        &errors)
      let isCancelled = outcome == .ok && random.happens(0.002)
      // what the network adds
      ofApp.append(
        ran(
          work.operation, isCancelled ? .failed : outcome, isCancelled ? cancelledWord : word,
          kind: .app, at: at, trace: trace,
          ms: ms + took(60, load: 0), caller: who))
      guard refused != nil, random.happens(0.35) else { return }
      at = at.adding(5 * aSecond)
    }
  }

  /// What the server does of it: the request, and the flow in it.
  @discardableResult
  private mutating func serve(
    _ work: ShopWork, refused: String?, by who: String, at time: Timestamp, load: Double,
    trace: Int, inside parent: Int?,
    _ runs: inout [PlannedRun], _ errors: inout [PlannedReport]
  ) -> (RunOutcome, String, Int64) {
    var ms = took(work.milliseconds, load: load)
    if fault == .ordersAreSlower && work.operation == "openOrders"
      || fault == .aRareOneIsSlower && work.operation == "returnOrder"
    {
      ms *= 4
    }
    var (outcome, word): (RunOutcome, String) = refused.map { (.refused, $0) } ?? (.ok, "")
    if fault == .anOrderFails, work.flow == "order", random.happens(0.11 * faultLeft) {
      (outcome, word) = (.failed, "error")
      errors.append(logged("total()", at: time, trace: trace))
    }
    if fault == .aFaultWord, work.flow == "pay", outcome == .ok {
      (outcome, word, fault) = (.refused, "ledgerMismatch", nil)
    }
    // two warnings that every day has
    if random.happens(0.002) { errors.append(logged("cache()", .warn, at: time, trace: trace)) }
    if random.happens(0.0005) { errors.append(logged("retry()", .warn, at: time, trace: trace)) }
    let subject = work.flow == "pay" ? "order:\(trace)" : nil
    if work.flow == "pay", outcome == .ok { toSend.append(("order:\(trace)", time)) }
    runs.append(
      ran(
        work.request, outcome, word, kind: .request, at: time, trace: trace, span: 2,
        inside: parent, ms: ms + 2, caller: who))
    if let flow = work.flow {
      runs.append(
        ran(
          flow, outcome, word, at: time, trace: trace, span: 3, inside: 2, ms: ms, caller: who,
          subject: subject))
    }
    return (outcome, outcome == .failed ? "server" : word, ms + 2)
  }
}

/// What a while of the shop came to.
struct MadeWhile {
  /// Each problem that opened, with when.
  var opened: [(at: Timestamp, told: Told, release: Int64?)] = []
  /// Every other change of one: back, gone and so on.
  var changed: [(at: Timestamp, what: ProblemNews.What)] = []
  var runs = 0
  var asked = 0
  var hourly: [Duration] = []
  /// The longest transaction of the hour's looks, and that of the minute's.
  var longestTransaction = Duration.zero
  var longestOfTheMinutes = Duration.zero
  /// How long making the days, storing what they sent, the worker, and the minute's looks took.
  var making = Duration.zero
  var storing = Duration.zero
  var reading = Duration.zero
  var minutely = Duration.zero
}

extension Service {
  /// Has the shop go on until `end`, as vigil takes what it sends, with a minute's look after each slice and an hour's each hour.
  /// `each` is asked before each slice, and may have the shop deployed or a fault planted.
  func go(
    on shop: inout MadeShop, until end: Timestamp,
    each: (inout MadeShop) async throws -> Void = { _ in }
  ) async throws -> MadeWhile {
    var made = MadeWhile()
    func took(_ news: [ProblemNews], at time: Timestamp) async throws {
      for one in news {
        if one.what == .opened, let id = one.problem {
          let problem = try await store.read { tx in try tx.problem(id) }
          if let problem { made.opened.append((time, Told(problem), problem.release?.rawValue)) }
        } else {
          made.changed.append((time, one.what))
        }
      }
    }
    while shop.now < end {
      try await each(&shop)
      let clock = ContinuousClock()
      var began = clock.now
      func lap() -> Duration {
        defer { began = clock.now }
        return clock.now - began
      }
      let (at, sent) = shop.next()
      made.making += lap()
      for one in sent {
        switch one {
        case .registered(let version, let isTheApps):
          try await release(
            isTheApps ? "\(version)" : "s\(version)", app: isTheApps,
            commits: (1...version).reversed().map(MadeShop.commit),
            at: at)
        case .batch(let batch):
          made.runs += batch.runs.count
          try await took(take(batch, at: at).problems, at: at)
        }
      }
      made.storing += lap()
      while case .symbolicated(_, _, _, let problems)? = try await symbolicateNext(now: at) {
        try await took(problems, at: at)
      }
      made.reading += lap()
      let ofTheMinute = try await lookEachMinute(now: at, isTheFirst: false, wentOn: {})
      made.longestOfTheMinutes = max(made.longestOfTheMinutes, ofTheMinute.longestTransaction)
      try await took(ofTheMinute.problems, at: at)
      made.minutely += lap()
      if at.rawValue % anHour == 0 {
        let look = try await lookEachHour(now: at, wentOn: {})
        made.hourly.append(look.duration)
        made.asked = max(made.asked, look.asked)
        made.longestTransaction = max(made.longestTransaction, look.longestTransaction)
        try await took(look.problems, at: at)
      }
    }
    return made
  }
}

/// A deploy or three on most days, at the hours in which people work, and a version of the app each week.
func asUsual(_ shop: inout MadeShop) {
  let minutes = shop.now.rawValue % aDay / aMinute
  guard (9 * 60..<19 * 60).contains(Int(minutes)) else { return }
  // of ten hours of 5 minutes each
  if shop.random.happens(1.5 / 120) { shop.deploy() }
  if shop.now.day % 7 == 2, minutes == 11 * 60 { shop.releaseTheApp() }
}
