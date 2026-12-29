import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Testing
import VigilHarness

@testable import Store

private let noon = Timestamp(rawValue: 1_765_454_400_000_000)
private let aMinute: Int64 = 60_000_000

/// The steps of SQLite's machine that the dearest page of the minute's look takes: each run of it is a refusal of one caller, who has all
/// the others beside it within the rule's time, in one trace of all, and none came before the page. The refusals are of two parts, and as many
/// of a debug build came at the time of the first.
private func steps(ofAPageBeside refusals: Int) async throws -> Int {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let (api, release, ends) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api").id
      let release = try tx.ensureRelease(service: api, version: "c1", build: "", at: noon)
      let coupon = try tx.runName("coupon", kind: .flow, of: api)
      try tx.setRule(
        FlowRule(
          faults: ["expired"], repeatedAfter: 5, longestSilenceSeconds: nil, followedBy: []),
        of: coupon, saidByAProcessFrom: noon, at: noon)
      _ = try tx.beginMinute(at: noon, isTheFirst: true, refused: [])
      return (
        api, release,
        try ["", "b"].map {
          try tx.runEnd(of: coupon, part: $0, outcome: .refused, word: "expired")
        }
      )
    }
    try await store.write { tx in
      for number in 0..<refusals {
        var one = run(of: ends[number % 2], .refused, at: noon.adding(Int64(number)))
        one.spanID = Data((0..<8).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) })
        _ = try tx.insertRun(one, of: api, release: release, instance: "i")
      }
      for number in 0..<refusals {
        var one = run(of: ends[number % 2], .refused, at: noon)
        one.counts = false
        _ = try tx.insertRun(one, of: api, release: release, instance: "i")
      }
    }
    _ = try await store.write { tx in try tx.lookAtRuns(at: noon) }
    let looked = try await statementsThatRan(on: store.database) {
      let page = try await store.write { tx in try tx.lookAtRuns(at: noon.adding(2 * aMinute)) }
      try #require(page.flows == runsAPage)
      try #require(!page.isLast)
      try #require(page.problems.map(\.what) == [.opened, .joined])
    }
    try await store.close()
    // the trace that all of the page's runs are of is read once
    let ofTheTrace = looked.filter { $0.sql.contains("WHERE trace_id =") }
    try #require(ofTheTrace.map(\.runs) == [1, 1])
    return looked.reduce(0) { $0 + $1.steps }
  }
}

/// A page holds the writer for as long as its runs ask of, which is bounded: a caller with many times the refusals that a rule looks at,
/// in a trace of as many runs, costs it no step more.
@Test func aPageOfOneCallersRefusalsCostsNoMoreBesideMore() async throws {
  let (few, many) = (try await steps(ofAPageBeside: 3_000), try await steps(ofAPageBeside: 9_000))
  #expect(many <= few)
}

/// The steps that a page of failed flows of the server takes, each of which asks one trace for what failed it, beside so many runs and
/// errors in it of the app, of another project's server and of a debug build, and so many errors of the server's own `warn`.
private func steps(ofAPageOfFailedFlowsBeside others: Int) async throws -> Int {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    try await store.write { tx in
      let shop = try #require(try tx.insertProject(slug: "shop"))
      let bank = try #require(try tx.insertProject(slug: "bank"))
      func server(_ project: ProjectID, _ name: String) throws -> (
        service: ServiceID, release: ReleaseID, end: RunEndID
      ) {
        let service = try tx.ensureService(project: project, name: name).id
        let order = try tx.runName("order", kind: .flow, of: service)
        return (
          service, try tx.ensureRelease(service: service, version: "c1", build: "", at: noon),
          try tx.runEnd(of: order, part: "", outcome: .failed, word: "db")
        )
      }
      // the app's service is the first, as rows of the first are read first
      let app = try server(shop, "android")
      let (api, other) = (try server(shop, "api"), try server(bank, "api"))
      _ = try tx.beginMinute(at: noon, isTheFirst: true, refused: [])
      // each in the one trace of `run(of:_:at:)`
      for number in 0..<runsAPage + 1 {
        _ = try tx.insertRun(
          run(of: api.end, .failed, at: noon.adding(Int64(number))), of: api.service,
          release: api.release, instance: "i")
      }
      let trace = String(repeating: "07", count: 16)
      for sender in [app, other, api] {
        let warn = try #require(
          try tx.group(
            fingerprint: "w", title: "w", outcome: .loggedError, isAWarning: true,
            release: sender.release,
            on: ArrivalDay(service: sender.service, sender: .server, at: noon)))
        for number in 0..<others {
          var one = run(of: sender.end, .failed, at: noon)
          one.counts = sender.service != api.service
          _ = try tx.insertRun(one, of: sender.service, release: sender.release, instance: "i")
          try tx.db.execute(
            """
            INSERT INTO reports (service_id, release_id, instance, received_at, kind, dedupe_key, trace_id, symbolication,
            counts, group_id, at) VALUES (\(sender.service.rawValue), \(sender.release.rawValue), 'i', 0, 'k',
            \("\(number)"), \(trace), '{}', 1, \(warn.rawValue), 0)
            """)
        }
      }
    }
    _ = try await store.write { tx in try tx.lookAtRuns(at: noon) }
    let looked = try await statementsThatRan(on: store.database) {
      let page = try await store.write { tx in try tx.lookAtRuns(at: noon.adding(2 * aMinute)) }
      try #require(page.flows == runsAPage)
      try #require(!page.isLast)
      try #require(page.problems.map(\.what) == [.opened])
    }
    try await store.close()
    return looked.reduce(0) { $0 + $1.steps }
  }
}

