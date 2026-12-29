import Domain
import Foundation
import OneSQLite
import Testing

@testable import Store

private let start = Timestamp(rawValue: 1_765_400_000_000_000)
private let minute: Int64 = 60_000_000

/// A run of the end, which is one of `outcome`, that says no more than it must.
func run(of end: RunEndID, _ outcome: RunOutcome, at time: Timestamp) -> RunInput {
  RunInput(
    end: end, outcome: outcome, at: time, durationMicroseconds: 5, databaseMicroseconds: 1,
    outsideMicroseconds: 1,
    calls: [], detail: nil, caller: "device:a", subject: nil, requestID: "r",
    traceID: Data(repeating: 7, count: 16), spanID: Data(repeating: 7, count: 8), parentSpanID: nil,
    before: [], counts: true)
}

extension WriteTx {
  /// The name, or its end, as a batch of its own meets it.
  func runName(
    _ name: String, kind: RunKind, of service: ServiceID, counts: Bool = true
  ) throws -> RunNameID {
    var ends = RunEnds(of: service, sender: .server, counts: counts)
    return try ends.name(name, kind: kind, in: self)
  }

  func runEnd(
    of name: RunNameID, part: String, outcome: RunOutcome, word: String, counts: Bool = true
  ) throws -> RunEndID {
    // an end that is there or is within the bounds asks nothing of the service
    var ends = RunEnds(of: ServiceID(rawValue: 0), sender: .server, counts: counts)
    return try ends.end(of: name, part: part, outcome: outcome, word: word, in: self)
  }

  /// Sweeps in pages of so few rows that a test's fill many of them.
  func sweepAll(before time: Timestamp) throws {
    while try sweepReportsPage(before: time, rows: 2) != nil {}
  }

  /// Makes a project with an app and a server, and in each table that a project has rows in a row or more of `batches`
  /// batches, one a minute from `start` on, or of its releases and groups. A batch is of the app, with three
  /// reports, and its run is the server's.
  func fill(_ slug: String, batches: Int) throws -> ProjectID {
    let project = try #require(try insertProject(slug: slug))
    let app = try ensureService(project: project, name: "ios").id
    let api = try ensureService(project: project, name: "api").id
    try insertIngestKey("key of \(slug)", project: project, kind: .app, at: start)
    let release = try ensureRelease(service: app, version: "1", build: "1", at: start)
    let ofServer = try self.ensureRelease(service: api, version: "1", build: "", at: start)
    let group = try #require(
      try self.group(
        fingerprint: "f", title: "t", outcome: .crash, isAWarning: false, release: release,
        on: ArrivalDay(service: app, sender: .app, at: start)))
    try db.execute("INSERT INTO release_debug_ids VALUES (\(release.rawValue), 'elf', '0a', 'x')")
    try launched(release, by: "i", at: start)
    try sawInstance(
      "i", host: "web-1", of: api, release: ofServer, startedAt: start, stoppedAt: nil,
      counts: true,
      at: start)
    let name = try runName("pay", kind: .flow, of: api)
    let end = try runEnd(of: name, part: "", outcome: .failed, word: "noAnswer")
    let ofServices = try read.service(api)
    _ = try found(
      .end(name, .failed, word: SentText("noAnswer")), by: .failed, title: SentText("pay"),
      of: ofServices, in: ofServer,
      at: start
    ) { .failed(.init(share: Share(1, of: 1), before: Share(0, of: 0), trace: nil)) }
    let problem = try #require(try read.problems(of: project, after: nil, limit: 1).first)
    try markFixed(problem, by: CommitSHA(rawValue: "1"), who: "claude", at: start)
    try db.execute("INSERT INTO symbol_files VALUES (\(project.rawValue), '0a', 'elf', 'k', 1)")
    try db.execute("INSERT INTO symbolless_binaries VALUES (\(project.rawValue), 'x', 'y', 1)")
    for batch in 0..<batches {
      let at = start.adding(Int64(batch) * minute)
      _ = try insertRun(run(of: end, .failed, at: at), of: api, release: ofServer, instance: "i")
      try note("\(batch)", on: problem.id, who: "claude", at: at)
      try db.execute(
        """
        INSERT INTO awaited (name_id, release_id, flow, subject, at, within_seconds, due_at)
        VALUES (\(name.rawValue), \(ofServer.rawValue), 'ship', 'order', \(at.rawValue), 1, \(at.rawValue))
        """)
      var durations = RunDurations()
      durations.add(microseconds: 5, databaseMicroseconds: 1, outsideMicroseconds: 1)
      // an hour a batch, as a page is to have more than one of them
      let hour = at.hour + Int64(batch)
      try addRuns(durations, of: end, release: ofServer, hour: hour)
      let then = Timestamp(rawValue: hour * 3_600_000_000)
      let day = ArrivalDay(service: app, sender: .app, at: at)
      try countLaunch(of: release, at: then, isCrashed: false, on: day)
      _ = try countEvents(1, in: group, release: release, at: then, on: day)
      _ = try addToDay(
        rows: 1, bytes: 1, of: project, sender: .server,
        read.senderDay(at.day + Int64(batch), of: project, sender: .server), at: at)
      _ = try insertBatch(project: project, service: app, batchID: "\(batch)", at: at)
      let launch = try db.insert(
        """
        INSERT INTO batch_launches (service_id, release_id, received_at, launch)
        VALUES (\(app.rawValue), \(release.rawValue), \(at.rawValue), '{}')
        """)
      for report in 0..<3 {
        try db.execute(
          """
          INSERT INTO reports (service_id, release_id, instance, received_at, at, kind, dedupe_key, symbolication, counts,
          launch_id, group_id) VALUES (\(app.rawValue), \(release.rawValue), 'i', \(at.rawValue), \(at.rawValue), 'crash',
          \("\(batch) \(report)"), '{}', 1, \(launch), \(group.rawValue))
          """)
      }
    }
    return project
  }
}

