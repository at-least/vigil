import Domain
import Foundation
import Testing

@testable import Service
@testable import Store

private func text(_ made: MadeWhile, from start: Timestamp) -> String {
  func when(_ time: Timestamp) -> String {
    let minutes = (time.rawValue - start.rawValue) / aMinute
    return "day \(minutes / 1_440) \(minutes % 1_440 / 60):\(minutes % 60)"
  }
  let slowest = made.hourly.max() ?? .zero
  return
    "\(made.runs) runs, \(made.asked) asked, hourly \(slowest) longest \(made.longestTransaction); opened "
    + made.opened.map { "\(when($0.at)) \($0.told)" }.joined(separator: "; ") + " | changed "
    + made.changed.map { "\(when($0.at)) \($0.what)" }.joined(separator: "; ")
}

private let months = ProcessInfo.processInfo.environment["VIGIL_MADE_MONTHS"].flatMap(Int.init)

@Test(.enabled(if: months != nil), arguments: 0..<(months ?? 0))
func aMonthWithNothingWrong(seed: Int) async throws {
  try await withService { service, _, _ in
    var shop = MadeShop(seed: UInt64(seed), from: morning)
    let began = ContinuousClock.now
    let made = try await service.go(on: &shop, until: morning.adding(30 * aDay), each: { asUsual(&$0) })
    print("MEASURED month", seed, ContinuousClock.now - began, text(made, from: morning))
  }
}

private let days = ProcessInfo.processInfo.environment["VIGIL_MADE_FAULTS"].flatMap(Int.init)

@Test(.enabled(if: days != nil), arguments: ShopFault.allCases)
func aFault(_ fault: ShopFault) async throws {
  try await withService { service, _, _ in
    var shop = MadeShop(seed: 1, from: morning)
    let start = morning.adding(Int64(days ?? 0) * aDay + 10 * anHour)
    let before = try await service.go(on: &shop, until: start, each: { asUsual(&$0) })
    switch fault {
    case .theAppCrashes: shop.releaseTheApp()
    case .theServerFallsSilent, .aProcessIsKilled: break
    default: shop.deploy()
    }
    shop.fault = fault
    if fault == .oneCallerTriesOn { shop.tryOn(54) }
    let made = try await service.go(on: &shop, until: start.adding(3 * aDay))
    print("MEASURED fault", fault, "before:", before.opened.count, text(made, from: start))
  }
}
