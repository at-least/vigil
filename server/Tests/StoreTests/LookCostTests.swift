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
      _ = try tx.beginMinute(at: noon, isTheFirst: true, refused: nil)
      return (
        api, release,
        try ["", "b"].map {
          try tx.runEnd(of: coupon, part: $0, outcome: .refused, word: "expired")
        }
      )
    }
    try await store.write { tx in
      for number in 0..<refusals {
        var one = run(of: ends[number % 2], at: noon.adding(Int64(number)))
        one.spanID = Data((0..<8).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) })
        _ = try tx.insertRun(one, of: api, release: release, instance: "i")
      }
      for number in 0..<refusals {
        var one = run(of: ends[number % 2], at: noon)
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
      _ = try tx.beginMinute(at: noon, isTheFirst: true, refused: nil)
      // each in the one trace of `run(of:at:)`
      for number in 0..<runsAPage + 1 {
        _ = try tx.insertRun(
          run(of: api.end, at: noon.adding(Int64(number))), of: api.service, release: api.release,
          instance: "i")
      }
      let trace = String(repeating: "07", count: 16)
      for sender in [app, other, api] {
        let warn = try #require(
          try tx.group(
            fingerprint: "w", title: "w", outcome: .loggedError, isAWarning: true,
            release: sender.release,
            on: ArrivalDay(service: sender.service, sender: .server, at: noon)))
        for number in 0..<others {
          var one = run(of: sender.end, at: noon)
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
          var one = run(of: refused, at: time.adding(Int64(number)))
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