/// What anybody but the server's production writes into a trace, and however often the server warns in it, costs a page no step more.
@Test func aPageOfAServersFailedFlowsCostsNoMoreBesideMoreOfOthersInTheirTrace() async throws {
  let few = try await steps(ofAPageOfFailedFlowsBeside: 300)
  #expect(try await steps(ofAPageOfFailedFlowsBeside: 3_000) <= few)
}

/// The steps that asking of a name takes whose refusals rose in the second of two live releases, beside so many refusals of a version that
/// is not live, and as many of an hour whose counts are not whole.
private func steps(ofARiseBeside others: Int) async throws -> Int {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let (api, name, live) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let order = try tx.runName("order", kind: .flow, of: api.id)
      let sound = try tx.runEnd(of: order, part: "", outcome: .ok, word: "")
      let refused = try tx.runEnd(of: order, part: "", outcome: .refused, word: "soldOut")
      func made(_ version: String) throws -> ReleaseID {
        try tx.ensureRelease(service: api.id, version: version, build: "", at: noon)
      }
      func refuse(_ count: Int, in release: ReleaseID, from time: Timestamp) throws {
        for number in 0..<count {
          var one = run(of: refused, .refused, at: time.adding(Int64(number)))
          one.caller = "device:\(number)"
          _ = try tx.insertRun(one, of: api.id, release: release, instance: "i")
        }
      }
      let live = [try made("c1"), try made("c2")]
      for (release, count) in zip(live, [35, 140]) {
        try refuse(count, in: release, from: noon)
        for (end, runs) in [(sound, 700 - count), (refused, count)] {
          var durations = RunDurations()
          for _ in 0..<runs {
            durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
          }
          try tx.addRuns(durations, of: end, release: release, hour: noon.hour)
        }
      }
      try refuse(others, in: try made("made up"), from: noon.adding(aMinute))
      try refuse(others, in: live[1], from: noon.adding(60 * aMinute))
      return (api, order, live)
    }
    let looked = try await statementsThatRan(on: store.database) {
      let asked = try await store.read { tx in
        try tx.askOf(
          AskedName(id: name, name: "order"), of: api,
          releases: live.map { LiveRelease(id: $0, liveAt: noon) },
          in: CountedIn(releases: live, from: noon.hour - 24, leftOut: [noon.hour + 1]))
      }
      try #require(asked.suspects.map(\.facts.rule) == [.more])
    }
    try await store.close()
    return looked.reduce(0) { $0 + $1.steps }
  }
}

/// A rise reads the rows that it is counted in alone, so what stands beside them costs it no step more.
@Test func aRiseCostsNoMoreBesideMoreRowsThatItIsNotCountedIn() async throws {
  let few = try await steps(ofARiseBeside: 300)
  #expect(try await steps(ofARiseBeside: 3_000) <= few)
}

