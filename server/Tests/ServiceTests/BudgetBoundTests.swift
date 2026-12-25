import Domain
import Testing

@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_728_000_000_000_000)
private let shop = ProjectID(rawValue: 1)

private func change(
  rate: SamplingRate? = nil, budgets: [OperationBudget] = [], takingAway: [String] = []
) -> SettingsChange {
  SettingsChange(rate: rate, threshold: nil, budgets: budgets, budgetsTakenAway: takingAway)
}

/// A service that a database holds with more budgets than one may have is answered with them all; each set that leaves it
/// too many is refused, whatever it sets, and the one that takes away as many as are too many is taken.
@Test func aServiceHeldWithTooManyBudgetsIsReadAsItIsAndSetWithinTheBound() async throws {
  try await withService { service, _, _ in
    let budgets = (0..<maxOperationNames + 3).map {
      OperationBudget(operation: "operation \($0)", milliseconds: 1)
    }
    let slug = try await service.store.write { tx in
      let android = try tx.ensureService(project: shop, name: "android")
      var settings = android.settings
      settings.budgets = budgets
      try tx.setSettings(settings, of: android.id)
      let made = try tx.read.projects().first { $0.id == shop }
      return try #require(made).slug
    }
    func held() async throws -> ServiceSettings? {
      try await service.services(slug: slug).first?.settings
    }

    let changes = [
      (change(rate: SamplingRate(rawValue: 0.5)), budgets.count),
      (change(takingAway: ["operation 0", "operation 1"]), budgets.count - 2),
      (change(budgets: [budgets[5]], takingAway: ["operation 0"]), budgets.count - 1),
    ]
    for (change, left) in changes {
      let refusal = await #expect(throws: AdminRefusal.self) {
        try await service.setService("android", of: slug, changing: change, now: now)
      }
      guard case .tooManyBudgets(slug, "android", count: left, let bytes)? = refusal else {
        Issue.record("\(String(describing: refusal))")
        continue
      }
      #expect(bytes <= maxBudgetsJSONBytes)
      #expect(try await held()?.budgets == budgets)
      #expect(try await held()?.rate == .whole)
    }
    let set = try await service.setService(
      "android", of: slug,
      changing: change(takingAway: ["operation 0", "operation 1", "operation 2"]), now: now)
    #expect(set.budgets.count == maxOperationNames)
    #expect(try await held() == set)
  }
}
