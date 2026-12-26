import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// What an upload answers: the ids read from inside the file.
struct Uploaded: Decodable, Equatable {
  struct ID: Decodable, Equatable {
    var kind: String
    var debugID: String

    enum CodingKeys: String, CodingKey {
      case kind
      case debugID = "debug_id"
    }
  }
  var symbolFiles: [ID]

  enum CodingKeys: String, CodingKey {
    case symbolFiles = "symbol_files"
  }
}

@Test func eachKindOfSymbolFileIsFoundByItsId() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let cases: [(Data, [Uploaded.ID])] = [
      (
        mappingNamed(
          anrMapID, String(decoding: try fixture("symbolicate/mapping.txt"), as: UTF8.self)),
        [.init(kind: "r8Mapping", debugID: anrMapID)]
      ),
      (
        try fixture("symbolicate/libcrasher.so"),
        [.init(kind: "elf", debugID: libcrasher)]
      ),
      (
        try fixture("ios/MXProbe.dwarf"),
        [.init(kind: "machO", debugID: mxProbe)]
      ),
      (
        try fixture("debuginfo/names.dSYM"),
        [
          .init(kind: "machO", debugID: "11f321a8-6fcc-3320-9dc6-537298528d52"),
          .init(kind: "machO", debugID: "7810f301-da4e-3100-8220-8b0b7c9a51d0"),
        ]
      ),
    ]
    for (body, ids) in cases {
      for _ in 0..<2 {
        let response = try await uploadSymbolFile(server, ci: ci, project: "shop", body)
        #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        #expect(try JSONDecoder().decode(Uploaded.self, from: response.body).symbolFiles == ids)
      }
    }
    // the universal file is one, though it answers for two ids, and each was replaced by its second upload
    #expect(try blobFiles(server).count == cases.count)
  }
}

@Test func aMappingWithoutAMapIdIsRefused() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    for body in [try fixture("symbolicate/mapping.txt"), Data()] {
      let response = try await uploadSymbolFile(server, ci: ci, project: "shop", body)
      #expect(response.status == 400)
      let refusal = try errors(response.body)
      #expect(refusal.map(\.code) == ["PARAMETER_ERROR.INVALID"])
      #expect(refusal.first?.detail.contains("names no # pg_map_id") == true)
    }
    #expect(try blobFiles(server).isEmpty)
    let refused = try server.journal().filter { $0.contains(#""msg":"api: refused""#) }
    #expect(refused.count == 2)
  }
}

private func isRegistration(_ line: String) -> Bool {
  line.contains(#""msg":"releases: registered""#)
}

/// The Android release step itself (e2e/android/release.sh), with a build's mapping cut in the midst of a line: it ends at
/// the upload, with the answer printed, so its release is not registered, and the mapping uploaded before stands. With the
/// whole one it goes on to the end.
@Test func theReleaseStepStopsAtABrokenMapping() async throws {
  let checkout = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    // an Android SDK of one program, which says what aapt2 reads in the APK
    let sdk = server.folder.appending(path: "sdk")
    let tools = sdk.appending(path: "build-tools/36.0.0")
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    let aapt2 = tools.appending(path: "aapt2")
    try Data(
      "#!/bin/sh\necho \"package: name='app.shop' versionCode='212' versionName='2.0'\"\n".utf8
    ).write(to: aapt2)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: aapt2.path)
    let libraries = server.folder.appending(path: "libraries")
    try FileManager.default.createDirectory(at: libraries, withIntermediateDirectories: true)
    let mapping = server.folder.appending(path: "mapping.txt")
    func releaseStep(_ body: Data) throws -> (end: ChildEnd, text: String) {
      try body.write(to: mapping)
      return try run(
        "/bin/bash", ["e2e/android/release.sh", "app.apk", mapping.path, libraries.path, "shop"],
        environment: [
          "PATH=\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")",
          "ANDROID_HOME=\(sdk.path)", "VIGIL_URL=\(server.url.absoluteString)",
          "VIGIL_TOKEN=\(ci)",
        ], in: checkout)
    }
    let whole = mappingNamed(anrMapID, "a.b -> c:\n    1:1:void load():42:42 -> a\n")
    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", whole).status == 200)
    let stored = try blobFiles(server)

    let refused = try releaseStep(Data(whole.dropLast(6)))
    // curl's, whose --fail-with-body ends so at a status past 400
    #expect(refused.end == .exited(22), "\(refused.text)")
    #expect(
      refused.text.contains(
        #"the R8 mapping is broken: line 4 is indented, and is neither a field nor a method of a class: "#
      ),
      "\(refused.text)")
    #expect(refused.text.contains("upload the mapping.txt that the build wrote, whole"))
    #expect(try blobFiles(server) == stored)
    let isRegistered = try server.journal().contains(where: isRegistration)
    #expect(!isRegistered)

    let taken = try releaseStep(whole)
    #expect(taken.end == .exited(0), "\(taken.text)")
    let registered = try server.journal().contains(where: isRegistration)
    #expect(registered)
  }
}

