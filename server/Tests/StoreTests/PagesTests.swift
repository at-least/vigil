import Domain
import OneSQLite
import Testing

@testable import Store

private let start = Timestamp(rawValue: 1_765_400_000_000_000)
private let minute: Int64 = 60_000_000

extension WriteTx {
  /// Sweeps in pages of so few rows that a test's fill many of them.
  func sweepAll(eventsBefore: Timestamp, aggregatesBefore: Timestamp) throws {
    while try sweepPage(eventsBefore: eventsBefore, aggregatesBefore: aggregatesBefore, rows: 2)
      != nil
    {}
  }

  /// Makes a project with an app and a server, and in each table that a project has rows in a row or more of `batches`
  /// batches, one a minute from `start` on, or of its releases, groups and findings. A batch is of the app, but its
  /// operation of both.
  func fill(_ slug: String, batches: Int) throws -> ProjectID {
    let project = try #require(try insertProject(slug: slug))
    let app = try ensureService(project: project, name: "ios").id
    let api = try ensureService(project: project, name: "api").id
    try insertIngestKey("key of \(slug)", project: project, kind: .app, at: start)
    let release = try release(service: app, version: "1", build: "1", debugIDs: [])
    let ofServer = try self.release(service: api, version: "1", build: "", debugIDs: [])
    let deploy = try db.insert(
      """
      INSERT INTO deploys (release_id, at, range, verification) VALUES (\(release.rawValue), 1, '{}', '{}')
      """)
    try db.execute(
      """
      INSERT INTO deploys (release_id, at, previous_id, range, verification)
      VALUES (\(ofServer.rawValue), 1, \(deploy), '{}', '{}')
      """)
    let group = try group(
      service: app, fingerprint: "f", title: "t", outcome: .crash, release: release)
    try db.execute(
      "INSERT INTO group_releases VALUES (\(group.rawValue), \(release.rawValue), \(batches))")
    try db.execute("INSERT INTO group_shares VALUES (\(group.rawValue), 'os', '17', 1)")
    try db.execute("INSERT INTO release_installs VALUES (\(release.rawValue), 1)")
    try db.execute("INSERT INTO release_debug_ids VALUES (\(release.rawValue), 'elf', '0a', 'x')")
    try db.execute("INSERT INTO instances VALUES (\(api.rawValue), 'i', 'web-1', 1)")
    try db.execute("INSERT INTO symbol_files VALUES (\(project.rawValue), '0a', 'elf', 'k', 1)")
    try db.execute("INSERT INTO symbolless_binaries VALUES (\(project.rawValue), 'x', 'y', 1)")
    let finding = try db.insert(
      """
      INSERT INTO findings (project_id, subject, state, opened_at, evidence)
      VALUES (\(project.rawValue), '{}', '{}', 1, '{}')
      """)
    try db.execute(
      "INSERT INTO finding_log (finding_id, at, author, entry) VALUES (\(finding), 1, 'a', '{}')")
    for (service, release) in [(app, release), (api, ofServer)] {
      _ = try operationName("pay", service: service)
      try db.execute(
        """
        INSERT INTO service_days VALUES (\(service.rawValue), \(start.day), \(app.rawValue), 1, 1, 1)
        """)
      for batch in 0..<batches {
        let at = start.adding(Int64(batch) * minute)
        try db.execute(
          """
          INSERT INTO operation_minutes
          VALUES (\(service.rawValue), 'pay', \(at.minute), \(release.rawValue), \(app.rawValue), 1, 0, 0, '{}', 1)
          """)
        let operation = try db.insert(
          """
          INSERT INTO operations (service_id, release_id, instance, trace_id, span_id, name, started_at, received_at,
          duration_us, outcome, attributes, count, weight, sampled, origin_service_id, is_root, counts, problem)
          VALUES (\(service.rawValue), \(release.rawValue), 'i', \("\(batch)"), 's', 'pay', \(at.rawValue),
          \(at.rawValue), 1, 'ok', '[]', 1, 1, 1, \(app.rawValue), 1, 1, 0)
          """)
        guard service == app else { continue }
        _ = try insertBatch(project: project, service: app, batchID: "\(batch)", at: at)
        let launch = try db.insert(
          """
          INSERT INTO batch_launches (service_id, release_id, received_at, launch)
          VALUES (\(app.rawValue), \(release.rawValue), \(at.rawValue), '{}')
          """)
        let report = try db.insert(
          """
          INSERT INTO reports (service_id, release_id, instance, received_at, kind, dedupe_key, symbolication, counts,
          launch_id, group_id) VALUES (\(app.rawValue), \(release.rawValue), 'i', \(at.rawValue), 'crash',
          \("\(batch)"), '{}', 1, \(launch), \(group.rawValue))
          """)
        for context in [(report as Int64?, nil as Int64?), (nil, operation), (nil, nil)] {
          try db.execute(
            """
            INSERT INTO lines (service_id, release_id, instance, at, received_at, severity, message, attributes, weight,
            counts, context_of_report, context_of_operation) VALUES (\(app.rawValue), \(release.rawValue), 'i',
            \(at.rawValue), \(at.rawValue), 'info', 'm', '[]', 1, 1, \(context.0), \(context.1))
            """)
        }
        for table in ["error_minutes", "group_installs"] {
          let (column, time): (String, Int64) =
            table == "error_minutes" ? ("minute", at.minute) : ("hour", at.hour)
          let last = table == "error_minutes" ? "count" : "instance"
          try db.execute(
            """
            INSERT INTO \(identifier: table) (group_id, release_id, \(identifier: column), \(identifier: last))
            VALUES (\(group.rawValue), \(release.rawValue), \(time), \(batch))
            """)
        }
        try db.execute(
          "INSERT INTO exposure_minutes VALUES (\(app.rawValue), \(release.rawValue), \(at.minute), 1, 1, 0, 0)"
        )
        try db.execute(
          "INSERT INTO unsymbolicated_minutes VALUES (\(release.rawValue), \(at.minute), '[]', 1)")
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
    try tx.sweepPage(eventsBefore: bound, aggregatesBefore: bound, rows: 3)
  }
}

/// A page takes whole batches: at each one the same of them are left in every table of what they brought. It holds its
/// number of rows of a table, and its counts together hold it.
@Test func eachPageOfTheSweepTakesWholeBatches() async throws {
  try await withRows(["a"], batches: 12) { store, _, _ in
    var pages: [Swept] = []
    while let page = try await nextPage(store, before: 9) {
      pages.append(page)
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
    // three lines a batch, so one batch a page
    #expect(pages.prefix(9).map(\.lines) == Array(repeating: 3, count: 9))
    #expect(pages.prefix(9).map(\.operations) == Array(repeating: 2, count: 9))
    let counts = pages.dropFirst(9).map { $0.minutes + $0.installs }
    // of nine batches' minutes three tables have a row each and one two, and of the installs of the hour that is over
    // there are seven
    #expect(counts == Array(repeating: 3, count: 17) + [1])
  }
}

/// A batch of more rows than a page is one page all the same, as nothing smaller would take a whole one.
@Test func aBatchPastAPagesRowsIsAPageOfItsOwn() async throws {
  try await withRows(["a"], batches: 2) { store, _, _ in
    try await store.write { tx in
      let page = try tx.sweepPage(eventsBefore: start.adding(1), aggregatesBefore: start, rows: 1)
      #expect(page?.lines == 3)
      let next = try tx.sweepPage(eventsBefore: start.adding(1), aggregatesBefore: start, rows: 1)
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
      try tx.sweepPage(eventsBefore: bound, aggregatesBefore: bound, rows: 1_000)
    }
    #expect(page?.lines == 12, "one page of all")
    while try await nextPage(store, before: 4) != nil {}
    return try await store.everything()
  }
  for ended in [1, 3, 4, 6, 9] {
    let left = try await withRows(["a"], batches: batches) { store, path, _ in
      for _ in 0..<ended {
        #expect(try await nextPage(store, before: 4) != nil)
      }
      await store.close()
      return try await withStore(at: path) { next in
        while try await nextPage(next, before: 4) != nil {}
        return try await next.everything()
      }
    }
    #expect(left == whole, "ended after \(ended) pages")
  }
}

/// Rows stored while the clock was ahead go once their own time has passed, and hold back none stored after them.
@Test func rowsOfAClockSetBackGoByTheirOwnTime() async throws {
  try await withStore { store, _ in
    func batches() async throws -> [String] {
      try await store.storedValues(["batch_id"], "SELECT batch_id FROM batches ORDER BY rowid")
        .flatMap { $0 }
    }
    let ahead = start.adding(100 * minute)
    try await store.write { tx in
      let made = try tx.insertProject(slug: "a")
      let project = try #require(made)
      let service = try tx.ensureService(project: project, name: "ios").id
      for (name, time) in [("ahead", ahead), ("back", start), ("after", start.adding(minute))] {
        _ = try tx.insertBatch(project: project, service: service, batchID: name, at: time)
      }
    }
    while try await nextPage(store, before: 1) != nil {}
    #expect(try await batches() == ["TEXT ahead", "TEXT after"])
    while try await nextPage(store, before: 101) != nil {}
    #expect(try await batches() == [])
  }
}

/// The steps of a statement's plan that read a table or an index.
private func reads(_ store: Store, _ statement: SQL) async throws -> [String] {
  try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: statement)").flatMap { $0 }
    .map { String($0.dropFirst("TEXT ".count)) }
    .filter { $0.hasPrefix("SEARCH ") || $0.hasPrefix("SCAN ") }
}

/// A page of the sweep reads what it deletes, and of what stays the releases and the operations' names alone, however many
/// rows are kept: each statement seeks its rows by their time, and what refers to a row by the row.
@Test func aPageOfTheSweepReadsNoRowThatStays() async throws {
  try await withStore { store, _ in
    for table in arrivedTables {
      #expect(
        try await reads(store, arrivalQuery(table, before: start, after: 10)) == [
          "SEARCH \(table.text) USING COVERING INDEX \(table.text)_by_arrival (received_at<?)"
        ])
    }
    let scanned: [String: [String]] = [
      "releases": ["SCAN releases USING COVERING INDEX"],
      "names": [
        "SCAN operation_names", "SCAN services", "SCAN named", "SCAN (subquery",
      ],
    ]
    let deletions: [(SQL, whole: String)] =
      arrivedTables.map { (arrivalsSwept($0, before: start), "") }
      + minuteTables.map { (countsSwept($0, before: 1, limit: 10), "releases") }
      + [
        (installsSwept(before: 1, limit: 10), "releases"),
        (operationMinutesSwept(before: 1, limit: 10), "names"),
      ]
    for (statement, whole) in deletions {
      let steps = try await reads(store, statement)
      let read = steps.filter { step in
        step.hasPrefix("SCAN ")
          && !(scanned[whole] ?? []).contains { step.hasPrefix($0) }
      }
      #expect(!steps.isEmpty)
      #expect(read.isEmpty, "\(steps)")
    }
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
    let order = tablesOfAProject.map(\.name) + ["projects"]
    #expect(order.sorted() == Set(keys.joined()).sorted())
    for key in keys where key[0] != key[1] {
      let (child, parent) = (order.firstIndex(of: key[0]), order.firstIndex(of: key[1]))
      #expect(try #require(child) < #require(parent), "\(key)")
    }
    for table in tablesOfAProject {
      let steps = try await reads(
        store, table.deletion(of: ProjectID(rawValue: 1), limit: 10))
      // the columns that ForeignKeyTests names as those that need no index
      let read = steps.filter { step in
        step.hasPrefix("SCAN ")
          && !["ingest_keys", "service_days", "(subquery"].contains { step.hasPrefix("SCAN \($0)") }
      }
      #expect(read.isEmpty, "\(table.name): \(steps)")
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