extension Store {
  /// Every row of every table, but of `leaving`.
  fileprivate func everything(leaving: [String] = []) async throws -> [String] {
    var rows: [String] = []
    // lookup: a table's columns come one after the other
    for (table, columns) in Dictionary(grouping: try await columns(), by: \.table).sorted(by: {
      $0.key < $1.key
    }) where !leaving.contains(table) {
      let names = columns.map(\.name)
      rows += try await storedRows(table, names, by: names[0]).map {
        "\(table): \($0.joined(separator: ", "))"
      }.sorted()
    }
    return rows
  }
}

/// A database in which `fill` made each project of `slugs`, of `batches` batches.
private func withRows<T>(
  _ slugs: [String], batches: Int, _ body: (Store, _ path: String, [ProjectID]) async throws -> T
) async throws -> T {
  try await withStore { store, path in
    let projects = try await store.write { tx in
      try slugs.map { try tx.fill($0, batches: batches) }
    }
    return try await body(store, path, projects)
  }
}

private func nextPage(_ store: Store, before batch: Int) async throws -> Swept? {
  let bound = start.adding(Int64(batch) * minute)
  return try await store.write { tx in
    try tx.sweepReportsPage(before: bound, rows: 3)
  }
}

/// Sweeps to the end, which a sweep that deletes nothing of what it finds never comes to.
private func sweep(_ store: Store, before batch: Int) async throws {
  for _ in 0..<200 where try await nextPage(store, before: batch) == nil {
    return
  }
  Issue.record("the sweep has not ended after 200 pages of a few rows")
}