/// The steps that asking of a name takes that became slower in the second of two live releases, of each of which there are a hundred slow runs
/// and so many fast ones, the half of them newer than the slow ones and the others older.
private func steps(ofASlownessBeside fast: Int) async throws -> Int {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let slow = 100
    let (api, name, live) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let order = try tx.runName("order", kind: .flow, of: api.id)
      let end = try tx.runEnd(of: order, part: "", outcome: .ok, word: "")
      let live = try ["c1", "c2"].map {
        try tx.ensureRelease(service: api.id, version: $0, build: "", at: noon)
      }
      for (release, longer) in zip(live, [20, 100]) {
        for number in 0..<fast + slow {
          var one = run(of: end, .ok, at: noon.adding(Int64(number)))
          one.caller = "device:\(number)"
          let isSlow = (fast / 2..<fast / 2 + slow).contains(number)
          // in four buckets of the slow ones
          one.durationMicroseconds = isSlow ? 80_000 + 20_000 * Int64(number % 4) : 20_000
          _ = try tx.insertRun(one, of: api.id, release: release, instance: "i")
        }
        var durations = RunDurations()
        for number in 0..<700 {
          durations.add(
            microseconds: number < longer ? 80_000 + 20_000 * Int64(number % 4) : 20_000,
            databaseMicroseconds: 1, outsideMicroseconds: 1)
        }
        try tx.addRuns(durations, of: end, release: release, hour: noon.hour)
      }
      return (api, order, live)
    }
    let looked = try await statementsThatRan(on: store.database) {
      let asked = try await store.read { tx in
        try tx.askOf(
          AskedName(id: name, name: "order"), of: api,
          releases: live.map { LiveRelease(id: $0, liveAt: noon) },
          in: CountedIn(releases: live, from: noon.hour, leftOut: []))
      }
      try #require(asked.suspects.map(\.facts.rule) == [.slower])
    }
    try await store.close()
    return looked.reduce(0) { $0 + $1.steps }
  }
}

/// A slowness reads the slow runs alone: the fast ones, newer or older than these, cost it no step more.
@Test func aSlownessCostsNoMoreBesideMoreFastRuns() async throws {
  async let few = steps(ofASlownessBeside: 300)
  async let many = steps(ofASlownessBeside: 3_000)
  #expect(try await many <= few)
}

/// The steps that asking of a name takes whose refusals rose in the last of so many live releases, beside so many hours whose counts are not
/// whole. Of each release each break of the hours holds as many refusals as are read of one side of the rise, in each of so many parts of the flow.
private func steps(ofARiseIn releases: Int, brokenBy hoursNotWhole: Int, inParts parts: Int = 1)
  async throws -> Int
{
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let first = noon.hour - Int64(2 * hoursNotWhole)
    let hours = try storedJSON(Array(0...hoursNotWhole))
    let rows = try storedJSON(Array(1...maxRowsOfASuspect / 2))
    let (api, name, live) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let order = try tx.runName("order", kind: .flow, of: api.id)
      let ends = try (1...parts).map { part in
        (
          sound: try tx.runEnd(of: order, part: "\(part)", outcome: .ok, word: ""),
          refused: try tx.runEnd(of: order, part: "\(part)", outcome: .refused, word: "soldOut")
        )
      }
      let live = try (1...releases).map {
        try tx.ensureRelease(service: api.id, version: "c\($0)", build: "", at: noon)
      }
      for (release, end) in live.flatMap({ release in ends.map { (release, $0) } }) {
        try tx.db.execute(
          """
          INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, database_us, outside_us, calls, trace_id, span_id,
          before, caller, counts) SELECT \(api.id.rawValue), \(release.rawValue), \(end.refused.rawValue), 'i',
          (\(first) + 2 * hours.value) * 3600000000 + rows.value, 5, 1, 1, '[]', zeroblob(16), zeroblob(8), '[]', 'device:' || rows.value, 1
          FROM json_each(\(hours)) AS hours, json_each(\(rows)) AS rows
          """)
        for (end, runs) in [(end.sound, 700), (end.refused, release == live.last ? 300 : 20)] {
          var durations = RunDurations()
          for _ in 0..<runs {
            durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
          }
          try tx.addRuns(durations, of: end, release: release, hour: noon.hour)
        }
      }
      return (api, order, live)
    }
    let looked = try await statementsThatRan(on: store.database) {
      let asked = try await store.read { tx in
        try tx.askOf(
          AskedName(id: name, name: "order"), of: api,
          releases: live.map { LiveRelease(id: $0, liveAt: noon) },
          in: CountedIn(
            releases: live, from: first,
            leftOut: (0..<hoursNotWhole).map { first + Int64(2 * $0 + 1) }))
      }
      try #require(asked.suspects.map(\.facts.rule) == [.more])
    }
    try await store.close()
    return looked.reduce(0) { $0 + $1.steps }
  }
}

