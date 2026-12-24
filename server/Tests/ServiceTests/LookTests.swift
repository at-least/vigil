import Blobs
import Domain
import Foundation
import Testing
import VigilHarness

@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let hour: Int64 = 3_600_000_000

/// The watchdog is fed after a pass, so what many deploys due at once cost is spread over the ticks.
@Test func onePassLooksAtTheLongestDueDeploysAndTheNextPassAtTheRest() async throws {
  try await withService { service, _, _ in
    let deploys = looksPerPass + 2
    try await service.store.write { tx in
      _ = try tx.insertProject(slug: "shop")
      // the later a deploy was made here, the longer its look is due
      for index in 0..<deploys {
        let app = try tx.ensureService(project: shop, name: "app\(index)").id
        let release = try tx.release(service: app, version: "1", build: "", debugIDs: [])
        _ = try tx.makeDeploy(of: release, at: now.adding(-Int64(index) * 60_000_000))
      }
    }
    var passes: [[Int64]] = []
    for _ in 1...3 {
      var looked: [Int64] = []
      try await service.verifyDue(now: now.adding(hour)) { outcome in
        guard case .looked(let one) = outcome else {
          Issue.record("a look failed: \(outcome)")
          return
        }
        looked.append(one.deploy.rawValue)
      }
      passes.append(looked)
    }
    let longestDueFirst = (1...Int64(deploys)).reversed()
    #expect(
      passes == [
        Array(longestDueFirst.prefix(looksPerPass)), Array(longestDueFirst.dropFirst(looksPerPass)),
        [],
      ])
  }
}
