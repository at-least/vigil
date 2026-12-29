import Domain
import Foundation
import OneSQLite
import Testing
import VigilHarness

@testable import Store

private let noon = noonOfTheShop

extension KeptShop {
  /// The rest of what is kept, `kept` of each thing in each place that it can have towards what is judged, but none that is judged itself: runs of
  /// the awaited subjects, refused runs of the caller, hours, groups, reports, problems, silences and runs that are not awaited yet. What a service
  /// or a name can have no more of is at its bound, whatever `kept` is: names, parts and words, those of debug builds too.
  func keepBesideWhatIsJudged(_ kept: Int) async throws {
    try await store.write { tx in
      let numbers = try storedJSON(Array(1...kept))
      let service = api.id.rawValue
      let order = try tx.runName("order", kind: .flow, of: api.id)
      let receipt = try tx.runName("receipt", kind: .flow, of: api.id)
      let pay = try tx.runName("pay", kind: .flow, of: api.id)
      let sweep = try tx.runName("sweep", kind: .flow, of: api.id)
      _ = try tx.runEnd(of: sweep, part: "", outcome: .ok, word: "")
      let orderOK = try tx.runEnd(of: order, part: "", outcome: .ok, word: "")
      let followed = try tx.runEnd(of: receipt, part: "", outcome: .ok, word: "")
      let refused = try tx.runEnd(of: receipt, part: "", outcome: .refused, word: "full")
      let payRefused = try tx.runEnd(of: pay, part: "", outcome: .refused, word: "full")
      let payOK = try tx.runEnd(of: pay, part: "", outcome: .ok, word: "")
      let rule = FlowRule(
        faults: [], repeatedAfter: 5, longestSilenceSeconds: nil,
        followedBy: [FollowRule(word: nil, flow: "receipt", withinSeconds: 60)])
      for name in [order, pay] {
        try tx.setRule(rule, of: name, saidByAProcessFrom: noon, at: noon)
      }
      try keepNames(besides: 4, endsOf: receipt, in: tx)

      // each kind of run at each time: of `order:1`, that nothing followed since noon, of `order:2`, that much followed, and of a caller that is
      // refused often
      let before = noon.rawValue - 10 * anHour
      let atNoon = noon.rawValue
      let after = noon.rawValue + 10 * anHour
      let kinds: [SQL] = [
        "(\(followed.rawValue), \(before), 'order:1', NULL, 1)",
        "(\(orderOK.rawValue), \(atNoon), 'order:1', NULL, 1)",
        "(\(orderOK.rawValue), \(after), 'order:1', NULL, 1)",
        "(\(refused.rawValue), \(atNoon), 'order:1', NULL, 1)",
        "(\(refused.rawValue), \(after), 'order:1', NULL, 1)",
        "(\(followed.rawValue), \(atNoon), 'order:1', NULL, 0)",
        "(\(followed.rawValue), \(after), 'order:1', NULL, 0)",
        "(\(followed.rawValue), \(before), 'order:2', NULL, 1)",
        "(\(followed.rawValue), \(atNoon), 'order:2', NULL, 1)",
        "(\(followed.rawValue), \(after), 'order:2', NULL, 1)",
        "(\(payRefused.rawValue), \(before), NULL, 'often', 1)",
        "(\(payRefused.rawValue), \(atNoon), NULL, 'another', 1)",
        "(\(payRefused.rawValue), \(atNoon), NULL, 'often', 0)",
        "(\(payRefused.rawValue), \(after), NULL, 'often', 1)",
      ]
      try tx.db.execute(
        """
        WITH kinds (end_id, begins_at, subject, caller, counts) AS (VALUES \(sql: kinds.dropFirst().reduce(kinds[0]) { "\(sql: $0), \(sql: $1)" }))
        INSERT INTO runs (service_id, release_id, end_id, instance, at, duration_us, ok_duration_bucket, database_us, outside_us, calls, trace_id, span_id, before,
        subject, caller, counts) SELECT \(service), \(release.rawValue), end_id, 'kept 1', begins_at + value, 5,
        CASE WHEN end_id IN (\(orderOK.rawValue), \(followed.rawValue)) THEN \(durationBucket(of: 5)) END, 1, 1, '[]', zeroblob(16),
        zeroblob(8), '[]', subject, caller, counts FROM json_each(\(numbers)) CROSS JOIN kinds
        """)
      try tx.db.execute(
        """
        INSERT INTO awaited (name_id, release_id, flow, subject, at, within_seconds, due_at)
        SELECT \(order.rawValue), \(release.rawValue), 'receipt', 'order:1', \(noon.rawValue), 60, \(aDayLater.adding(anHour).rawValue) + value
        FROM json_each(\(numbers))
        """)

      // of each release an hour at noon, and of the one that is asked an hour more for each long before
      let long = noon.hour - Int64(keptDays) * 48
      try tx.db.execute(
        """
        INSERT INTO run_hours (end_id, release_id, hour, runs, durations)
        SELECT \(payOK.rawValue), id, \(noon.hour), 10, \(try storedJSON(oneRun)) FROM releases
        UNION ALL SELECT \(payRefused.rawValue), \(release.rawValue), \(long) - value, 1, \(try storedJSON(oneRun)) FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO groups (service_id, fingerprint, title, outcome, is_warning, first_release_id, seen_day, has_hours)
        SELECT \(service), 'kept ' || value, 'kept', \(Outcome.loggedError.rawValue), value % 2, \(release.rawValue), \(long / 24), 1
        FROM json_each(\(numbers))
        """)
      try tx.db.execute(
        """
        INSERT INTO group_hours (group_id, release_id, hour, events) SELECT id, first_release_id, \(long), 1 FROM groups
        """)
      try tx.db.execute(
        """
        INSERT INTO reports (service_id, release_id, instance, received_at, kind, dedupe_key, trace_id, symbolication, counts, group_id, at)
        SELECT service_id, first_release_id, 'kept 1', \(noon.rawValue), 'error', fingerprint, fingerprint, '{"done":{}}', 1, id, \(noon.rawValue)
        FROM groups
        """)
      try tx.db.execute(
        """
        INSERT INTO silences (service_id, from_at, to_at) SELECT \(service), times.value + numbers.value, times.value + numbers.value + 1
        FROM json_each(\(numbers)) AS numbers CROSS JOIN json_each(\(try storedJSON([before, atNoon, after]))) AS times
        """)
      // those with no mark, half of them over, and a change of each problem there is
      try tx.db.execute(
        """
        INSERT INTO problems (project_id, cause, service_id, release_id, title, rules, facts, opened_at, state, state_since, found, found_from,
        found_at) SELECT project_id, replace(cause, '"open"', '"unmarked ' || value || '"'), service_id, release_id, 'unmarked ' || value, rules,
        facts, opened_at, CASE value % 2 WHEN 0 THEN state ELSE \(ProblemState.quiet.rawValue) END, state_since, found, found_from, found_at
        FROM problems CROSS JOIN json_each(\(numbers)) WHERE problems.id = \(open.rawValue)
        """)
      try tx.db.execute(
        """
        INSERT INTO problem_log (problem_id, at, change) SELECT id, \(noon.rawValue), \(try storedJSON(ProblemChange.reopened)) FROM problems
        """)
    }
  }

