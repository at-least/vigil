import Domain
import Foundation
import OneSQLite
import OneSQLiteTesting
import Testing
import VigilHarness

@testable import Store

private let anHour: Int64 = 3_600_000_000
private let noon = Timestamp(rawValue: 1_765_454_400_000_000)

private func sha(_ number: Int) -> CommitSHA {
  let digits = String(number, radix: 16)
  return CommitSHA(rawValue: String(repeating: "0", count: 40 - digits.count) + digits)
}

/// A server with so many of each thing that is kept: releases, marked problems, absences, processes, runs, and hours of counts.
struct KeptShop {
  let store: Store
  let project: ProjectID
  let api: StoredService
  /// The last that is live, and holds no fix.
  let release: ReleaseID
  /// An open problem, that a mark or a dismissal is of.
  let open: ProblemID
  /// The commit of a fix that no release holds yet.
  let fix = sha(1)

  init(_ store: Store, keeping kept: Int) async throws {
    self.store = store
    let numbers = try storedJSON(Array(1...kept))
    (project, api, release, open) = try await store.write { tx in
      let project = try #require(try tx.insertProject(slug: "shop"))
      let api = try tx.ensureService(project: project, name: "api")
      let release = try tx.ensureRelease(
        service: api.id, version: "c1", build: "", at: noon.adding(-anHour))
      try tx.db.execute(
        """
        INSERT INTO releases (service_id, version, build, made_day, seen_day, live_at, registered_at, commits)
        SELECT \(api.id.rawValue), 'kept ' || value, '', \(noon.day), \(noon.day), \(noon.rawValue), \(noon.rawValue),
        json_array(printf('%040x', 1000000 + value)) FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO absences (project_id, from_at, to_at) SELECT CASE WHEN value % 2 THEN \(project.rawValue) END,
        \(noon.rawValue) - value * 60000000, \(noon.rawValue) - value * 60000000 + 1000 FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO instances (service_id, instance, host, release_id, started_at, last_at, stopped_at, counts)
        SELECT \(api.id.rawValue), 'kept ' || value, 'web-1', \(release.rawValue), \(noon.rawValue) - value * 60000000,
        \(noon.rawValue) - value * 60000000 + 1000, \(noon.rawValue) - value * 60000000 + 1000, 1 FROM json_each(\(numbers))
        """)
      let flow = try tx.runName("order", kind: .flow, of: api.id)
      let ok = try tx.runEnd(of: flow, part: "", outcome: .ok, word: "")
      try tx.db.execute(
        """
        INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, database_us, outside_us, calls, trace_id, span_id,
        before, caller, counts) SELECT \(api.id.rawValue), \(release.rawValue), \(ok.rawValue), 'kept 1',
        \(noon.rawValue) - value * 60000000, 5, 1, 1, '[]', zeroblob(16), zeroblob(8), '[]', 'device:1', 1 FROM json_each(\(numbers))
        """)
      var durations = RunDurations()
      durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
      try tx.db.execute(
        """
        INSERT INTO run_hours (end_id, release_id, hour, runs, durations) SELECT \(ok.rawValue), \(release.rawValue), \(noon.hour) - value, 1,
        \(try storedJSON(durations)) FROM json_each(\(numbers))
        """)
      func opened(_ host: String) throws -> ProblemID {
        let opened = try tx.found(
          .restarted(api.id, host: SentText(host)), by: .restarted, title: SentText(host), of: api,
          in: release, at: noon
        ) { .restarted(ProblemFacts.Restart(lastSign: noon, startedAt: noon)) }
        return try #require(opened?.problem)
      }
      for number in 1...kept {
        let problem = try opened("kept \(number)")
        let mark = try storedJSON(
          ProblemMark.fixed(.init(commit: sha(2_000_000 + number), at: noon)))
        try tx.db.execute(
          "UPDATE problems SET mark = \(mark), state = \(ProblemState.fixed.rawValue) WHERE id = \(problem.rawValue)"
        )
      }
      let marked = try opened("marked")
      try tx.markFixed(
        try #require(try tx.read.problem(marked)), by: sha(1), who: "claude", at: noon)
      return (project, api, release, try opened("open"))
    }
  }
}

/// A write of a look, a mark, a registration or a batch, which has the writer for as long as it takes.
struct CountedWrite: CustomTestStringConvertible, Sendable {
  let testDescription: String
  /// What is read beside the writer or stands before it, and then the write.
  let prepare: @Sendable (KeptShop) async throws -> @Sendable (WriteTx) throws -> Void

  init(
    _ name: String,
    _ prepare: @escaping @Sendable (KeptShop) async throws -> @Sendable (WriteTx) throws -> Void
  ) {
    testDescription = name
    self.prepare = prepare
  }

  /// The steps of SQLite's machine that it takes beside so many of each thing that is kept.
  fileprivate func steps(beside kept: Int) async throws -> Int {
    try await withFolder { folder in
      let path = folder.appending(path: "vigil.db").path
      try await Store.make(at: path)
      let store = try await Store(path: path)
      let shop = try await KeptShop(store, keeping: kept)
      let write = try await prepare(shop)
      let ran = try await statementsThatRan(on: store.database) { try await store.write(write) }
      try await store.close()
      return ran.reduce(0) { $0 + $1.steps }
    }
  }
}

private let writes: [CountedWrite] = [
  CountedWrite("a batch's of a release that nobody registered") { shop in
    { tx in
      let made = try tx.ensureRelease(
        service: shop.api.id, version: shop.fix.rawValue, build: "", at: noon)
      let fix =
        try tx.read.db.values(
          "SELECT release_id FROM problem_fix_releases WHERE release_id = \(made.rawValue)")
        as [Int64]
      try #require(fix.count == 1)
    }
  },
  CountedWrite("a registration") { shop in
    { tx in
      _ = try tx.register(
        service: shop.api.id, version: "c2", build: "", commits: [sha(2), shop.fix], at: noon)
    }
  },
  CountedWrite("a mark with a fix") { shop in
    { tx in
      let problem = try #require(try tx.read.problem(shop.open))
      try tx.markFixed(problem, by: sha(1_000_001), who: "claude", at: noon)
    }
  },
  CountedWrite("a dismissal") { shop in
    { tx in
      try tx.dismiss(shop.open, rate: Share(1, of: 2), reason: "r", who: "claude", at: noon)
    }
  },
]

/// What holds the writer touches the rows of the one thing that it writes, by their keys: beside four times as much of everything that is
/// kept it takes no step more. The few are more than `maxReleasesRead`, which is what a registration and a mark read of the releases.
@Test(arguments: writes)
private func aWriteCostsNoMoreBesideMoreThatIsKept(write: CountedWrite) async throws {
  async let few = write.steps(beside: maxReleasesRead + 50)
  async let many = write.steps(beside: 4 * (maxReleasesRead + 50))
  let steps = try await (few: few, many: many)
  print("\(write.testDescription): \(steps.few) steps beside few, \(steps.many) beside many")
  #expect(steps.many <= steps.few)
}
