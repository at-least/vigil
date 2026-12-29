import Domain
import Foundation
import Ingest
import Testing
import VigilWire

@testable import Service
@testable import Store

private let shop = ProjectID(rawValue: 1)
private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let hour: Int64 = 3_600_000_000

/// The first that each of these databases has, and the only one.
private let theOnlyRelease = ReleaseID(rawValue: 1)

/// Three installs of an app.
let installs = (1...3).map { "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e0\($0)" }

/// One after the other, an hour apart, launches of version `2` by an install each, and its registration.
private enum Came {
  case launch(Int, API.Environment = .production)
  case registration
}

/// What `came` leaves: when the release went live, by the hour, and how many installs stay.
private func after(_ came: [Came]) async throws -> (liveAt: Int64?, installs: Int) {
  try await withService { service, app, _ in
    for (hours, one) in came.enumerated() {
      let at = now.adding(Int64(hours) * hour)
      switch one {
      case .launch(let install, let environment):
        _ = try await service.store(
          try appBatch(
            [], environment: environment, launchStart: true, from: installs[install], at: at),
          of: shop, at: at)
      case .registration:
        _ = try await service.register(
          slug: "shop", service: "android", version: "2", build: "1",
          commits: String(repeating: "a", count: 40), now: at)
      }
    }
    let liveAt = try await service.store.read { tx -> Timestamp? in
      try tx.liveSince(theOnlyRelease)
    }
    return (
      liveAt.map { ($0.rawValue - now.rawValue) / hour },
      try await service.store.countedRows(of: "first_installs")
    )
  }
}

/// Neither a stranger's installs, who cannot register, nor the device of whoever builds the app makes a release live; and the
/// installs are kept no longer than they are asked for, three at the most.
@Test func aReleaseOfAnAppIsLiveOnceItIsRegisteredAndThreeInstallsLaunchedIt() async throws {
  let launches: [Came] = [.launch(0), .launch(1), .launch(2)]
  for (came, liveAt, kept) in [
    ([.registration] + launches, 3, 0),
    (launches + [.registration], 3, 0),
    ([.registration, .launch(0), .launch(1)], nil, 2),
    ([.registration, .launch(0), .launch(0), .launch(0), .launch(0)], nil, 1),
    (launches, nil, 3),
    ([.registration] + (0..<3).map { .launch($0, .debug) }, nil, 0),
    ([.registration, .launch(0), .launch(1), .launch(2, .debug)], nil, 2),
    // the time stays the first
    ([.registration] + launches + launches + [.registration], 3, 0),
  ] as [([Came], Int64?, Int)] {
    let (found, installs) = try await after(came)
    #expect(found == liveAt, "\(came)")
    #expect(installs == kept, "\(came)")
  }
}

/// A server's process is started by whoever holds its key, so its release needs neither.
@Test func aReleaseOfAServerIsLiveAsItIsNamed() async throws {
  try await withService { service, _, server in
    _ = try await service.store(try serverBatch([], at: now), of: shop, at: now)
    let later = now.adding(hour)
    _ = try await service.store(try serverBatch([], at: later), of: shop, at: later)
    let live = try await service.store.read { tx in
      try tx.liveSince(theOnlyRelease)
    }
    #expect(live == now)
  }
}

/// A registration takes `commitsOfARelease` commits, each counted once however often it is written, and refuses one more.
@Test func aRegistrationTakesAsManyCommitsAsAReleaseHasEachOnce() async throws {
  try await withService { service, _, _ in
    func register(_ numbers: some Sequence<Int>) async throws -> Int {
      let lines = numbers.map { String(repeating: "a", count: 36) + String(1_000 + $0) }
      return try await service.register(
        slug: "shop", service: "shop-api", version: "c1", build: "",
        commits: lines.joined(separator: "\n"), now: now)
    }
    let twice = try await register([1, 2, 1, 1, 2])
    #expect(twice == 2)
    let most = try await register(Array(1...commitsOfARelease) + [1, 1])
    #expect(most == commitsOfARelease)
    await #expect(throws: RegistrationRefusal.tooManyCommits) {
      try await register(1...(commitsOfARelease + 1))
    }
  }
}