/// How many rows the tables of the server's database hold.
private func rowsInAll(_ server: Server) throws -> Int {
  func answer(_ sql: String) throws -> String {
    try command(["sqlite3", "-bail", server.folder.appending(path: "vigil.db").path, sql])
  }
  let tables = try answer("SELECT name FROM sqlite_schema WHERE type = 'table'").split(
    separator: "\n")
  let counts = tables.map { "(SELECT COUNT(*) FROM \"\($0)\")" }.joined(separator: " + ")
  let rows = try answer("SELECT \(counts)")
  return try #require(Int(rows.trimmingCharacters(in: .whitespacesAndNewlines)), "\(rows)")
}

@Test func aDeletedProjectTakesItsFilesAndItsKeys() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let upload = try await uploadSymbolFile(
      server, ci: ci, project: "shop", try fixture("symbolicate/libcrasher.so"))
    #expect(upload.status == 200)
    let batch = try makeBatch(
      start: true, logs: [log(runStartMilliseconds, .info, "kept")],
      exits: [
        API.AndroidExit(
          reason: 4, status: 0, importance: 100, pssKB: 0, rssKB: 0,
          at: at(runStartMilliseconds - 60_000), processName: "app.vigil.e2e", pid: 4242,
          javaStackTrace: "java.lang.IllegalStateException\n\tat app.Main.run(Main.kt:1)\n")
      ])
    #expect(try await sendRecords(server, key: key, batch).status == 200)
    let kinds = Set(try blobFiles(server).map { $0.prefix { $0 != "/" } })
    #expect(kinds == ["reports", "symbols"])
    try await waitForTheWorker(server)
    let before = try rowsInAll(server)
    let deleted = try await server.run(["project", "delete", "shop"])
    #expect(deleted.end == .exited(0), "\(deleted.stderr)")
    // what it begins and what it did, its project's own row aside
    let said = deleted.stdout.split(separator: "\n").map(String.init)
    #expect(said.count == 2, "\(said)")
    #expect(
      said.first
        == "deleting shop: its reports' bodies, then its keys and rows, 2000 at a time, then its symbol files. This may take "
        + "minutes")
    let ended = try #require(
      said.last?.wholeMatch(
        of:
          /deleted shop, its files, keys and rows: (rows=\d+ pages=\d+) duration_ms=\d+ longest_page_ms=\d+/
      ), "\(said)")
    #expect(ended.1 == "rows=\(before - (try rowsInAll(server)) - 1) pages=1", "\(said)")
    #expect(try blobFiles(server).isEmpty)
    #expect(try await sendRecords(server, key: key, batch).status == 401)
    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", Data()).status == 404)
    let keys = try await server.run(["key", "list", "shop"])
    #expect(keys.end == .exited(2))
  }
}

/// A deletion that a body stopped leaves the project, so the same command ends it once the folder is mended.
@Test func aDeletionThatDidNotEndIsEndedByTheSameCommand() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    #expect(
      try await sendRecords(server, key: key, makeBatch(exits: [try nativeCrash(pid: 7)])).status
        == 200)
    let files = FileManager.default
    let body = server.folder.appending(path: "blobs/\(try #require(try blobFiles(server).first))")
    let folder = body.deletingLastPathComponent().path
    try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
    let stopped = try await server.run(["project", "delete", "shop"])
    #expect(stopped.end == .exited(2), "\(stopped.stdout)")
    #expect(
      stopped.stderr.contains(
        "shop is not deleted yet: the project is there, and some or all of its reports' bodies, keys and rows may be "
          + "gone. Mend what the error names, if anything, and run vigil-admin project delete shop again, which ends it: "
      ),
      "\(stopped.stderr)")
    #expect(try await server.run(["key", "list", "shop"]).stdout.contains(key))
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
    let ended = try await server.run(["project", "delete", "shop"])
    #expect(ended.end == .exited(0), "\(ended.stderr)")
    #expect(try blobFiles(server).isEmpty)
    #expect(try await server.run(["key", "list", "shop"]).end == .exited(2))
  }
}

