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

@testable import HTTP
@testable import Service

/// The door knows by the key whose server it refuses, and where the database fails before the key is read it knows nobody's.
@Test(arguments: [false, true])
func aServersRefusedCallIsAnAbsenceOfItsProject(failsBeforeItsKeyIsRead: Bool) async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    let lever = folder.appending(path: "database-fails")
    try await Store.make(at: path)
    let service = Service(
      store: try await Store(path: path, failingWhileFileAt: lever.path), blobs: Blobs(root: folder)
    )
    let now = Timestamp(rawValue: 1_765_400_000_000_000)
    // the first look of a database knows of no time before it
    _ = try await service.lookEachMinute(now: now, isTheFirst: true, wentOn: {})
    _ = try await service.createProject(slug: "shop", now: now)
    _ = try await service.createProject(slug: "bakery", now: now)
    let key = try await service.createKey(slug: "bakery", kind: .server, now: now)
    let routes = Routes(
      service: service, version: "test", callerAddressHeader: nil, reportsStored: {},
      clock: { now })
    var head = HTTPRequest(
      method: .post, scheme: "http", authority: "vigil", path: sendServerBatchPath)
    head.headerFields[.authorization] = "Bearer \(key)"
    func status() async -> Int {
      let request = Request(head: head, body: RequestBody(buffer: ByteBuffer(string: "{}")))
      return await routes.respond(
        to: request, on: CallersConnection(channel: NIOAsyncTestingChannel(), from: anyAddress)
      ).status.code
    }
    if failsBeforeItsKeyIsRead {
      try Data("all".utf8).write(to: lever)
      #expect(await status() >= 500)
      try FileManager.default.removeItem(at: lever)
    } else {
      // a body that is no batch is answered 400 where the call is admitted
      for _ in 0..<callsPerProjectPerSecond { #expect(await status() == 400) }
      #expect(await status() == 429)
    }
    let look = try await service.lookEachMinute(now: now, isTheFirst: false, wentOn: {})
    #expect(
      look.absences == [
        ServersNotHeard(
          project: failsBeforeItsKeyIsRead ? nil : "bakery", time: Absence(from: now, to: now))
      ])
    try await service.close()
  }
}
