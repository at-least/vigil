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
    let deleted = try await server.run(["project", "delete", "shop"])
    #expect(deleted.end == .exited(0), "\(deleted.stderr)")
    #expect(try blobFiles(server).isEmpty)
    #expect(try await sendRecords(server, key: key, batch).status == 401)
    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", Data()).status == 404)
    let keys = try await server.run(["key", "list", "shop"])
    #expect(keys.end == .exited(2))
  }
}

/// A deletion that a folder of dated bodies stopped leaves the project, so the same command ends it once the folder is mended.
@Test func aDeletionThatDidNotEndIsEndedByTheSameCommand() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    #expect(
      try await sendRecords(server, key: key, makeBatch(exits: [try nativeCrash(pid: 7)])).status
        == 200)
    let files = FileManager.default
    let folder = server.folder.appending(path: "blobs/reports/1").path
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
@Test func aDeletionThatLeavesAnEmptyFolderHasEndedAndNamesIt() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let upload = try await uploadSymbolFile(
      server, ci: ci, project: "shop", try fixture("symbolicate/libcrasher.so"))
    #expect(upload.status == 200)
    let files = FileManager.default
    let folder = server.folder.appending(path: "blobs/symbols").path
    try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
    let deleted = try await server.run(["project", "delete", "shop"])
    #expect(deleted.end == .exited(0), "\(deleted.stderr)")
    let said = deleted.stdout.split(separator: "\n")
    #expect(said.count == 3)
    #expect(
      said.dropFirst().first?.hasPrefix("deleted shop, its files, keys and rows: ") == true,
      "\(said)")
    #expect(
      said.last?.hasSuffix(
        "blobs/symbols/1 stays, which is empty: Permission denied (errno 13)") == true, "\(said)")
    #expect(try blobFiles(server).isEmpty)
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
