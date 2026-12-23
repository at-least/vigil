import Foundation
import Testing
import VigilHarness

/// The `sql` blocks of RUNBOOK.md, in its order.
func runbookQueries() throws -> [String] {
  let runbook = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
  return runbook.components(separatedBy: "```sql\n").dropFirst().compactMap {
    $0.components(separatedBy: "```").first
  }
}

/// RUNBOOK.md's queries are what an operator runs on the box when something is wrong: each runs here with the
/// sqlite3 CLI on a database the server made (two deploys, a finding fixed and gone stale, an unsymbolicated crash,
/// a symbol file), so a query naming a table or column the schema no longer has fails here.
@Test func theRunbooksQueriesRunOnADatabaseTheServerMade() async throws {
  guard try outcome(["sqlite3", "-version"]).end == .exited(0) else {
    throw HarnessError(
      description: "no sqlite3 CLI is on the PATH, which runs RUNBOOK.md's queries here as on the "
        + "box: install it, on Debian by sudo apt-get install sqlite3")
  }
  let credentials = Credentials()
  try await withFolder { folder in
    let steps = findingOneOfTwo(credentials) { server in
      try await must(
        server, token: await credentials.agent, ["fix", "--id", "1", "--commit", c9])
      try await registerRelease(server, ci: await credentials.ci, "3.0", [c9, c2])
      try await launches(
        server, key: await credentials.key, version: "3.0", count: 110,
        exits: [try nativeCrash(pid: 7)])
      let uploaded = try await uploadSymbolFile(
        server, ci: await credentials.ci, project: "shop", mappingNamed(anrMapID, "a.b.C -> a:\n"))
      #expect(uploaded.status == 200)
    }
    for (offset, step) in steps + [(3 * hourSeconds, { _ in })] {
      try await withServer(in: folder, clockOffsetSeconds: offset) { server in
        try await waitForTheStartPasses(server)
        try await step(server)
      }
    }

    let queries = try runbookQueries()
    // the key's INSERT, the deploy check's read and the fifteen of Diagnosis
    #expect(queries.count == 17)
    // those that answer no row here: no deploy check was sent, no report waits or failed, an INSERT prints none, and a
    // trace has rows in anAppsFailedRequestAndTheServersLinesAreOneTrace
    let emptyHere = [
      "dec0de00-0000-4000-8000-000000000001", "next_try_at IS NOT NULL", "INSERT INTO",
      "o.trace_id = ",
    ]
    for query in queries {
      // the project's id, which query 1 answers
      let ran = try outcome([
        "sqlite3", "-bail", folder.appending(path: "vigil.db").path,
        query.replacingOccurrences(of: "?", with: "1"),
      ])
      #expect(ran.end == .exited(0), "\(query)\n\(ran.text)")
      let readsNothingHere = emptyHere.contains { query.contains($0) }
      #expect(ran.text.isEmpty == readsNothingHere, "\(query)\nanswered: \(ran.text)")
    }
  }
}

/// The block of RUNBOOK.md's `section` that copies the database, as it stands there, with the folders it names moved under
/// `folder`: vigil's state to `state`, root's own to `root`, the binary to a script of the
/// test's, and `runuser`, which only root may run, left out.
private func copyBlock(of section: String, in folder: URL) throws -> String {
  let runbook = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
  let text = try #require(runbook.components(separatedBy: "\n## \(section)\n").dropFirst().first)
  let block = try #require(text.components(separatedBy: "```\n").dropFirst().first)
  // one not found would be left as it is, and the block run on the machine's own folders
  for named in ["/var/lib/vigil", "/root/", "runuser -u vigil -- "] where !block.contains(named) {
    throw HarnessError(description: "the first block of RUNBOOK.md's \(section) holds no \(named)")
  }
  return
    block
    .replacing("/var/lib/vigil", with: folder.appending(path: "state").path)
    .replacing("/root/", with: folder.appending(path: "root").path + "/")
    .replacing("/opt/vigil/bin/vigil", with: folder.appending(path: "binary").path)
    .replacing("runuser -u vigil -- ", with: "")
}