/// Of each side of a rise so many rows are read in all, in however many releases and breaks of the hours they lie: ten times as many of
/// these cost no tenth more, which is the looks for the rows.
@Test func aRiseReadsNoMoreRowsOfMoreReleasesAndBreaksOfTheHours() async throws {
  async let few = steps(ofARiseIn: 2, brokenBy: 0)
  async let many = steps(ofARiseIn: 5, brokenBy: 3)
  #expect(try await many <= few + few / 10)
}

/// Nor does it read more of more ends: a flow of many parts has an end in each, and its rise is one question.
@Test func aRiseReadsNoMoreRowsOfMoreEnds() async throws {
  async let few = steps(ofARiseIn: 2, brokenBy: 0)
  async let many = steps(ofARiseIn: 2, brokenBy: 0, inParts: 8)
  #expect(try await many <= few + few / 10)
}

/// A release whose rows are older than all of another's is read all the same: the refusals of its one caller count once a day, however many
/// newer ones the other has.
@Test func noReleaseOfARiseIsPushedOutByTheRowsOfAnother() async throws {
  try await withStore { store, _ in
    let asked = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let order = try tx.runName("order", kind: .flow, of: api.id)
      let sound = try tx.runEnd(of: order, part: "", outcome: .ok, word: "")
      let refused = try tx.runEnd(of: order, part: "", outcome: .refused, word: "soldOut")
      let most = maxRowsOfASuspect / 2
      var live: [LiveRelease] = []
      for (made, (count, callers)) in [(most / 2, 1), (most, most), (4 * most, 4 * most)]
        .enumerated()
      {
        let time = noon.adding(Int64(made) * aMinute)
        let release = try tx.ensureRelease(
          service: api.id, version: "c\(made)", build: "", at: time)
        live.append(LiveRelease(id: release, liveAt: time))
        for number in 0..<count {
          var one = run(of: refused, .refused, at: time.adding(Int64(number)))
          one.caller = "device:\(number % callers)"
          _ = try tx.insertRun(one, of: api.id, release: release, instance: "i")
        }
        // a hundredth of the rows, so that the rise stands out in one release alone
        for (end, runs) in [(sound, 250), (refused, [12, 25, 100][made])] {
          var durations = RunDurations()
          for _ in 0..<runs {
            durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
          }
          try tx.addRuns(durations, of: end, release: release, hour: noon.hour)
        }
      }
      return try tx.read.askOf(
        AskedName(id: order, name: "order"), of: api, releases: live,
        in: CountedIn(releases: live.map(\.id), from: noon.hour, leftOut: []))
    }
    // half of the rows that are read of before the rise are of the one caller
    let half = maxRowsOfASuspect / 4
    let part = Double(1 + half) / Double(2 * half)
    let suspect = try #require(asked.suspects.first)
    #expect(suspect.release.rawValue == 3)
    #expect(suspect.facts.before.count == Int(holding: (Double(12 + 25) * part).rounded()))
  }
}

/// One caller's many slow runs, which fill a bucket and are the newest, neither push another bucket's rows out nor count for less than they
/// are: each row stands for as many of its bucket's runs as were not read, so the callers of the slowness are those that there were.
@Test func aBucketOfOneCallersRunsSaysNothingOfAnothersCallers() async throws {
  try await withStore { store, _ in
    let ofOneCaller = 2 * maxRowsOfASuspect
    let ofOthers = 800
    let asked = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let order = try tx.runName("order", kind: .flow, of: api.id)
      let end = try tx.runEnd(of: order, part: "", outcome: .ok, word: "")
      let live = try ["c1", "c2"].map {
        LiveRelease(
          id: try tx.ensureRelease(service: api.id, version: $0, build: "", at: noon), liveAt: noon)
      }
      for (release, (slow, slower)) in zip(live, [(200, 0), (ofOthers, ofOneCaller)]) {
        var durations = RunDurations()
        for number in 0..<20_000 {
          var one = run(of: end, .ok, at: noon.adding(Int64(number)))
          one.durationMicroseconds =
            number < slow ? 80_000 : number < slow + slower ? 160_000 : 20_000
          one.caller = number < slow ? "device:\(number)" : "device:a"
          durations.add(
            microseconds: one.durationMicroseconds, databaseMicroseconds: 1, outsideMicroseconds: 1)
          // no fast run is read
          guard number < slow + slower else { continue }
          _ = try tx.insertRun(one, of: api.id, release: release.id, instance: "i")
        }
        try tx.addRuns(durations, of: end, release: release.id, hour: noon.hour)
      }
      return try tx.read.askOf(
        AskedName(id: order, name: "order"), of: api, releases: live,
        in: CountedIn(releases: live.map(\.id), from: noon.hour, leftOut: []))
    }
    let suspect = try #require(asked.suspects.first)
    guard case .slower(let facts) = suspect.facts else {
      Issue.record("wanted a slowness: \(suspect.facts)")
      return
    }
    // a caller of whom some rows were not read is as many as there are runs for each row that was
    let read = maxRowsOfASuspect / 2 - ofOthers
    let ofTheOne = Double(ofOneCaller) / Double(read)
    #expect(facts.longer == Share(ofOthers + Int(holding: ofTheOne.rounded()), of: 20_000))
    #expect(facts.longerBefore == Share(200, of: 20_000))
  }
}

