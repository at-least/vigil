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

/// What an upload that is held declares past its beginning, and is fed less than: 16 KiB each 10 s for longer than
/// `hangLimit`.
private let fedAtTheMost = 1 << 20

/// Runs `body` while `count` uploads have each sent `beginning` of a body that is longer.
private func whileUploading<T>(
  _ server: Server, ci: String, count: Int, beginning: Data, _ body: () async throws -> T
) async throws -> T {
  try await server.whilePosting(
    symbolsPath, declaringBytes: beginning.count + fedAtTheMost,
    headers: [(name: "Authorization", value: "Bearer \(ci)")], sending: beginning,
    fedUpTo: beginning.count + fedAtTheMost - 1, count: count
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

/// A release step's upload that finds no place has a line of its own, with no `calls`, as its caller's token is known, up to
/// the bound of its kind (`linesOfAKindPerSecond` in HTTP); past it one line counts the rest.
@Test func eachUploadThatFindsNoPlaceHasItsOwnLineUpToTheBound() async throws {
  struct Line: Decodable, Equatable {
    var status: Int
    var token: String?
    var calls: Int?
  }
  try await withUploads { server, ci in
    try await whileUploading(server, ci: ci, count: mostUploads, beginning: mapping("0a")) {
      func refuse(_ count: Int) async throws {
        for _ in 0..<count {
          let answer = try await uploadSymbolFile(server, ci: ci, project: "shop", mapping("0b"))
          #expect(answer.status == 429)
        }
      }
      func said() throws -> [Line] {
        try lines(server, "api: refused").map {
          try JSONDecoder().decode(Line.self, from: Data($0.utf8))
        }
      }
      let own = Line(status: 429, token: "release-step")
      try await refuse(2)
      #expect(try said() == [own, own])
      try await refuse(5)
      let ofTheSecond = Array(repeating: own, count: 5)
      #expect(try said() == ofTheSecond)
      try server.clock.advance(seconds: 1)
      try await waitForJournal(server, #""msg":"api: refused""#, count: 6)
      #expect(try said() == ofTheSecond + [Line(status: 429, token: "release-step", calls: 2)])
    }
  }
}

/// The bodies of a few uploads come whole once vigil was told to stop, all at once: one is read, and stored, while the others
/// wait for it, which are told to come again.
@Test func aStopEndsTheWaitsOfTheUploadsAndStoresTheOneThatIsRead() async throws {
  try await withUploads { server, ci in
    let count = 5
    // so long that the others are whole before the first is read
    let body = mapping(
      "0a", String(repeating: "com.example.Cart -> a.b:\n", count: 1_500_000))
    let statuses = try await server.statuses(
      ofPostsAtOnce: count, symbolsPath,
      headers: [[(name: "Authorization", value: "Bearer \(ci)")]], body: body
    ) {
      let areUnderWay = try await becomesTrue { try blobFiles(server).count == count }
      try #require(areUnderWay)
      try server.askToStop()
      // the listening socket is closed at the signal
      let isStopping = try await becomesTrue {
        do {
          try await server.withSilentConnections(1) {}
          return false
        } catch is HarnessError {
          return true
        }
      }
      try #require(isStopping)
    }
    #expect(try await server.end() == .exited(0))
    let refused = statuses.count { $0 == 429 }
    let stored = statuses.count { $0 == 200 }
    #expect(stored > 0, "\(statuses)")
    #expect(refused > 0, "\(statuses)")
    #expect(stored + refused == count, "\(statuses)")
    let said = try lines(server, "api: refused").filter {
      $0.contains("told to stop while this symbol file waited for those before it")
    }
    #expect(said.count == refused, "\(said)")
    // each has the id of the one before it, whose file it deletes
    #expect(try blobFiles(server).count == 1)
  }
}

/// The file that an upload took the place of may not go: the upload is stored and answered so, and a line names what is left.
@Test func anUploadWhoseReplacedFileStaysIsAnswered200AndTheFileIsNamed() async throws {
  try await withUploads { server, ci in
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "shop", mapping("0a")).status == 200)
    let files = FileManager.default
    let replaced = try theSymbolFile(in: server.folder)
    // a folder in its place, whose own folder gives nothing up
    let held = replaced.appending(path: "held")
    try files.removeItem(at: replaced)
    try files.createDirectory(at: held.appending(path: "in"), withIntermediateDirectories: true)
    try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: held.path)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: held.path) }
    let answer = try await uploadSymbolFile(server, ci: ci, project: "shop", mapping("0a"))
    #expect(answer.status == 200)
    #expect(
      try JSONDecoder().decode(Uploaded.self, from: answer.body).symbolFiles == [
        .init(kind: "r8Mapping", debugID: "0a")
      ])
    let said = try lines(server, "symbols: replaced file not deleted")
    #expect(said.count == 1, "\(said)")
    for part in [
      #""level":"error""#, #""project":"shop""#, replaced.lastPathComponent, "Permission denied",
    ] {
      #expect(said.first?.contains(part) == true, "\(said)")
    }
    #expect(try lines(server, "symbols: stored").count == 2)
  }
}