  /// Fills the service's names up to their bound, of which `there` are there, and gives `name` as many ends as it can have.
  private func keepNames(besides there: Int, endsOf name: RunNameID, in tx: WriteTx) throws {
    for (counts, bound) in [(1, maxRunNames - there), (0, maxRunNames)] {
      try tx.db.execute(
        """
        INSERT INTO run_names (service_id, name, kind, counts) SELECT \(api.id.rawValue), 'kept ' || \(counts) || ' ' || value,
        \(RunKind.flow.rawValue), \(counts) FROM json_each(\(try storedJSON(Array(1...bound))))
        """)
      try tx.db.execute(
        """
        INSERT INTO run_ends (name_id, part, outcome, word, counts) SELECT \(name.rawValue), 'kept ' || \(counts) || ' ' || parts.value,
        \(RunOutcome.ok.rawValue), 'kept ' || words.value, \(counts) FROM json_each(\(try storedJSON(Array(2...maxPartsPerName)))) AS parts
        CROSS JOIN json_each(\(try storedJSON(Array(2...maxWordsPerName)))) AS words
        """)
    }
  }
}

/// The one shop with so many of each thing that is kept, made once for each number, of which each run takes a copy: what one writes the next does
/// not meet.
struct KeptShops: Sendable {
  static let few = 1_000
  static let many = 10_000

  let folder: URL
  private let made: [Int: KeptShop]

  init(in folder: URL, marked: Int? = nil, releases named: ReleasesNamed) async throws {
    self.folder = folder
    async let few = Self.make(Self.few, in: folder, marked: marked, named)
    async let many = Self.make(Self.many, in: folder, marked: marked, named)
    made = try await [Self.few: few, Self.many: many]
  }

  private static func file(_ kept: Int, in folder: URL) -> URL {
    folder.appending(path: "kept-\(kept).db")
  }

  private static func make(_ kept: Int, in folder: URL, marked: Int?, _ named: ReleasesNamed)
    async throws -> KeptShop
  {
    let path = file(kept, in: folder).path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let shop = try await KeptShop(store, keeping: kept, marked: marked, named)
    try await shop.keepBesideWhatIsJudged(kept)
    try await store.close()
    return shop
  }

  /// Gives `body` a copy of the shop with so many.
  func with<Answer: Sendable>(
    _ kept: Int, _ body: @Sendable (KeptShop) async throws -> Answer
  ) async throws -> Answer {
    let copy = folder.appending(path: "\(UUID()).db")
    try FileManager.default.copyItem(at: Self.file(kept, in: folder), to: copy)
    defer { try? FileManager.default.removeItem(at: copy) }
    var shop = try #require(made[kept])
    shop.store = try await Store(path: copy.path)
    let answer = try await body(shop)
    try await shop.store.close()
    return answer
  }
}
