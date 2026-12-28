import Blobs
import Domain
import Foundation
import Testing
import VigilHarness

@testable import Service
@testable import Store

private let noon = morning.adding(12 * anHour)

/// What stops a look after its first transactions.
private enum Stops: CaseIterable {
  case theDatabaseFails, aStop, theDatabaseIsLost
}

/// A look that is stopped tells of what it had written, as no later one does, and writes nothing more.
@Test(arguments: Stops.allCases)
private func aLookThatIsStoppedTellsOfWhatItWrote(_ stops: Stops) async throws {
  try await withService(losesItsFiles: true) { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    // a page of the processes, and then one
    for number in 0..<101 {
      try await service.take(
        ShopProcess(instance: "i\(number)", host: "web-\(number)").sent(), at: noon)
    }
    let now = try await service.lookFor(minutes: 20, after: noon)
    let root = service.blobs.root
    let lever = root.appending(path: "database-fails")
    let path = root.appending(path: "vigil.db").path
    let serve = Service(
      store: try await Store(path: path, failingWhileFileAt: lever.path), blobs: service.blobs)
    let look = Task {
      try await serve.lookEachHour(now: now) {
        switch stops {
        case .theDatabaseFails: try? Data("writes".utf8).write(to: lever)
        case .aStop: unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
        case .theDatabaseIsLost:
          try? FileManager.default.moveItem(atPath: path, toPath: path + ".away")
        }
      }
    }
    let stopped = await #expect(throws: StoppedLook.self) { try await look.value }
    #expect(stopped?.came.problems.count == 100)
    #expect(stopped?.came.transactions == 1)
    switch stops {
    case .theDatabaseFails: #expect(!(stopped?.error is DatabaseLost))
    case .aStop: #expect(stopped?.error is CancellationError)
    case .theDatabaseIsLost: #expect(stopped?.error is DatabaseLost)
    }
    await serve.store.closeGivingUpLostFiles()
  }
}

/// That the door refused a server is known to no table until a look has stored it, so a look that could not leaves it to the next.
@Test func whatTheDoorRefusedIsStoredByTheNextLookWhereOneFails() async throws {
  try await withService { service, _, _ in
    try await service.lookFor(minutes: 1, after: noon.adding(-2 * aMinute))
    let lever = service.blobs.root.appending(path: "database-fails")
    let path = service.blobs.root.appending(path: "vigil.db").path
    let serve = Service(
      store: try await Store(path: path, failingWhileFileAt: lever.path), blobs: service.blobs)
    await serve.refusedAServer(of: "shop", at: noon)
    try Data("writes".utf8).write(to: lever)
    await #expect(throws: StoppedLook.self) {
      try await serve.lookEachMinute(now: noon, isTheFirst: false, wentOn: {})
    }
    try FileManager.default.removeItem(at: lever)
    let next = try await serve.lookEachMinute(
      now: noon.adding(aMinute), isTheFirst: false, wentOn: {})
    #expect(
      next.absences == [ServersNotHeard(project: "shop", time: Absence(from: noon, to: noon))])
    try await serve.store.close()
  }
}
