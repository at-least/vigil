import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

// Symbol files come side by side, each to the disk, and one at a time is read: server/SPEC.md 5.2 and 6.1.

private let symbolsPath = "/api/v1/symbols?project=shop"

/// The most uploads under way at once (`mostUploads` in HTTP).
private let mostUploads = 8

/// A server with the project `shop` and a token of its release steps.
private func withUploads<T>(_ body: (Server, _ ci: String) async throws -> T) async throws -> T {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    return try await body(server, try await createToken(server, "release-step", scope: "ci"))
  }
}

/// Runs `body` while `count` uploads have each sent `beginning` of a body that is longer.
private func whileUploading<T>(
  _ server: Server, ci: String, count: Int, beginning: Data, _ body: () async throws -> T
) async throws -> T {
  try await server.whilePosting(
    symbolsPath, declaringBytes: beginning.count + 1,
    headers: [(name: "Authorization", value: "Bearer \(ci)")], sending: beginning, count: count
  ) {
    let haveBegun = try await becomesTrue { try blobFiles(server).count == count }
    try #require(haveBegun)
    return try await body()
  }
}

private func mapping(_ id: String, _ text: String = "") -> Data { mappingNamed(id, text) }

private func lines(_ server: Server, _ msg: String) throws -> [String] {
  try server.journal().filter { $0.contains(#""msg":"\#(msg)""#) }
}

/// One that comes slowly or not at all keeps no other from being stored.
@Test func anUploadIsStoredBesideOneThatStillComes() async throws {
  try await withUploads { server, ci in
    try await whileUploading(server, ci: ci, count: 1, beginning: mapping("0a")) {
      let second = try await uploadSymbolFile(server, ci: ci, project: "shop", mapping("0b"))
      #expect(second.status == 200)
      #expect(try blobFiles(server).count == 2)
      #expect(try lines(server, "body: cut off").isEmpty)
    }
  }
}

/// Past the uploads that may be under way one is refused unread, and each whose caller goes away in its midst leaves its place and no
/// file: of bodies larger than what the system holds of one that nobody reads, whose callers' going away nobody would see.
@Test func anUploadPastTheMostIsToldToComeAgainAndThoseWhoseCallersGoLeaveTheirPlaces() async throws
{
  try await withUploads { server, ci in
    let beginning = mapping("0a", String(repeating: "com.example.Cart -> a.b:\n", count: 400_000))
    try await whileUploading(server, ci: ci, count: mostUploads, beginning: beginning) {
      let refused = try await uploadSymbolFile(server, ci: ci, project: "shop", mapping("0b"))
      #expect(refused.status == 429)
      #expect(refused.header("Retry-After") == "60")
      let refusal = try errors(refused.body)
      #expect(refusal.map(\.code) == ["BUSY"])
      #expect(
        refusal.map(\.detail) == [
          "vigil takes \(mostUploads) symbol files at a time, and as many are under way, so this one was not read, and "
            + "nothing of it is stored: run the release step again, after meta.retry_after_seconds at the earliest"
        ])
      let said = try lines(server, "api: refused")
      #expect(said.count == 1, "\(said)")
      let line = said.first ?? ""
      for part in [#""level":"notice""#, #""token":"release-step""#, #""project":"shop""#] {
        #expect(line.contains(part), "\(line)")
      }
    }
    let areGone = try await becomesTrue { try blobFiles(server).isEmpty }
    #expect(areGone)
    let stored = try await uploadSymbolFile(server, ci: ci, project: "shop", mapping("0b"))
    #expect(stored.status == 200)
  }
}

/// At the signal one is read and others wait for it, whole: it is stored, and they are told to come again, at once.
@Test func aStopEndsTheWaitsOfTheUploadsAndStoresTheOneThatIsRead() async throws {
  try await withUploads { server, ci in
    let ids = ["0a", "0b", "0c", "0d", "0e"]
    let text = String(repeating: "com.example.Cart -> a.b:\n", count: 1_500_000)
    let answers = try await withThrowingTaskGroup(of: Response.self) { group in
      for id in ids {
        group.addTask {
          try await uploadSymbolFile(server, ci: ci, project: "shop", mapping(id, text))
        }
      }
      try await waitForJournal(server, #""msg":"symbols: stored""#)
      try server.askToStop()
      return try await group.reduce(into: []) { $0.append($1) }
    }
    #expect(try await server.end() == .exited(0))
    let refused = answers.filter { $0.status != 200 }
    #expect(!refused.isEmpty)
    #expect(Set(refused.map(\.status)) == [429])
    for answer in refused {
      let detail = try errors(answer.body).first?.detail ?? ""
      #expect(
        detail.contains("told to stop while this symbol file waited for those before it"),
        "\(detail)")
    }
    #expect(try blobFiles(server).count == answers.count - refused.count)
  }
}

/// The limit of a symbol file (`symbolFileLimitBytes` in HTTP), of one that is sent in chunks and so declares no length: it is
/// refused where it passes it, and nothing of it stays.
@Test func aSymbolFileSentInChunksIsRefusedWhereItPassesTheLimit() async throws {
  let symbolFileLimitBytes = 500 << 20
  try await withUploads { server, ci in
    let status = try server.statusOfPost(
      symbolsPath, headers: [(name: "Authorization", value: "Bearer \(ci)")],
      inChunksOf: Data(count: 1 << 20), count: symbolFileLimitBytes >> 20 + 1)
    #expect(status == 400)
    let said = try lines(server, "api: refused")
    #expect(said.first?.contains("past the \(symbolFileLimitBytes)-byte limit") == true, "\(said)")
    #expect(try blobFiles(server).isEmpty)
  }
}

#if os(Linux)
  // macOS tells no one the peak of a process that still runs, and what is bounded is the same code there

  private let mebibyte = 1 << 20

  private func largeMapping(_ id: String, _ bytes: Int) -> Data {
    mapping(id, String(repeating: "com.example.Cart -> a.b:\n", count: bytes / 25))
  }

  /// A body that comes takes no memory of its size, however near its end it is: it is on the disk.
  @Test func anUploadIsOnTheDiskAndNotInMemoryWhileItComes() async throws {
    try await withUploads { server, ci in
      let before = try server.peakMemory()
      let body = largeMapping("0a", 64 * mebibyte)
      try await server.whilePosting(
        symbolsPath, declaringBytes: body.count + 1,
        headers: [(name: "Authorization", value: "Bearer \(ci)")], sending: body
      ) {
        let isOnTheDisk = try await becomesTrue {
          guard let file = try? theSymbolFile(in: server.folder) else { return false }
          return try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
            == body.count
        }
        #expect(isOnTheDisk)
        let peak = try server.peakMemory()
        #expect(peak - before < 16 * mebibyte, "\(before) then \(peak)")
      }
    }
  }

  /// Uploads sent at once take the memory of one: twice that of a body's bytes would be two of them.
  @Test func uploadsSentAtOnceTakeTheMemoryOfOne() async throws {
    try await withUploads { server, ci in
      let before = try server.peakMemory()
      let bytes = 64 * mebibyte
      async let first = uploadSymbolFile(
        server, ci: ci, project: "shop", largeMapping("0a", bytes))
      async let second = uploadSymbolFile(
        server, ci: ci, project: "shop", largeMapping("0b", bytes))
      async let third = uploadSymbolFile(
        server, ci: ci, project: "shop", largeMapping("0c", bytes))
      let statuses = try await [first, second, third].map(\.status)
      #expect(statuses == [200, 200, 200])
      let peak = try server.peakMemory()
      #expect(peak - before < bytes * 2, "\(before) then \(peak)")
    }
  }
#endif