/// The symbol files go once the project's rows are gone, so what a folder keeps of them no command comes to again, and a
/// start does. One whose folder still keeps it serves all the same, and names it.
@Test func theSymbolFilesThatADeletionLeavesAreDeletedAtTheNextStart() async throws {
  try await withFolder { folder in
    let files = FileManager.default
    let place = folder.appending(path: "blobs/symbols/1").path
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: place) }
    try await withServer(in: folder) { server in
      _ = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      let upload = try await uploadSymbolFile(
        server, ci: ci, project: "shop", try fixture("symbolicate/libcrasher.so"))
      #expect(upload.status == 200)
      try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: place)
      let deleted = try await server.run(["project", "delete", "shop"])
      #expect(deleted.end == .exited(2), "\(deleted.stdout)")
      #expect(
        deleted.stderr.contains(
          "shop is deleted, its rows and keys too, but not all of its symbol files, which nobody needs and no command comes to "
            + "again. Mend what the error names, and systemctl restart vigil deletes them; of each file that it cannot delete "
            + "either, the journal has a line, serve: symbol file not deleted, and of a folder that it cannot read, serve: "
            + "symbol folder not read: "),
        "\(deleted.stderr)")
      #expect(try await server.run(["key", "list", "shop"]).end == .exited(2))
      #expect(try blobFiles(server).count == 1)
    }
    try await withServer(in: folder) { server in
      let left = try blobFiles(server)
      #expect(left.count == 1)
      let said = try server.journal().filter { $0.contains("serve: symbol file not deleted") }
      #expect(said.count == 1, "\(said)")
      let name = try #require(left.first?.split(separator: "/").last)
      for part in [#""level":"error""#, String(name), "Permission denied", #""fix":"nobody needs"#]
      {
        #expect(said.first?.contains(part) == true, "\(said)")
      }
      #expect(try await createProject(server, "another").isEmpty == false)
    }
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: place)
    try await withServer(in: folder) { server in
      #expect(try blobFiles(server).isEmpty)
      let said = try server.journal().filter { $0.contains("serve: interrupted uploads deleted") }
      #expect(said.count == 1, "\(said)")
    }
  }
}

/// A deletion that leaves an empty folder has ended: nothing of the project is in it, and nothing is to be done.
@Test func aDeletionThatLeavesEmptyFoldersHasEndedAndNamesThem() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    #expect(
      try await sendRecords(server, key: key, makeBatch(exits: [try nativeCrash(pid: 7)])).status
        == 200)
    let ci = try await createToken(server, "release-step", scope: "ci")
    let upload = try await uploadSymbolFile(
      server, ci: ci, project: "shop", try fixture("symbolicate/libcrasher.so"))
    #expect(upload.status == 200)
    let files = FileManager.default
    let folders = ["reports", "symbols"].map { server.folder.appending(path: "blobs/\($0)").path }
    func set(_ mode: Int) throws {
      for folder in folders {
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: folder)
      }
    }
    try set(0o555)
    defer { try? set(0o755) }
    let deleted = try await server.run(["project", "delete", "shop"])
    #expect(deleted.end == .exited(0), "\(deleted.stderr)")
    let said = deleted.stdout.split(separator: "\n")
    #expect(said.count == 4)
    #expect(
      said.dropFirst().first?.hasPrefix("deleted shop, its files, keys and rows: ") == true,
      "\(said)")
    for (line, folder) in zip(said.suffix(2), folders) {
      #expect(line == "\(folder)/1 stays, which is empty: Permission denied (errno 13)")
    }
    #expect(try blobFiles(server).isEmpty)
  }
}