/// What ran inside the most runs of a slowness did so by the runs that there were, though a bucket with the most of them has no more rows read than
/// another.
@Test func whatRanInsideASlownessIsAskedByTheRunsOfItsBuckets() async throws {
  try await withStore { store, _ in
    let (asked, inner) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let order = try tx.runName("order", kind: .flow, of: api.id)
      let inner = try tx.runName("stock", kind: .flow, of: api.id)
      let end = try tx.runEnd(of: order, part: "", outcome: .ok, word: "")
      let endOfTheInner = try tx.runEnd(of: inner, part: "", outcome: .ok, word: "")
      let live = try ["c1", "c2"].map {
        LiveRelease(
          id: try tx.ensureRelease(service: api.id, version: $0, build: "", at: noon), liveAt: noon)
      }
      var before = RunDurations()
      for _ in 0..<700 {
        before.add(microseconds: 20_000, databaseMicroseconds: 1, outsideMicroseconds: 1)
      }
      try tx.addRuns(before, of: end, release: live[0].id, hour: noon.hour)
      var since = RunDurations()
      // 5,000 of one bucket that held `stock`, and 700 of each of three others that did not
      let took: [Int64] = [80_000, 160_000, 320_000]
      for number in 0..<7_100 {
        let holdsTheInner = number >= 2_100
        var one = run(of: end, .ok, at: noon.adding(Int64(number * 7_919 % 7_100)))
        one.durationMicroseconds = holdsTheInner ? 640_000 : took[number % 3]
        one.caller = "device:\(number)"
        one.traceID = Data(
          (0..<16).map { $0 < 8 ? 0 : UInt8(truncatingIfNeeded: number >> ((15 - $0) * 8)) })
        since.add(
          microseconds: one.durationMicroseconds, databaseMicroseconds: 1, outsideMicroseconds: 1)
        _ = try tx.insertRun(one, of: api.id, release: live[1].id, instance: "i")
        guard holdsTheInner else { continue }
        one.end = endOfTheInner
        one.parentSpanID = one.spanID
        one.spanID = Data(repeating: 9, count: 8)
        _ = try tx.insertRun(one, of: api.id, release: live[1].id, instance: "i")
      }
      try tx.addRuns(since, of: end, release: live[1].id, hour: noon.hour)
      let asked = try tx.read.askOf(
        AskedName(id: order, name: "order"), of: api, releases: live,
        in: CountedIn(releases: live.map(\.id), from: noon.hour, leftOut: []))
      return (asked, inner)
    }
    #expect(asked.suspects.map(\.inside) == [[.slow(inner)]])
  }
}

/// The steps that asking of a service's groups takes, as many a day as an app's new ones at the most, beside those of so many days before the
/// ones that a rise is asked of.
private func steps(ofGroupsBesideThoseOf olderDays: Int) async throws -> Int {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let lately = 250
    try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api").id
      let release = try tx.ensureRelease(service: api, version: "c1", build: "", at: noon)
      for back in (0...olderDays).reversed() {
        let time = noon.adding(-Int64(back == 0 ? 0 : daysOfARise + back) * 24 * 60 * aMinute)
        let day = ArrivalDay(service: api, sender: .server, at: time)
        for number in 0..<lately {
          let group = try #require(
            try tx.group(
              fingerprint: "\(back) \(number)", title: "w", outcome: .loggedError, isAWarning: true,
              release: release, on: day))
          _ = try tx.countEvents(1, in: group, release: release, at: time, on: day)
        }
      }
    }
    let looked = try await statementsThatRan(on: store.database) {
      var asked = 0
      var passed: GroupPlace?
      repeat {
        let page = try await store.read { [passed] tx in
          try tx.askOfGroups(after: passed, limit: 100, at: noon)
        }
        asked += page.shares.values.reduce(0, +)
        passed = page.last
      } while passed != nil
      try #require(asked == lately)
    }
    try await store.close()
    return looked.reduce(0) { $0 + $1.steps }
  }
}

