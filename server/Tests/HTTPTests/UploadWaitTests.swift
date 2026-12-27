import Blobs
import Domain
import Foundation
import HTTPTypes
import HummingbirdCore
import NIOCore
import NIOEmbedded
import Store
import Testing
import VigilHarness

@testable import AcceptanceFixtures
@testable import HTTP
@testable import Service

/// Keeps the body of an answer.
private struct KeptBody: ResponseBodyWriter {
  let parts: AsyncStream<ByteBuffer>.Continuation

  mutating func write(_ buffer: ByteBuffer) async throws { parts.yield(buffer) }

  consuming func finish(_ trailingHeaders: HTTPFields?) async throws { parts.finish() }
}

private func bytes(of response: HummingbirdCore.Response) async throws -> Data {
  let (parts, kept) = AsyncStream.makeStream(of: ByteBuffer.self)
  try await response.body.write(KeptBody(parts: kept))
  var all = Data()
  for await part in parts { all.append(contentsOf: part.readableBytesView) }
  return all
}

/// Runs `body` while a report's files are read.
private func whileAReportIsRead(_ turn: ReadingTurn, _ body: () async throws -> Void) async throws {
  let (isRead, begun) = AsyncStream<Never>.makeStream()
  let (mayEnd, end) = AsyncStream<Never>.makeStream()
  let reading = Task {
    try await turn.taking(waiting: nil) {
      begun.finish()
      for await _ in mayEnd {}
    }
  }
  for await _ in isRead {}
  let ran: Result<Void, any Error>
  do { ran = .success(try await body()) } catch { ran = .failure(error) }
  end.finish()
  try await reading.value
  try ran.get()
}

/// Runs `innermost` while `count` uploads are under way.
private func whileUnderWay(
  _ count: Int, _ uploads: Uploads, _ innermost: () async throws -> Void
) async throws {
  guard count > 0 else { return try await innermost() }
  try await uploads.taking { try await whileUnderWay(count - 1, uploads, innermost) }
}

/// An upload that came whole and had no turn to be read in its time is no failure of the server's: its release step is told what it
/// waited for and when to run again. Nothing of it stays, and neither does its place among those under way.
@Test func anUploadThatWaitedToItsBoundIsToldToComeAgainAndLeavesNothing() async throws {
  struct Refusal: Decodable {
    struct Item: Decodable, Equatable {
      var code: String
      var detail: String
      var meta: Meta
    }
    struct Meta: Decodable, Equatable {
      var retryAfterSeconds: Int

      enum CodingKeys: String, CodingKey {
        case retryAfterSeconds = "retry_after_seconds"
      }
    }
    var errors: [Item]
  }
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    let blobs = folder.appending(path: "blobs")
    try await Store.make(at: path)
    let service = Service(
      store: try await Store(path: path), blobs: Blobs(root: blobs), uploadWaits: .seconds(1))
    let now = Timestamp(rawValue: 1_765_400_000_000_000)
    let routes = Routes(
      service: service, version: "test", callerAddressHeader: nil, reportsStored: {}, clock: { now }
    )
    let (project, _) = try await service.createProject(slug: "shop", now: now)
    let ci = try await service.createToken(
      name: TokenName(rawValue: "release-step"), scope: .ci, now: now)
    func upload() async -> HummingbirdCore.Response {
      var head = HTTPRequest(
        method: .post, scheme: "http", authority: "vigil", path: "\(symbolsPath)?project=shop")
      head.headerFields[.authorization] = "Bearer \(ci)"
      let body = RequestBody(buffer: ByteBuffer(bytes: mappingNamed("0a", "")))
      return await routes.respond(
        to: Request(head: head, body: body),
        on: CallersConnection(channel: NIOAsyncTestingChannel(), from: anyAddress))
    }
    func rows() async throws -> Int {
      try await service.store.read { tx in
        try tx.symbolFiles(project: project.id, ids: [DebugID(kind: .r8Mapping, id: "0a")]).count
      }
    }
    try await whileAReportIsRead(service.readingTurn) {
      let refused = await upload()
      #expect(refused.status == .tooManyRequests)
      #expect(refused.headers[.retryAfter] == "60")
      let said = try JSONDecoder().decode(Refusal.self, from: try await bytes(of: refused))
      #expect(
        said.errors == [
          .init(
            code: "BUSY",
            detail:
              "this symbol file came whole and waited 1 seconds, the most that one waits, for the symbol files before it, of "
              + "other uploads and of crashes, which are read one after another, and nothing of it is stored: run the "
              + "release step again, after meta.retry_after_seconds at the earliest",
            meta: .init(retryAfterSeconds: 60))
        ])
      #expect(try await rows() == 0)
      let left = FileManager.default.enumerator(at: blobs, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }
      #expect((left ?? []).isEmpty)
      try await whileUnderWay(mostUploads, routes.uploads) {}
    }
    #expect(await upload().status == .ok)
    #expect(try await rows() == 1)
    try await service.close()
  }
}
