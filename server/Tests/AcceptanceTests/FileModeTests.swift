import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// The permission bits of the file or folder at `path`.
private func mode(_ path: String) throws -> Int {
  let attributes = try FileManager.default.attributesOfItem(atPath: path)
  return try #require(attributes[.posixPermissions] as? Int, "\(path) has no permissions")
}

@Test func whatVigilCreatesOnlyItsUserAndGroupRead() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let sent = try await sendRecords(
        server, key: key,
        // a report's body is a file; a line is a row
        try makeBatch(
          start: true, logs: [log(runStartMilliseconds, .info, "a line")],
          exits: [javaCrash(pid: 1, message: "x")]))
      #expect(sent.status == 200)
      let blobs = folder.appending(path: "blobs")
      let bodies = try blobFiles(server)
      #expect(!bodies.isEmpty)
      var made = [folder.appending(path: "vigil.db").path, blobs.path]
      made += ["-wal", "-shm"].map { folder.appending(path: "vigil.db\($0)").path }
      for body in bodies {
        made.append(blobs.appending(path: body).path)
        made.append(blobs.appending(path: body).deletingLastPathComponent().path)
      }
      for path in made {
        // no bit for others, and no write for the group
        let bits = try mode(path)
        #expect(bits & 0o027 == 0, "\(path) is \(String(bits, radix: 8))")
      }
    }
    // a database an earlier build left readable by all is made private by the next command
    let database = folder.appending(path: "vigil.db").path
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: database)
    let unbound = try await withServer(in: folder) { server in
      try await server.run(["token", "list"])
    }
    #expect(unbound.end == .exited(0))
    #expect(try mode(database) == 0o640)
  }
}

/// A serve that cannot run, for its address or for another on the same blobs, deletes nothing: what lies there may be
/// the running one's upload in flight.
@Test func aSecondServeIsRefusedAndDeletesNoUploadInFlight() async throws {
  try await withServer { server in
    let files = server.folder.appending(path: "blobs/symbols/1")
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    let inFlight = files.appending(path: "in-flight")
    try Data("half a symbol file".utf8).write(to: inFlight)
    for (address, words) in [
      ("junk", "LISTEN_ADDR is junk, not <host>:<port>"),
      ("127.0.0.1:0", "which another `vigil serve` runs on"),
    ] {
      let run = try await server.run(["serve"], environment: ["LISTEN_ADDR=\(address)"])
      #expect(run.end == .exited(2), "\(run.stderr)")
      #expect(run.stderr.contains(words), "\(run.stderr)")
      #expect(FileManager.default.fileExists(atPath: inFlight.path), "\(address)")
    }
  }
}

/// Killed in the midst of an upload, vigil leaves its file, which the next start tells from one that was stored by the rows.
@Test func serveDeletesWhatAKilledUploadLeftAtItsStart() async throws {
  try await withFolder { folder in
    let stored = try await withServer(in: folder) { server in
      _ = try await createProject(server, "shop")
      let ci = try await createToken(server, "release-step", scope: "ci")
      let library = try fixture("symbolicate/libcrasher.so")
      #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", library).status == 200)
      let stored = try blobFiles(server)
      try await server.whilePosting(
        "/api/v1/symbols?project=shop", declaringBytes: library.count,
        headers: [(name: "Authorization", value: "Bearer \(ci)")], sending: library.prefix(1_000)
      ) {
        let isComing = try await becomesTrue { try blobFiles(server).count == 2 }
        #expect(isComing)
        try await server.endAtOnce()
      }
      #expect(try blobFiles(server).count == 2)
      return stored
    }
    try await withServer(in: folder) { server in
      #expect(try blobFiles(server) == stored)
      let lines = try server.journal().filter {
        $0.contains(#""msg":"serve: interrupted uploads deleted""#)
      }
      #expect(lines.count == 1, "\(lines)")
      #expect(lines.first?.contains(#""files":1"#) == true, "\(lines)")
    }
  }
}
