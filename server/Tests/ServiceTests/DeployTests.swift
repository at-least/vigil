import AgentAnswers
import Domain
import Ingest
import Testing
import Verify
import VigilWire

@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let minute: Int64 = 60_000_000
private let shop = ProjectID(rawValue: 1)

/// The settings calls of `installs` for a release of the app, which anyone who has a copy of the app can make: answers the
/// deploy one of them made.
private func call(
  _ service: Service, _ installs: [Int], version: String, at time: Timestamp = now
) async throws -> DeployID? {
  var made: DeployID?
  for install in installs {
    let id = "00000000-0000-4000-8000-00000000000\(install)"
    let (_, deploy) = try await service.recordInstall(
      answeringSettingsFor: plan(
        API.GetSettings.Input(
          installID: id, version: version, build: "1", environment: .production,
          platform: .ios(API.IOSBuild(executableUUID: id, appBinaries: [])))), project: shop,
      now: time)
    made = deploy ?? made
  }
  return made
}

private func register(
  _ service: Service, version: String, commits: [Character], at time: Timestamp = now
) async throws -> DeployID? {
  try await service.register(
    slug: "shop", service: "ios", version: version, build: "1",
    commits: commits.map { String(repeating: $0, count: 40) }.joined(separator: "\n"), now: time
  ).deploy
}

private let made = Array(1...4)

@Test func madeUpSettingsCallsMakeNoDeploy() async throws {
  try await withService { service, _, _ async throws in
    #expect(try await call(service, made, version: "9.9") == nil)
    #expect(try await service.store.storedRows("deploys", ["id"]).isEmpty)
  }
}

@Test func aRegisteredReleaseIsADeployAtTheInstallItLackedAndNotBefore() async throws {
  try await withService { service, _, _ async throws in
    #expect(try await register(service, version: "1", commits: ["a"]) == nil)
    let few = Array(made.prefix(liveInstalls - 1))
    #expect(try await call(service, few + few, version: "1") == nil)
    #expect(try await service.store.storedRows("deploys", ["id"]).isEmpty)
    #expect(
      try await call(service, [made[liveInstalls - 1]], version: "1") == DeployID(rawValue: 1))
    // and once alone, whoever runs it or registers it after
    #expect(try await call(service, [5], version: "1") == nil)
    #expect(try await register(service, version: "1", commits: ["a"]) == nil)
  }
}

@Test func aReleaseRegisteredAfterItsInstallsRanItIsADeployFromThenOn() async throws {
  try await withService { service, _, _ async throws in
    #expect(try await call(service, made, version: "1") == nil)
    let later = now.adding(90 * minute)
    #expect(
      try await register(service, version: "1", commits: ["a"], at: later) == DeployID(rawValue: 1))
    let due = try await service.store.read { tx in
      try [minute, 60 * minute].map {
        try tx.dueDeploy(DeployID(rawValue: 1)).watched.windowMinutes(at: later.adding($0)).after
      }
    }
    #expect(due == [later.minute...later.minute + 1, later.minute...later.minute + 60])
    let next = try await service.store.read { tx in
      try [-1, 0].map { try tx.dueDeploys(now: later.adding(60 * minute + $0), limit: 1).count }
    }
    #expect(next == [0, 1])
  }
}

/// A made-up version between two real ones is none, so the second is compared with the first, and its commits are known.
@Test func theDeployBeforeARealOneIsNeverAReleaseThatWasNotRegistered() async throws {
  try await withService { service, _, _ async throws in
    _ = try await register(service, version: "1", commits: ["a"])
    _ = try await call(service, made, version: "1")
    #expect(try await call(service, made, version: "9.9") == nil)
    _ = try await register(service, version: "2", commits: ["b", "a"])
    #expect(try await call(service, made, version: "2") == DeployID(rawValue: 2))
    let rows = try await service.store.storedRows(
      "deploys", ["release_id", "previous_id", "range"])
    let previous = rows.map { $0[1] }
    #expect(previous == ["NULL", "INTEGER 1"])
    #expect(
      rows.last?.last
        == #"TEXT {"known":{"commits":["\#(String(repeating: "b", count: 40))"]}}"#)
  }
}

/// A release may reach its users long after a tester ran it: what replaces one is a deploy made since it was live, and not a
/// release met since.
@Test func aReleaseThatShipsAfterADeployMetLaterIsStillNamedUnregistered() async throws {
  try await withService { service, app, _ async throws in
    _ = try await service.store.write { tx in
      try tx.insertBatch(project: shop, service: app, batchID: "a", at: now)
    }
    // a tester's install of 3 comes before the hotfix is built
    _ = try await call(service, [1], version: "3")
    _ = try await register(service, version: "2.1", commits: ["a"])
    #expect(try await call(service, made, version: "2.1") != nil)
    let shipped = now.adding(minute)
    _ = try await call(service, made, version: "3", at: shipped)
    let status = statusText(try await service.status(slug: "shop", now: shipped), of: "shop")
    #expect(status.contains(#"unregistered shop ios "3 (1)" "#), "\(status)")
  }
}

/// The line has the command, and goes once a release is deployed since: registered then, the old one would
/// be the newest deploy.
@Test func theStatusNamesTheReleasesThatRunUnregisteredUntilALaterOneIsADeploy() async throws {
  try await withService { service, app, _ async throws in
    // one that never sent has a line of its own
    _ = try await service.store.write { tx in
      try tx.insertBatch(project: shop, service: app, batchID: "a", at: now)
    }
    func line() async throws -> String? {
      statusText(try await service.status(slug: "shop", now: now), of: "shop")
        .split(separator: "\n").first { $0.hasPrefix("unregistered ") }.map(String.init)
    }
    _ = try await call(service, Array(made.prefix(liveInstalls - 1)), version: "1")
    #expect(try await line() == nil)
    _ = try await call(service, made, version: "1")
    _ = try await call(service, made, version: "9.9")
    let said = try #require(try await line())
    #expect(
      said.hasPrefix(
        #"unregistered shop ios "9.9 (1)","1 (1)" 2 releases since the app's newest deploy, "#),
      "\(said)")
    #expect(
      said.contains(
        "git log --format=%H -n 1000 <the commit its build was made from> posted to "
          + "/api/v1/releases?project=shop&service=ios"),
      "\(said)")
    _ = try await register(service, version: "2", commits: ["b", "a"])
    #expect(try await line() == said)
    // a deploy of the instant the two were live may have come first, so they are still named
    let first = made.prefix(liveInstalls - 1)
    _ = try await call(service, Array(first), version: "2")
    _ = try await register(service, version: "2.1", commits: ["c", "b", "a"])
    #expect(try await call(service, made, version: "2.1") != nil)
    #expect(try await line() == said)
    #expect(try await call(service, made, version: "2", at: now.adding(1)) != nil)
    #expect(try await line() == nil)
  }
}