/// A page takes whole batches: at each one the same of them are left in every table of what they brought. It holds its
/// number of rows of a table.
@Test func eachPageOfTheSweepTakesWholeBatches() async throws {
  try await withRows(["a"], batches: 12) { store, _, _ in
    var pages: [Swept] = []
    while let page = try await nextPage(store, before: 9) {
      pages.append(page)
      try #require(pages.count < 200, "the sweep does not end")
      var left: [[[String]]] = []
      for table in arrivedTables {
        left.append(
          try await store.storedValues(
            ["received_at"],
            "SELECT DISTINCT received_at FROM \(sql: table) ORDER BY received_at"))
      }
      let areWhole = left.allSatisfy { $0 == left[0] }
      #expect(areWhole, "\(left)")
    }
    // three reports a batch, so one batch a page
    #expect(pages.map(\.reports) == Array(repeating: 3, count: 9))
  }
}

/// A batch of more rows than a page is one page all the same, as nothing smaller would take a whole one.
@Test func aBatchPastAPagesRowsIsAPageOfItsOwn() async throws {
  try await withRows(["a"], batches: 2) { store, _, _ in
    try await store.write { tx in
      let page = try tx.sweepReportsPage(before: start.adding(1), rows: 1)
      #expect(page?.reports == 3)
      let next = try tx.sweepReportsPage(before: start.adding(1), rows: 1)
      #expect(next == nil)
    }
  }
}

/// A sweep a stop or a kill ended after any of its pages is ended by the next pass's, with the rows of one that ran
/// through.
@Test func aSweepEndedMidwayIsEndedByTheNextPass() async throws {
  let batches = 5
  let whole = try await withRows(["a"], batches: batches) { store, _, _ in
    let bound = start.adding(4 * minute)
    let page = try await store.write { tx in
      try tx.sweepReportsPage(before: bound, rows: 1_000)
    }
    #expect(page?.reports == 12, "one page of all")
    try await sweep(store, before: 4)
    return try await store.everything()
  }
  for ended in 1...4 {
    let left = try await withRows(["a"], batches: batches) { next, path, _ in
      try await withStore(at: path) { store in
        for _ in 0..<ended {
          let page = try await nextPage(store, before: 4)
          #expect(page != nil)
        }
      }
      try await sweep(next, before: 4)
      return try await next.everything()
    }
    #expect(left == whole, "ended after \(ended) pages")
  }
}

/// Rows stored while the clock was ahead go once their own time has passed, and hold back none stored after them.
@Test func rowsOfAClockSetBackGoByTheirOwnTime() async throws {
  try await withStore { store, _ in
    func reports() async throws -> [String] {
      try await store.storedRows("reports", ["dedupe_key"], by: "id").flatMap { $0 }
    }
    let ahead = start.adding(100 * minute)
    try await store.write { tx in
      _ = try tx.insertProject(slug: "a")
      _ = try tx.ensureService(project: project, name: "ios")
      let release = try tx.ensureRelease(service: service, version: "1", build: "1", at: start)
      for (name, time) in [("ahead", ahead), ("back", start), ("after", start.adding(minute))] {
        try tx.insertWaiting(name, of: release, at: time)
      }
    }
    try await sweep(store, before: 1)
    #expect(try await reports() == ["TEXT ahead", "TEXT after"])
    try await sweep(store, before: 101)
    #expect(try await reports() == [])
  }
}

/// `tablesOfAProject` is written by hand, so the schema says whether a table with rows of a project is missing there, and
/// whether one stands behind a table its rows refer to.
@Test func aProjectsDeletionHasEveryTableOfItInAnOrderThatTakesNoOtherAlong() async throws {
  try await withStore { store, _ in
    let keys = try await store.storedValues(
      ["child", "parent"],
      """
      SELECT made.name AS child, held."table" AS parent FROM sqlite_schema AS made,
      pragma_foreign_key_list(made.name) AS held WHERE made.type = 'table'
      """
    ).map { $0.map { String($0.dropFirst("TEXT ".count)) } }
    let order = tablesOfAProject.flatMap { $0.referring.map(\.name) + [$0.name] } + ["projects"]
    #expect(order.sorted() == Set(keys.joined()).sorted())
    for key in keys where key[0] != key[1] {
      let (child, parent) = (order.firstIndex(of: key[0]), order.firstIndex(of: key[1]))
      #expect(try #require(child) < #require(parent), "\(key)")
    }
  }
}

