#if os(Linux)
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

  /// The disk takes no more of a symbol file in its midst: that is a failure of the server's, answered 500 with its cause in the
  /// journal, and no body that its caller cut off, which a 408 would tell the release step.
  @Test func aSymbolFileThatTheDiskDoesNotTakeIsAnswered500AndJournaledWithItsCause() async throws {
    try await withFolder { folder in
      let ran = await #expect(
        processExitsWith: .success, observing: [\.standardOutputContent]
      ) { [folder = folder as URL] in
        let path = folder.appending(path: "vigil.db").path
        try await Store.make(at: path)
        let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
        let now = Timestamp(rawValue: 1_765_400_000_000_000)
        let routes = Routes(
          service: service, version: "test", callerAddressHeader: nil, reportsStored: {},
          clock: { now })
        _ = try await service.createProject(slug: "shop", now: now)
        let ci = try await service.createToken(
          name: TokenName(rawValue: "release-step"), scope: .ci, now: now)
        // no file of this process may be longer, as on a full disk: the database's are shorter by far
        let most = 8 << 20
        signal(SIGXFSZ, SIG_IGN)
        var limit = rlimit(rlim_cur: rlim_t(most), rlim_max: rlim_t(most))
        try #require(unsafe setrlimit(__rlimit_resource_t(RLIMIT_FSIZE.rawValue), &limit) == 0)
        var head = HTTPRequest(
          method: .post, scheme: "http", authority: "vigil", path: "\(symbolsPath)?project=shop")
        head.headerFields[.authorization] = "Bearer \(ci)"
        let body = ByteBuffer(repeating: UInt8(ascii: "a"), count: most + 1)
        let answer = await routes.respond(
          to: Request(head: head, body: RequestBody(buffer: body)),
          on: CallersConnection(channel: NIOAsyncTestingChannel(), from: anyAddress))
        #expect(answer.status == .internalServerError)
      }
      let journal = String(decoding: ran?.standardOutputContent ?? [], as: UTF8.self)
        .split(separator: "\n").filter { $0.contains(#""msg":""#) }
      #expect(journal.count == 1, "\(journal)")
      for part in [#""msg":"api: unexpected""#, #""path":"/api/v1/symbols""#, "File too large"] {
        #expect(journal.first?.contains(part) == true, "\(journal)")
      }
    }
  }
#endif
