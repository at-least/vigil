import Domain
import OneSQLite
import Testing

@testable import Store

private let release = ReleaseID(rawValue: 1)

private func weeks(_ store: Store) async throws -> [Untracked] {
  try await store.read { tx in
    try tx.untracked(of: project, from: now.adding(-3_600_000_000), to: now, mostOpen: 3)
  }
}

/// A week as `fill` makes the group's: as many events as its id says, of one install, and the service's ten sessions.
private func week(of group: Int64) -> Untracked {
  Untracked(
    subject: .group(
      GroupID(rawValue: group), installs: GroupInstalls(installs: 1, isAtLeast: false)),
    events: Int(group), exposure: .whole(10), from: now.adding(-3_600_000_000), to: now)
}

/// `groups` groups of the release in the hour before `now`, the later the more events, every other one of logged errors.
private func fill(_ tx: borrowing WriteTx, groups: Int) throws {
  _ = try tx.insertProject(slug: "a")
  _ = try tx.ensureService(project: project, name: "ios")
  _ = try tx.ensureRelease(service: service, version: "1", build: "1", at: now)
  try tx.db.execute(
    ofATest(
      """
      WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(groups))
      INSERT INTO groups (service_id, fingerprint, title, outcome, first_release_id, made_at, seen_day)
      SELECT 1, i, 't', iif(i % 2, 'crash', 'loggedError'), 1, 1, 1 FROM n
      """))
  try tx.db.execute(
    ofATest(
      "INSERT INTO error_minutes SELECT id, 1, \(now.minute - 1), id FROM groups"))
  try tx.db.execute(ofATest("INSERT INTO group_releases SELECT id, 1, id FROM groups"))
  try tx.db.execute(
    ofATest("INSERT INTO group_installs SELECT id, \(now.hour), 1, 'i' FROM groups"))
  try tx.db.execute(
    ofATest(
      """
      INSERT INTO exposure_minutes (service_id, release_id, minute, units_sampled, units_estimated,
      crashed_sampled, crashed_estimated) VALUES (1, 1, \(now.minute - 1), 10, 10, 0, 0)
      """))
}

/// Puts in `table`'s place a view of it that fails the statement which reads `column`, but in a row that `allowed` holds
/// of.
private func refuse(
  _ table: String, _ columns: String, reading column: String, but allowed: String = "FALSE",
  in store: Store
) async throws {
  let kept = "\(table)_kept"
  try await store.write { tx in
    try tx.db.execute(
      ofATest(
        """
        ALTER TABLE \(identifier: table) RENAME TO \(identifier: kept)
        """))
    try tx.db.execute(
      ofATest(
        """
        CREATE VIEW \(identifier: table) AS SELECT \(sql: SQL(trusted: columns)),
        CASE WHEN \(sql: SQL(trusted: allowed)) THEN \(identifier: column)
        ELSE json('this is not to be read') END AS \(identifier: column) FROM \(identifier: kept)
        """))
  }
}

/// An app's key is enough to make any number of groups, of releases and of minutes. The daily pass adds up the week's
/// groups beside the writer, and of the installs reads those of the groups it is to open; in the write, while every other
/// waits, it reads no count of a group's week.
@Test func theDailyPassReadsOfAHundredThousandGroupsThoseItOpensAlone() async throws {
  try await withStore { store, _ in
    let count: Int64 = 100_000
    try await store.write { tx in
      try fill(tx, groups: Int(count))
      // a later release's deploy, so the write asks what it is to judge
      let next = try tx.ensureRelease(service: service, version: "2", build: "2", at: now)
      _ = try tx.insertDeploy(
        of: release, at: now, range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      _ = try tx.insertDeploy(
        of: next, at: now, range: .unknown(reason: .notRegistered),
        verification: .made(firstLookAt: now))
    }
    let expected = [count - 1, count - 3, count - 5]
    let ids = expected.map(String.init).joined(separator: ", ")
    try await refuse(
      "group_installs", "group_id, hour, release_id", reading: "instance",
      but: "group_id IN (\(ids))", in: store)
    let found = try await weeks(store)
    #expect(found == expected.map(week))
    try await refuse(
      "exposure_minutes",
      "service_id, release_id, minute, crashed_sampled, crashed_estimated, "
        + "units_estimated", reading: "units_sampled", in: store)
    await #expect(throws: (any Error).self, "the view refuses the read of a service's week") {
      try await weeks(store)
    }
    try await refuse(
      "error_minutes", "group_id, release_id, minute", reading: "count", in: store)
    let opened = try await store.write { tx in
      try tx.openUntracked(found, of: project, mostOpen: 3, by: "vigil").map(\.subject)
    }
    #expect(opened == found.map(\.subject))
    // its places are taken, so none of the week is read
    #expect(try await weeks(store).isEmpty)
  }
}

/// What came between the read and the write: a finding of one of the groups, and one more open than was read. A week that
/// falls out leaves its place to the next of those that were read, and else to the next day's pass.
@Test func aCandidateIsLookedAtAgainAsItIsOpened() async throws {
  try await withStore { store, _ in
    try await store.write { tx in try fill(tx, groups: 9) }
    let found = try await weeks(store)
    #expect(found == [9, 7, 5].map(week))
    let opened = try await store.write { tx in
      for group in [Int64(9), 2] {
        _ = try tx.openUntracked(project: project, week(of: group), by: "vigil", at: now)
      }
      return try tx.openUntracked(found, of: project, mostOpen: 3, by: "vigil").map(\.subject)
    }
    #expect(opened == [week(of: 7).subject])
  }
}

/// A group of a watching deploy's release is its next look's to open, and an operation's finding refers to its project.
@Test func aCandidateThatADeployIsToJudgeOrThatIsGoneIsNotOpened() async throws {
  try await withStore { store, _ in
    let pay = Untracked(
      subject: .operation(service: service, name: "pay"), events: 1, exposure: .whole(1), from: now,
      to: now)
    try await store.write { tx in try fill(tx, groups: 1) }
    let found = try await weeks(store)
    #expect(found == [week(of: 1)])
    let (watched, left) = try await store.write { tx in
      let first = try tx.ensureRelease(service: service, version: "0", build: "0", at: now)
      _ = try tx.insertDeploy(
        of: first, at: now.adding(-3_600_000_000), range: .unknown(reason: .baseline),
        verification: .made(firstLookAt: now))
      _ = try tx.insertDeploy(
        of: release, at: now.adding(-3_600_000_000), range: .unknown(reason: .notRegistered),
        verification: .made(firstLookAt: now))
      let watched = try tx.openUntracked(found, of: project, mostOpen: 3, by: "vigil").count
      try tx.deleteProject(project)
      let left = try tx.openUntracked(found + [pay], of: project, mostOpen: 3, by: "vigil").count
      return (watched, left)
    }
    #expect(watched == 0)
    #expect(left == 0)
  }
}