/// What the block of `section` did: its end, what it said, and the names of what it left in root's folder.
private func runCopyBlock(of section: String, in folder: URL) throws -> (
  end: ChildEnd, text: String, left: [String]
) {
  let files = FileManager.default
  let root = folder.appending(path: "root")
  try files.createDirectory(at: root, withIntermediateDirectories: true)
  let binary = folder.appending(path: "binary")
  try Data("#!/bin/sh\necho vigil 1234abcd\n".utf8).write(to: binary)
  try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
  let ran = try outcome(["bash", "-c", try copyBlock(of: section, in: folder)])
  return (ran.end, ran.text, try files.contentsOfDirectory(atPath: root.path).sorted())
}

/// What an operator types before an upgrade and for a backup makes a copy that holds the rows, of a database a server
/// writes to, with the backup's archive of blobs/, and leaves nothing beside it.
@Test(arguments: ["Upgrade", "Backup"])
func theRunbooksCopyHoldsTheDatabase(_ section: String) async throws {
  try await withServer { server in
    #expect(try await server.run(["project", "create", "shop"]).end == .exited(0))
    let folder = server.folder.appending(path: "operator")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(
      at: folder.appending(path: "state"), withDestinationURL: server.folder)
    let ran = try runCopyBlock(of: section, in: folder)
    #expect(ran.end == .exited(0), "\(ran.text)")
    #expect(ran.text.contains("copied: "), "\(ran.text)")
    let unchecked = ran.left.filter { $0.hasSuffix(".unchecked") }
    #expect(unchecked == [])
    #expect(ran.left.count == 2, "\(ran.left)")
    let copies = ran.left.filter { $0.hasSuffix(".db") }
    let copy = try #require(copies.first)
    let rows = try outcome([
      "sqlite3", folder.appending(path: "root/\(copy)").path, "SELECT slug FROM projects",
    ])
    #expect(rows.text == "shop\n")
    for archive in ran.left where archive.hasSuffix(".tar.gz") {
      let files = try outcome(["tar", "-tzf", folder.appending(path: "root/\(archive)").path])
      #expect(files.end == .exited(0), "\(files.text)")
      #expect(files.text.hasPrefix("blobs/\n"), "\(files.text)")
    }
    let state = try FileManager.default.contentsOfDirectory(atPath: server.folder.path)
    let folders = state.filter { $0.hasPrefix("copy-") }
    #expect(folders.isEmpty, "\(state)")
  }
}

/// Beside a file that is missing or empty, `sqlite3` would delete the log, which may hold the only rows there are: the
/// block stops before it, says where to go on, and copies nothing.
@Test(arguments: ["Upgrade", "Backup"], [false, true])
func theRunbooksCopyOfALostDatabaseKeepsItsLog(_ section: String, isEmptied: Bool) async throws {
  try await withFolder { folder in
    let state = folder.appending(path: "state")
    try FileManager.default.createDirectory(
      at: state.appending(path: "blobs"), withIntermediateDirectories: true)
    if isEmptied {
      try Data().write(to: state.appending(path: "vigil.db"))
    }
    let log = state.appending(path: "vigil.db-wal")
    try Data("the last writes".utf8).write(to: log)
    let ran = try runCopyBlock(of: section, in: folder)
    #expect(ran.end == .exited(1), "\(ran.text)")
    #expect(ran.text.contains("go to \"A log without its database\""), "\(ran.text)")
    let unchecked = ran.left.filter { $0.hasSuffix(".db.unchecked") }
    #expect(ran.left == unchecked)
    #expect(ran.left.count == 1, "\(ran.left)")
    #expect(try Data(contentsOf: log) == Data("the last writes".utf8))
  }
}