/// An hour's look goes through the groups that were met lately, a page at a time, each once: those of the days before cost it no step more.
@Test func theGroupsMetLatelyCostNoMoreBesideMoreOfTheDaysBefore() async throws {
  let few = try await steps(ofGroupsBesideThoseOf: 1)
  #expect(try await steps(ofGroupsBesideThoseOf: 10) <= few)
}

/// The most memory that this process held at once until now, in bytes.
private func peakMemory() -> Int {
  var usage = rusage()
  #if os(Linux)
    unsafe getrusage(Int32(RUSAGE_SELF.rawValue), &usage)
    return usage.ru_maxrss * 1_024
  #else
    unsafe getrusage(RUSAGE_SELF, &usage)
    return usage.ru_maxrss
  #endif
}

/// What the looks ask of a silent flow, and of a fix and a dismissal of what has no share, goes through every process since then, of which a
/// server that crashes as it starts has any number: the memory does not follow it. They are asked in a process of its own, whose memory no
/// other test's adds to.
@Test func theLivesOfAnyNumberOfProcessesAreNotHeld() async throws {
  await #expect(processExitsWith: .success) {
    try await withFolder { folder in
      let path = folder.appending(path: "vigil.db").path
      try await Store.make(at: path)
      let store = try await Store(path: path)
      let processes = 300_000
      let spacing: Int64 = 200_000
      let now = noon.adding(Int64(processes + 1) * spacing)
      let (api, flow, problem) = try await store.write { tx in
        let project = try #require(try tx.insertProject(slug: "shop"))
        let api = try tx.ensureService(project: project, name: "api")
        let release = try tx.ensureRelease(service: api.id, version: "c1", build: "", at: noon)
        let flow = try tx.runName("sweep", kind: .flow, of: api.id)
        try tx.setRule(
          FlowRule(faults: [], repeatedAfter: 5, longestSilenceSeconds: 3_600, followedBy: []),
          of: flow, saidByAProcessFrom: noon, at: noon)
        // each lived for half of the time until the next one
        try tx.db.execute(
          """
          WITH RECURSIVE made(number) AS (SELECT 1 UNION ALL SELECT number + 1 FROM made WHERE number < \(processes))
          INSERT INTO instances (service_id, instance, host, release_id, started_at, last_at, stopped_at, counts, life_node)
          SELECT \(api.id.rawValue), 'made ' || number, 'web-1', \(release.rawValue), \(noon.rawValue) + number * \(spacing),
          \(noon.rawValue) + number * \(spacing) + \(spacing / 2), \(noon.rawValue) + number * \(spacing) + \(spacing / 2), 1, 0 FROM made
          """)
        try tx.putMadeLivesUnderTheirNodes()
        let opened = try tx.found(
          .restarted(api.id, host: SentText("web-1")), by: .restarted, title: SentText("web-1"),
          of: api, in: release, at: noon
        ) { .restarted(ProblemFacts.Restart(lastSign: noon, startedAt: noon)) }
        return (api, flow, try #require(opened?.problem))
      }
      let before = peakMemory()
      let asked = try await store.read { tx in
        let restarted = try #require(try tx.problem(problem))
        return (
          heard: try tx.timeHeard(of: api, from: noon, to: now),
          silent: try tx.silence(of: flow, of: api, at: now),
          rate: try tx.rate(of: restarted, at: now)
        )
      }
      let grown = peakMemory() - before
      precondition(grown < 16 << 20, "\(grown) bytes for \(processes) processes")
      let heard = Int64(processes) * spacing / 2
      precondition(asked.heard == heard && asked.silent != nil, "\(asked)")
      precondition(asked.rate == Share(1, of: Int(heard / 3_600_000_000)), "\(asked)")
      try await store.close()
    }
  }
}

