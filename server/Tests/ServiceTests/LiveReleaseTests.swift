import Domain
import Foundation
import Ingest
import OneSQLite
import Testing
import VigilWire

@testable import Service
@testable import Store

private let shop = ProjectID(rawValue: 1)
private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let hour: Int64 = 3_600_000_000

/// Three installs of an app.
let installs = (1...3).map { "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e0\($0)" }

extension ReadTx {
  fileprivate func onlyRelease(of service: ServiceID) throws -> ReleaseID {
    let releases: [Int64] = try db.values(
      "SELECT id FROM releases WHERE service_id = \(service.rawValue)")
    #expect(releases.count == 1)
    return ReleaseID(rawValue: try #require(releases.first))
  }
}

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
      let android = try #require(try tx.service(project: shop, name: "android"))
      return try tx.liveSince(try tx.onlyRelease(of: android.id))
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
      try tx.liveSince(try tx.onlyRelease(of: server))
    }
    #expect(live == now)
  }
}
