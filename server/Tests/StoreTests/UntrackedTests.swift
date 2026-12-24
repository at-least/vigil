import Domain
import OneSQLite
import Testing

@testable import Store

private let release = ReleaseID(rawValue: 1)

private func candidates(_ store: Store, mostOpen: Int = 3) async throws -> UntrackedCandidates {
  try await store.read { tx in
    try tx.untrackedCandidates(
      of: project, from: now.adding(-3_600_000_000), to: now, mostOpen: mostOpen)
  }
}

/// `groups` groups of the release in the hour before `now`, the later the more events, every other one of logged errors.
private func fill(_ tx: borrowing WriteTx, groups: Int) throws {
  _ = try tx.insertProject(slug: "a")
  _ = try tx.ensureService(project: project, name: "ios")
  _ = try tx.release(service: service, version: "1", build: "1", debugIDs: [])
  try tx.db.execute(
    """
    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(groups))
    INSERT INTO groups (service_id, fingerprint, title, outcome, first_release_id)
    SELECT 1, i, 't', iif(i % 2, 'crash', 'loggedError'), 1 FROM n
    """)
  try tx.db.execute(
    "INSERT INTO error_minutes SELECT id, 1, \(now.minute - 1), id FROM groups")
  try tx.db.execute("INSERT INTO group_releases SELECT id, 1, id FROM groups")
  try tx.db.execute("INSERT INTO group_installs SELECT id, \(now.hour), 1, 'i' FROM groups")
}

/// Puts in `table`'s place a view of it that fails the statement which reads `column` in a row of another group than
/// `groups`.
private func refuse(
  _ table: String, _ columns: String, reading column: String, butOf groups: [GroupID],
  in store: Store
) async throws {
  let kept = "\(table)_kept"
  let ids = groups.map { "\($0.rawValue)" }.joined(separator: ", ")
  try await store.write { tx in
    try tx.db.execute(
      """
      ALTER TABLE \(identifier: table) RENAME TO \(identifier: kept)
      """)
    try tx.db.execute(
      """
      CREATE VIEW \(identifier: table) AS SELECT \(sql: SQL(trusted: columns)),
      CASE WHEN group_id IN (\(sql: SQL(trusted: ids))) THEN \(identifier: column)
      ELSE json('another group is read') END AS \(identifier: column) FROM \(identifier: kept)
      """)
  }
}

/// An app's key is enough to make any number of groups. The daily pass adds up the week's beside the writer; what it reads
/// of installs, and all it reads while every other write waits, is of the groups it opens.
@Test func theDailyPassReadsOfAHundredThousandGroupsThoseItOpensAlone() async throws {
  try await withStore { store, _ in
    let count = 100_000
    try await store.write { tx in try fill(tx, groups: count) }
    let expected = [count - 1, count - 3, count - 5].map { GroupID(rawValue: Int64($0)) }
    try await refuse(
      "group_installs", "group_id, hour, release_id", reading: "instance", butOf: expected,
      in: store)
    let found = try await candidates(store)
    #expect(found.groups == expected)
    #expect(found.operations.isEmpty)
    try await refuse(
      "error_minutes", "group_id, release_id, minute", reading: "count", butOf: expected, in: store)
    await #expect(throws: (any Error).self, "the view refuses the read of every group") {
      try await candidates(store)
    }
    let opened = try await store.write { tx in
      try tx.openUntracked(found, mostOpen: 3, by: "vigil").map(\.subject)
    }
    let subjects = expected.map {
      Untracked.Subject.group($0, installs: GroupInstalls(installs: 1, isAtLeast: false))
    }
    #expect(opened == subjects)
    // its places are taken, so none of the week is read
    #expect(try await candidates(store).isEmpty)
  }
}

/// What came between the read and the write: a finding of one of the groups, and one more open than was read.
@Test func aCandidateIsLookedAtAgainAsItIsOpened() async throws {
  try await withStore { store, _ in
    try await store.write { tx in try fill(tx, groups: 9) }
    let found = try await candidates(store)
    #expect(found.groups.map(\.rawValue) == [9, 7, 5])
    let opened = try await store.write { tx in
      func open(_ group: Int64) throws {
        _ = try tx.openUntracked(
          project: project,
          Untracked(
            subject: .group(
              GroupID(rawValue: group), installs: GroupInstalls(installs: 1, isAtLeast: false)),
            events: 1, exposure: .whole(1), from: now, to: now), by: "vigil", at: now)
      }
      try open(9)
      try open(2)
      return try tx.openUntracked(found, mostOpen: 3, by: "vigil").map(\.subject)
    }
    #expect(
      opened == [
        .group(GroupID(rawValue: 7), installs: GroupInstalls(installs: 1, isAtLeast: false))
      ])
  }
}
