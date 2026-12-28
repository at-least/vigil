import Domain
import Foundation
import Testing

@testable import Service
@testable import Store

private let noon = morning.adding(12 * anHour)

/// A page of the minute's look holds the writer for as long as its runs ask of: here each of them is a refusal of one caller, who has as
/// many beside it as a rule looks at, in one trace of all. No other page asks more.
@Test func aPageOfOneCallersRefusalsIsAsShortAsABatch() async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    let ofABatch = 1_000
    var longestBatch = Duration.zero
    for batch in 0..<4 {
      let runs = (0..<ofABatch).map {
        ran(
          "coupon", .refused, "expired", at: noon.adding(Int64($0) * 1_000), trace: 1,
          span: batch * ofABatch + $0 + 2,
          inside: 1, caller: "browser:a")
      }
      let sent = ShopProcess().sent(runs, rules: [rule("coupon", faults: ["expired"])])
      let began = ContinuousClock.now
      try await service.take(sent, at: noon)
      longestBatch = max(longestBatch, ContinuousClock.now - began)
    }
    try await service.lookFor(minutes: 1, after: noon)
    let look = try await service.lookEachMinute(
      now: noon.adding(3 * aMinute), isTheFirst: false, wentOn: {})
    #expect(look.asked == 4 * ofABatch)
    #expect(try await service.told() == [Told(.failed, .repeated, of: "coupon")])
    // some ten times what it is, as other tests run beside this one
    #expect(look.longestTransaction < longestBatch * 10, "\(longestBatch)")
  }
}
