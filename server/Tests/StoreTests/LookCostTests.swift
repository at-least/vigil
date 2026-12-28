import Domain
import Foundation
import OneSQLiteTesting
import Testing
import VigilHarness

@testable import Store

private let noon = Timestamp(rawValue: 1_765_454_400_000_000)
private let aMinute: Int64 = 60_000_000

/// The steps of SQLite's machine that the dearest page of the minute's look takes: each run of it is a refusal of one caller, who has all
/// the others beside it within the rule's time, in one trace of all, and none came before the page.
private func steps(ofAPageBeside refusals: Int) async throws -> Int {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let (release, end) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api").id
      let release = try tx.ensureRelease(service: api, version: "c1", build: "", at: noon)
      let coupon = try tx.runName("coupon", kind: .flow, of: api)
      try tx.setRule(
        FlowRule(
          faults: ["expired"], repeatedAfter: 5, longestSilenceSeconds: nil, followedBy: []),
        of: coupon, saidByAProcessFrom: noon, at: noon)
      _ = try tx.beginMinute(at: noon, isTheFirst: true, refused: nil)
      return (release, try tx.runEnd(of: coupon, part: "", outcome: .refused, word: "expired"))
    }
    try await store.write { tx in
      for number in 0..<refusals {
        var one = run(of: end, at: noon.adding(Int64(number)))
        one.spanID = Data((0..<8).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) })
        _ = try tx.insertRun(one, release: release, instance: "i")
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
