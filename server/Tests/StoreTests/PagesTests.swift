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
    let release = try ensureRelease(service: app, version: "1", build: "1", at: start)
    let ofServer = try self.ensureRelease(service: api, version: "1", build: "", at: start)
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
      service: app, fingerprint: "f", title: "t", outcome: .crash, release: release, at: start)
    try db.execute(
      "INSERT INTO group_releases VALUES (\(group.rawValue), \(release.rawValue), \(batches))")
    try db.execute(
      "INSERT INTO project_days VALUES (\(project.rawValue), \(start.day), 1, 1, NULL, NULL)")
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
        INSERT INTO service_days VALUES (\(service.rawValue), \(start.day), \(app.rawValue), 1, 1, 1, 1, 1, 1)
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

/// Sweeps to the end, which a sweep that deletes nothing of what it finds never comes to.
private func sweep(_ store: Store, before batch: Int) async throws {
  for _ in 0..<200 where try await nextPage(store, before: batch) == nil {
    return
  }
  Issue.record("the sweep has not ended after 200 pages of a few rows")
}

/// A page takes whole batches: at each one the same of them are left in every table of what they brought. It holds its
/// number of rows of a table, and its counts together hold it.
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
    try await sweep(store, before: 4)
    return try await store.everything()
  }
  for ended in [1, 3, 4, 6, 9] {
    let left = try await withRows(["a"], batches: batches) { store, path, _ in
      for _ in 0..<ended {
        #expect(try await nextPage(store, before: 4) != nil)
      }
      await store.close()
      return try await withStore(at: path) { next in
        try await sweep(next, before: 4)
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
    try await sweep(store, before: 1)
    #expect(try await batches() == ["TEXT ahead", "TEXT after"])
    try await sweep(store, before: 101)
    #expect(try await batches() == [])
  }
}

/// The steps of a statement's plan that read a table or an index.
private func reads(_ store: Store, _ statement: SQL) async throws -> [String] {
  try await store.storedValues(["detail"], "EXPLAIN QUERY PLAN \(sql: statement)").flatMap { $0 }
    .map { String($0.dropFirst("TEXT ".count)) }
    .filter { step in ["SEARCH ", "SCAN ", "USING ROWID SEARCH "].contains { step.hasPrefix($0) } }
}

/// A page of the sweep reads what it deletes, and of what stays the releases and the operations' names alone, however many
/// rows are kept: each statement seeks its rows by their time (`<?`), and then each row by its key. Of the last
/// transaction's, `service_days` is gone through whole: it has a row a day of each service and origin, for the kept days.
@Test func aPageOfTheSweepReadsNoRowThatStays() async throws {
  try await withStore { store, _ in
    let byRow = "USING INTEGER PRIMARY KEY (rowid=?)"
    // each release there is, and in it the rows of the time alone
    func ofReleases(_ table: String, by index: String, _ time: String) -> [String] {
      [
        "SEARCH \(table) \(byRow)",
        "SEARCH \(table) USING COVERING INDEX \(index) (release_id=? AND \(time)<?)",
        "USING ROWID SEARCH ON TABLE releases FOR IN-OPERATOR",
      ]
    }
    // what refers to a row that goes, by the row
    let context = "SEARCH lines USING COVERING INDEX lines_by"
    let referring = [
      "reports": ["\(context)_report (context_of_report=?)"],
      "batch_launches": ["SEARCH reports USING COVERING INDEX reports_by_launch (launch_id=?)"],
      "operations": ["\(context)_operation (context_of_operation=?)"],
    ]
    var cases: [(statement: SQL, steps: [String])] = []
    for table in arrivedTables {
      let name = table.text
      let byArrival = "SEARCH \(name) USING COVERING INDEX \(name)_by_arrival (received_at<?)"
      cases.append((arrivalQuery(table, before: start, after: 10), [byArrival]))
      cases.append((arrivalsSwept(table, before: start), [byArrival] + (referring[name] ?? [])))
    }
    let indexes = [
      "exposure_minutes_by_time", "error_minutes_by_time",
      "sqlite_autoindex_unsymbolicated_minutes_1",
    ]
    for (table, index) in zip(minuteTables, indexes) {
      cases.append(
        (countsSwept(table, before: 1, limit: 10), ofReleases(table.text, by: index, "minute")))
    }
    let last = lastSwept(before: start)
    try #require(last.count == 4)
    let byName = "USING PRIMARY KEY (service_id=? AND name=?"
    cases += [
      (
        installsSwept(before: 1, limit: 10),
        ofReleases("group_installs", by: "group_installs_by_time", "hour")
      ),
      (
        operationMinutesSwept(before: 1, limit: 10),
        [
          "SEARCH operation_minutes \(byName) AND minute=? AND release_id=? AND origin_service_id=?)",
          "SCAN operation_names", "SCAN services USING COVERING INDEX sqlite_autoindex_services_1",
          "SCAN named", "SEARCH kept \(byName) AND minute<?)",
        ]
      ),
      (last[0], ["SCAN operation_names", "SEARCH operation_minutes \(byName))"]),
      (last[1], ["SCAN service_days"]), (last[2], ["SCAN project_days"]),
      (last[3], ["SEARCH tool_days USING INDEX sqlite_autoindex_tool_days_1 (day<?)"]),
    ]
    #expect(cases.count == 2 * arrivedTables.count + minuteTables.count + 6)
    for (statement, steps) in cases {
      let read = try await reads(store, statement)
      #expect(read == steps, "\(statement.text)")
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
    let order = tablesOfAProject.flatMap { $0.referring.map(\.name) + [$0.name] } + ["projects"]
    #expect(order.sorted() == Set(keys.joined()).sorted())
    for key in keys where key[0] != key[1] {
      let (child, parent) = (order.firstIndex(of: key[0]), order.firstIndex(of: key[1]))
      #expect(try #require(child) < #require(parent), "\(key)")
    }
    let project = ProjectID(rawValue: 1)
    let deletions = tablesOfAProject.flatMap { table in
      table.referring.map { ($0.name, $0.deletion(of: table.first(10, of: project), limit: 10)) }
        + [(table.name, table.deletion(of: project, limit: 10))]
    }
    for (table, deletion) in deletions {
      let steps = try await reads(store, deletion)
      // the columns that ForeignKeyTests names as those that need no index, the deploys, which are few, and the page's own
      // list
      let read = steps.filter { step in
        step.hasPrefix("SCAN ")
          && !["ingest_keys", "service_days", "deploys USING COVERING INDEX", "(subquery"].contains
          {
            step.hasPrefix("SCAN \($0)")
          }
      }
      #expect(read.isEmpty, "\(table): \(steps)")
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
        """
        WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM n WHERE i < 40)
        INSERT INTO releases (service_id, version, build, made_day, seen_day) SELECT 1, 'made ' || i, '', 1, 1 FROM n
        """)
      try tx.db.execute(
        """
        INSERT INTO groups (service_id, fingerprint, title, outcome, first_release_id, seen_day)
        SELECT 1, 'made ' || id, 't', 'crash', id, 1 FROM releases WHERE version LIKE 'made %'
        """)
      for statement: SQL in [
        "INSERT INTO group_shares SELECT id, 'os', '17', 1 FROM groups WHERE title = 't' AND fingerprint LIKE 'made %'",
        "INSERT INTO group_shares SELECT id, 'os', '18', 1 FROM groups",
        "INSERT INTO release_debug_ids SELECT id, 'elf', '0b', 'x' FROM releases",
        "INSERT INTO release_debug_ids SELECT id, 'elf', '0c', 'x' FROM releases",
      ] { try tx.db.execute(statement) }
      return project
    }
    func begun(_ table: SQL, _ referring: SQL, by column: SQL) async throws -> Int {
      try await store.read { tx in
        try tx.db.value(
          """
          SELECT COUNT(*) FROM \(sql: table) AS there
          WHERE (SELECT COUNT(*) FROM \(sql: referring) WHERE \(sql: column) = there.id) < 2
          """) ?? 0
      }
    }
    var pages = 0
    while try await store.write({ tx in try tx.deletePage(of: project, rows: 5) }) > 0 {
      pages += 1
      #expect(try await begun("groups", "group_shares", by: "group_id") <= 5, "page \(pages)")
      #expect(
        try await begun("releases", "release_debug_ids", by: "release_id") <= 5, "page \(pages)")
    }
    #expect(pages > 40)
  }
}