/// A project's folder that is a link ends the deletion with nothing deleted, and the refusal says what to do by hand.
@Test func aDeletionOfAProjectWhoseFolderIsALinkDeletesNothing() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    #expect(
      try await sendRecords(server, key: key, makeBatch(exits: [try nativeCrash(pid: 7)])).status
        == 200)
    let files = FileManager.default
    let elsewhere = server.folder.appending(path: "elsewhere")
    try files.createDirectory(at: elsewhere, withIntermediateDirectories: false)
    let symbols = server.folder.appending(path: "blobs/symbols")
    try files.createDirectory(at: symbols, withIntermediateDirectories: true)
    let link = symbols.appending(path: "1")
    try files.createSymbolicLink(at: link, withDestinationURL: elsewhere)
    let refused = try await server.run(["project", "delete", "shop"])
    #expect(refused.end == .exited(2), "\(refused.stdout)")
    #expect(
      refused.stderr.contains(
        "nothing of shop is deleted: \(link.path) is a link to \(elsewhere.path), and vigil deletes nothing through a link: "
          + "delete this project's files there by hand, then the link, and run this again"),
      "\(refused.stderr)")
    #expect(try await server.run(["key", "list", "shop"]).stdout.contains(key))
    let kept = try blobFiles(server).filter { $0.hasPrefix("reports/1/") }
    #expect(kept.count == 1)
    try files.removeItem(at: link)
    let ended = try await server.run(["project", "delete", "shop"])
    #expect(ended.end == .exited(0), "\(ended.stderr)")
  }
}

/// A start that cannot read the names in a project's folder of symbol files says which, once, and serves all the same.
@Test func aStartNamesTheFolderOfSymbolFilesThatItCannotReadAndServes() async throws {
  try await withFolder { folder in
    let files = FileManager.default
    let place = folder.appending(path: "blobs/symbols/1").path
    try files.createDirectory(atPath: place, withIntermediateDirectories: true)
    try files.setAttributes([.posixPermissions: 0o300], ofItemAtPath: place)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: place) }
    try await withServer(in: folder) { server in
      let said = try server.journal().filter { $0.contains("serve: symbol folder not read") }
      #expect(said.count == 1, "\(said)")
      for part in [
        #""level":"error""#, #""folder":"symbols/1""#, "permission",
        #""fix":"give the user that vigil runs as the folder"#,
      ] {
        #expect(said.first?.contains(part) == true, "\(said)")
      }
      #expect(try await server.send(.get, "/health").status == 200)
    }
  }
}

/// The upload found its project and wrote its file, and the project is deleted while its row waits for the writer.
@Test func anUploadWhoseProjectIsDeletedMeanwhileLeavesNoFile() async throws {
  try await withFolder { folder in
    let lever = folder.appending(path: "database-fails")
    try await withServer(in: folder, environment: ["DATABASE_FAILS_WHILE=\(lever.path)"]) {
      server in
      _ = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      try await waitForTheStartPasses(server)
      try Data("held 0".utf8).write(to: lever)
      async let upload = uploadSymbolFile(
        server, ci: ci, project: "shop", fixture("symbolicate/libcrasher.so"))
      let isWritten = try await becomesTrue { try !blobFiles(server).isEmpty }
      #expect(isWritten)
      let deleted = try await server.run(["project", "delete", "shop"])
      #expect(deleted.end == .exited(0), "\(deleted.stderr)")
      try FileManager.default.removeItem(at: lever)
      let answer = try await upload
      #expect(answer.status == 404)
      let refusal = try #require(try errors(answer.body).first)
      #expect(refusal.detail.contains("shop was deleted before"), "\(refusal.detail)")
      #expect(try blobFiles(server).isEmpty)
    }
  }
}

@Test func symbolFilesOfTwoKindsWithOneIdAreBothKept() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    let library = try fixture("symbolicate/libcrasher.so")
    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", library).status == 200)
    let mapping = mappingNamed(libcrasher, "com.example.Cart -> a.b:\n")
    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", mapping).status == 200)
    #expect(
      try await sendRecords(server, key: key, makeBatch(exits: [try nativeCrash(pid: 7)])).status
        == 200)
    try await waitForTheWorker(server)
    let read = try await answeredReport(server, token: token, 1)
    let frame = try #require(read.frames.first)
    #expect(read.lacked.first == .some(nil))
    #expect(frame.contains(" write_through_null"), "\(frame)")
  }
}