/// Past the share of the limit from which an upload is told of it (`percentNearLimit` of `symbolFileLimitBytes` in HTTP) the release
/// step's answer and the journal's line say how large the file is, and at the share neither has the field.
@Test func anUploadNearTheLimitIsToldSoInItsAnswerAndInTheJournalAndOneBelowItIsNot() async throws {
  struct Told: Decodable {
    var nearLimit: String?

    enum CodingKeys: String, CodingKey { case nearLimit = "near_limit" }
  }
  let limit = 96 << 20
  let share = limit / 100 * 80
  try await withUploads { server, ci in
    for (id, size) in [("0a", share), ("0b", share + 1)] {
      let beginning = mapping(id, "# ")
      let body = beginning + Data(repeating: UInt8(ascii: "a"), count: size - beginning.count)
      let answer = try await uploadSymbolFile(server, ci: ci, project: "shop", body)
      #expect(answer.status == 200)
      let line = try #require(try lines(server, "symbols: stored").last)
      #expect(line.contains(id), "\(line)")
      let words =
        size == share
        ? nil
        : "the symbol file is stored, and is \(size) bytes of the \(limit) that one may have at the most: a larger one is "
          + "refused, and the crashes of its build then have no names"
      for said in [answer.body, Data(line.utf8)] {
        #expect(try JSONDecoder().decode(Told.self, from: said).nearLimit == words)
        // no field with nothing in it either
        #expect(String(decoding: said, as: UTF8.self).contains("near_limit") == (words != nil))
      }
    }
  }
}

/// The limit of a symbol file (`symbolFileLimitBytes` in HTTP), of one that is sent in chunks and so declares no length: it is
/// refused where it passes it, and nothing of it stays.
@Test func aSymbolFileSentInChunksIsRefusedWhereItPassesTheLimit() async throws {
  let symbolFileLimitBytes = 96 << 20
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
        symbolsPath, declaringBytes: body.count + fedAtTheMost,
        headers: [(name: "Authorization", value: "Bearer \(ci)")], sending: body,
        fedUpTo: body.count + fedAtTheMost - 1
      ) {
        let isOnTheDisk = try await becomesTrue {
          guard let file = try? theSymbolFile(in: server.folder) else { return false }
          let bytes = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
          return try #require(bytes) >= body.count
        }
        #expect(isOnTheDisk)
        let peak = try server.peakMemory()
        #expect(peak - before < 16 * mebibyte, "\(before) then \(peak)")
      }
    }
  }

  /// Uploads sent at once take the memory of one: twice that of a body's bytes would be two of them. Each is a native
  /// library with zeros behind it, which is whole in memory while its ids are read and of which only what names it is read,
  /// so the turns they wait for are as long as taking the bytes from the disk, and none comes near the longest that one
  /// waits (`longestWaitToBeRead` in Service). The last byte of each is sent once all else is on the disk, so they are
  /// whole together.
  @Test func uploadsSentAtOnceTakeTheMemoryOfOne() async throws {
    try await withUploads { server, ci in
      let bytes = 64 * mebibyte
      var body = try fixture("debuginfo/libnames.so")
      body.append(Data(count: bytes - body.count))
      let count = 3
      let before = try server.peakMemory()
      let statuses = try await server.statuses(
        ofPostsAtOnce: count, symbolsPath,
        headers: [[(name: "Authorization", value: "Bearer \(ci)")]], body: body
      ) {
        let areOnTheDisk = try await becomesTrue {
          let sizes = try blobFiles(server).map {
            try FileManager.default.attributesOfItem(
              atPath: server.folder.appending(path: "blobs/\($0)").path)[.size] as? Int
          }
          return sizes == Array(repeating: bytes - 1, count: count)
        }
        try #require(areOnTheDisk)
      }
      #expect(statuses == Array(repeating: 200, count: count))
      let peak = try server.peakMemory()
      #expect(peak - before < bytes * 2, "\(before) then \(peak)")
    }
  }
#endif