/// Every page holds its number of rows, the first the keys, and the last leaves the project's own row alone; no row of
/// another project goes.
@Test func aProjectIsDeletedInPagesAndNoOtherWithIt() async throws {
  let alone = try await withRows(["a"], batches: 4) { store, _, _ in
    try await store.everything(leaving: ["sqlite_sequence"])
  }
  try await withRows(["a", "b"], batches: 4) { store, _, projects in
    var pages: [Int] = []
    repeat {
      pages.append(try await store.write { tx in try tx.deletePage(of: projects[1], rows: 7) })
      let keys = try await store.storedRows("ingest_keys", ["key"])
      #expect(keys == [["TEXT key of a"]])
    } while pages.last != 0
    // the last but the empty one takes what is left
    #expect(Array(pages.dropLast(2)) == Array(repeating: 7, count: pages.count - 2))
    #expect(pages.count > 5)
    let ofBoth = try await store.everything(leaving: ["sqlite_sequence"])
    let more = ofBoth.filter { !alone.contains($0) }
    #expect(more == ["projects: INTEGER 2, TEXT b"])
    #expect(alone.allSatisfy(ofBoth.contains))
    try await store.write { tx in try tx.deleteProject(projects[1]) }
    #expect(try await store.everything(leaving: ["sqlite_sequence"]) == alone)
  }
}

/// An app's key makes any number of groups and of releases, so a page looks at the first few alone: at each, no more of
/// them than it has rows have lost some of what refers to them and are there still.
@Test func whatRefersToAGroupOrAReleaseGoesWithIt() async throws {
  try await withStore { store, _ in
    let project = try await store.write { tx in
      let project = try tx.fill("a", batches: 1)
      try tx.db.execute(
        ofATest(
          """
          WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM n WHERE i < 40)
          INSERT INTO releases (service_id, version, build, made_day, seen_day) SELECT 1, 'made ' || i, '', 1, 1 FROM n
          """))
      try tx.db.execute(
        ofATest(
          """
          INSERT INTO groups (service_id, fingerprint, title, outcome, is_warning, first_release_id, seen_day)
          SELECT 1, 'made ' || id, 't', 'crash', 0, id, 1 FROM releases WHERE version LIKE 'made %'
          """))
      for statement: SQL in [
        "INSERT INTO group_hours SELECT id, 1, 1, 1 FROM groups WHERE title = 't' AND fingerprint LIKE 'made %'",
        "INSERT INTO group_hours SELECT id, 1, 2, 1 FROM groups",
        "INSERT INTO release_debug_ids SELECT id, 'elf', '0b', 'x' FROM releases",
        "INSERT INTO release_debug_ids SELECT id, 'elf', '0c', 'x' FROM releases",
      ] { try tx.db.execute(ofATest(statement)) }
      return project
    }
    func begun(_ table: SQL, _ referring: SQL, by column: SQL) async throws -> Int {
      try await store.read { tx in
        try tx.db.value(
          ofATest(
            """
            SELECT COUNT(*) FROM \(sql: table) AS there
            WHERE (SELECT COUNT(*) FROM \(sql: referring) WHERE \(sql: column) = there.id) < 2
            """)) ?? 0
      }
    }
    var pages = 0
    while try await store.write({ tx in try tx.deletePage(of: project, rows: 5) }) > 0 {
      pages += 1
      #expect(try await begun("groups", "group_hours", by: "group_id") <= 5, "page \(pages)")
      #expect(
        try await begun("releases", "release_debug_ids", by: "release_id") <= 5, "page \(pages)")
    }
    #expect(pages > 40)
  }
}