/// A name that is slower is asked of all its `ok` ends, and holds no more rows of a hundred of them than of one.
@Test func theRunsOfAnyNumberOfEndsAreNotHeld() async throws {
  await #expect(processExitsWith: .success) {
    try await withFolder { folder in
      let path = folder.appending(path: "vigil.db").path
      try await Store.make(at: path)
      let store = try await Store(path: path)
      let rows = try storedJSON(Array(1...2_500))
      let (api, order, live) = try await store.write { tx in
        let project = try #require(try tx.insertProject(slug: "shop"))
        let api = try tx.ensureService(project: project, name: "api")
        let order = try tx.runName("order", kind: .flow, of: api.id)
        let live = try ["c1", "c2"].map {
          try tx.ensureRelease(service: api.id, version: $0, build: "", at: noon)
        }
        for part in 0..<100 {
          let end = try tx.runEnd(of: order, part: "\(part)", outcome: .ok, word: "")
          for (release, microseconds) in zip(live, [20_000, 10_000_000] as [Int64]) {
            try tx.db.execute(
              """
              INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, ok_duration_bucket, database_us, outside_us, calls,
              trace_id, span_id, before, caller, counts) SELECT \(api.id.rawValue), \(release.rawValue), \(end.rawValue), 'i',
              \(noon.rawValue) + value, \(microseconds), \(durationBucket(of: microseconds)), 1, 1, '[]', zeroblob(16), zeroblob(8), '[]',
              'device:' || value, 1
              FROM json_each(\(rows))
              """)
            var durations = RunDurations()
            for _ in 0..<100 {
              durations.add(
                microseconds: microseconds, databaseMicroseconds: 1, outsideMicroseconds: 1)
            }
            try tx.addRuns(durations, of: end, release: release, hour: noon.hour)
          }
        }
        return (api, order, live)
      }
      let before = peakMemory()
      let asked = try await store.read { tx in
        try tx.askOf(
          AskedName(id: order, name: "order"), of: api,
          releases: live.map { LiveRelease(id: $0, liveAt: noon) },
          in: CountedIn(releases: live, from: noon.hour, leftOut: []))
      }
      let grown = peakMemory() - before
      precondition(asked.suspects.map(\.facts.rule) == [.slower], "\(asked)")
      precondition(grown < 8 << 20, "\(grown) bytes")
      try await store.close()
    }
  }
}

/// A server that its door refuses each minute has an absence a minute, which are one time in which vigil did not hear it: the hours of
/// a problem hold none of them by itself, and those after the time that is asked of are not held at all.
@Test func theAbsencesOfAnyNumberOfMinutesAreNotHeld() async throws {
  await #expect(processExitsWith: .success) {
    try await withFolder { folder in
      let path = folder.appending(path: "vigil.db").path
      try await Store.make(at: path)
      let store = try await Store(path: path)
      let minutes: Int64 = 500_000
      let refusedUntil = noon.adding(minutes * aMinute)
      let to = refusedUntil.adding(100 * aMinute)
      let last = to.adding(5 * minutes * aMinute)
      let api = try await store.write { tx in
        let project = try #require(try tx.insertProject(slug: "shop"))
        let api = try tx.ensureService(project: project, name: "api")
        let release = try tx.ensureRelease(service: api.id, version: "c1", build: "", at: noon)
        // a second of each minute at first, and one of every fifth of those that come after `to`
        for (start, spacing) in [(noon, aMinute), (to, 5 * aMinute)] {
          try tx.db.execute(
            """
            WITH RECURSIVE made(number) AS (SELECT 0 UNION ALL SELECT number + 1 FROM made WHERE number < \(minutes) - 1)
            INSERT INTO absences (project_id, from_at, to_at) SELECT \(project.rawValue), \(start.rawValue) + number * \(spacing),
            \(start.rawValue) + number * \(spacing) + 1000000 FROM made
            """)
        }
        try tx.db.execute(
          """
          INSERT INTO instances (service_id, instance, host, release_id, started_at, last_at, stopped_at, counts, life_node)
          VALUES (\(api.id.rawValue), 'i', 'web-1', \(release.rawValue), \(noon.rawValue), \(last.rawValue), \(last.rawValue), 1, 0)
          """)
        try tx.putMadeLivesUnderTheirNodes()
        return api
      }
      let before = peakMemory()
      let heard = try await store.read { tx in try tx.timeHeard(of: api, from: noon, to: to) }
      let grown = peakMemory() - before
      // all but the backoff after the last refusal's second, which began a minute before
      precondition(heard == 100 * aMinute + aMinute - 1_000_000 - longestBackoff, "\(heard)")
      precondition(grown < 4 << 20, "\(grown) bytes for \(minutes) absences")
      try await store.close()
    }
  }
}

/// The steps that the rate of a problem takes whose flow ran on six days, each hour in each of many parts, and that a read of all the kept
/// days takes.
@Test func theRateOfAProblemReadsEachDayOnce() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let problem = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let release = try tx.ensureRelease(service: api.id, version: "c1", build: "", at: noon)
      try tx.db.execute(
        "UPDATE releases SET live_at = \(noon.rawValue) WHERE id = \(release.rawValue)")
      let order = try tx.runName("order", kind: .flow, of: api.id)
      var one = RunDurations()
      one.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
      for part in 0..<20 {
        for outcome in [RunOutcome.ok, .refused] {
          let end = try tx.runEnd(
            of: order, part: "\(part)", outcome: outcome, word: outcome == .ok ? "" : "soldOut")
          for back in 0..<Int64(6 * 24) {
            try tx.addRuns(one, of: end, release: release, hour: noon.hour - back)
          }
        }
      }
      let opened = try tx.found(
        .end(order, .refused, word: SentText("soldOut")), by: .more, title: SentText("order"),
        of: api, in: release, at: noon
      ) { .more(.init(since: Share(9, of: 10), before: Share(1, of: 10))) }
      let id = try #require(opened?.problem)
      return try #require(try tx.read.problem(id))
    }
    func steps(_ read: @escaping @Sendable (ReadTx) throws -> Share) async throws -> Int {
      try await statementsThatRan(on: store.database) {
        let share = try await store.read { tx in try read(tx) }
        try #require(share == Share(20 * 6 * 24, of: 2 * 20 * 6 * 24))
      }.reduce(0) { $0 + $1.steps }
    }
    let once = try await steps { tx in
      try tx.sharesOfAProblem(problem, days: keptDays, at: noon)
        .reduce(Share(0, of: 0)) { $0 + $1.share }
    }
    let rate = try await steps { tx in try tx.rate(of: problem, at: noon) }
    #expect(rate <= 2 * once)
    try await store.close()
  }
}

/// When the service was next alive, as it is read, is what all of its processes say, however long each lived and wherever its two ends stand
/// towards the time: about a power of two of microseconds and of ten, from long ago, from before 1970 to after it, for no time at all, and for one
/// that says it stopped before it started, which lived at its start alone. A second sign of each says it as the first did.
@Test func theFirstLifeAfterATimeIsWhatEachProcessSays() async throws {
  let longAgo: Int64 = 1000 * 8766 * 60 * aMinute
  // the starts are spread over 200 s from noon on, and over as long round the start of 1970
  let from1970 = Timestamp(rawValue: -100_000_000)
  try await withStore { store, _ in
    let (api, lives, others) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api").id
      let other = try tx.ensureService(project: project, name: "other").id
      var lives: [(from: Timestamp, to: Timestamp)] = []
      var notAsked: [Timestamp] = []
      for number in 0..<720 {
        let longest: Int64 =
          switch number % 24 {
          case 0..<12: (0..<number % 24).reduce(1) { length, _ in length * 10 }
          case let kind: 1 << (kind * 2 - 20)
          }
        // in no order of theirs
        let around = number % 5 == 4 ? from1970 : noon
        let start = around.adding(
          Int64(number) * 7_919_317 % 200_000_000 - (number % 60 == 30 ? longAgo : 0))
        let end = start.adding(number % 60 == 30 ? longAgo : longest + Int64(number / 24 % 5 - 2))
        // one that stopped gave a sign after it, which is none of its life
        let hasStopped = number / 60 % 2 == 1
        let (isOfAnother, isOfADebugBuild) = (number % 7 == 5, number % 7 == 6)
        let service = isOfAnother ? other : api
        let release = try tx.ensureRelease(service: service, version: "c1", build: "", at: noon)
        let last = hasStopped ? end.adding(50) : end
        for sign in [min(last, start.adding(3)), last] {
          try tx.sawInstance(
            "\(number)", host: "web", of: service, release: release, startedAt: start,
            stoppedAt: hasStopped && sign == last ? end : nil, counts: !isOfADebugBuild, at: sign)
        }
        if isOfAnother || isOfADebugBuild {
          notAsked += [start, end]
        } else {
          lives.append((start, max(start, end)))
        }
      }
      return (api, lives, notAsked)
    }
    // some lived for no time
    let isOneOfNoTime = lives.contains { $0.from == $0.to }
    try #require(isOneOfNoTime)
    let ends = lives.flatMap { [$0.from, $0.to] } + others
    let times =
      ends.flatMap { [$0.adding(-1), $0, $0.adding(1)] } + [Timestamp(rawValue: 0)]
    let read = try await store.read { tx in
      try times.map { try tx.firstLife(of: api, after: $0) }
    }
    let said = times.map { time in
      lives.filter { $0.to > time }.map { max($0.from, time) }.min()
    }
    // after the last one that lived there is none
    try #require(said.contains(nil))
    #expect(read == said)
  }
}
