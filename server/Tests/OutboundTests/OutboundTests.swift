import Foundation
import NIOCore
import NIOPosix
import Outbound
import Synchronization
import Testing

/// What a call looks for is in its URL's query, so an address that gave no answer is named without it.
@Test func anAddressThatDoesNotAnswerIsNamedWithoutTheCallsArguments() throws {
  let url = try #require(
    URL(string: "https://vigil.example.com/api/v1/groups?project=shop&service=a%20customer#x"))
  for (error, words) in [
    (OutboundError.unreachable(url, reason: "refused"), "did not answer: refused"),
    (.timedOut(url, after: .seconds(30)), "did not answer within 30.0 seconds"),
    (.answerTooLarge(url, limit: 7), "answered more than 7 bytes"),
  ] {
    #expect("\(error)" == "https://vigil.example.com/api/v1/groups \(words)")
  }
}

/// A mark that combines with a `?` or a `#` makes another Character of it, and the query is one all the same.
@Test func aURLsQueryGoesWhateverMarkFollowsWhatBeginsIt() {
  for url in ["/logs?\u{301}text=a", "/logs#\u{301}a", "/logs?text=a", "/logs#a", "/logs"] {
    #expect(withoutQuery(url) == "/logs", "\(url)")
  }
}

/// The time of a call that is to end by itself, by an answer or a refusal: a hang alone meets it, however slow the machine.
private let timeOfAHang = Duration.seconds(600)

/// How many connections a listener was given.
private final class Connections: Sendable {
  private let counted = Mutex(0)
  var count: Int { counted.withLock { $0 } }
  func add() { counted.withLock { $0 += 1 } }
}

/// What the listener sends on each connection, once anything of a request came.
private enum Answer {
  /// Nothing: each connection is counted and ended as it comes.
  case hangUp(Connections)
  case whole(ByteBuffer)
  /// `first` at once, and `late` after every test's time limit; the connection stays open.
  case parted(first: ByteBuffer, late: ByteBuffer)

  static func head(_ fields: String) -> ByteBuffer {
    ByteBuffer(string: "HTTP/1.1 200 OK\r\n\(fields)\r\nConnection: close\r\n\r\n")
  }
}

/// Sends the one answer of its connection.
private final class Answering: ChannelInboundHandler {
  typealias InboundIn = ByteBuffer
  typealias OutboundOut = ByteBuffer
  private let answer: Answer
  private var isAnswered = false

  init(_ answer: Answer) {
    self.answer = answer
  }

  func channelActive(context: ChannelHandlerContext) {
    guard case .hangUp(let connections) = answer else { return }
    connections.add()
    context.close(promise: nil)
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !isAnswered else { return }
    isAnswered = true
    switch answer {
    case .hangUp: break
    case .whole(let bytes):
      // a close before the system has taken it all would drop the rest
      context.writeAndFlush(wrapOutboundOut(bytes)).assumeIsolated()
        .whenComplete { _ in context.close(promise: nil) }
    case .parted(let first, let late):
      context.writeAndFlush(wrapOutboundOut(first), promise: nil)
      context.eventLoop.assumeIsolated().scheduleTask(in: .hours(1)) {
        context.writeAndFlush(self.wrapOutboundOut(late), promise: nil)
      }
    }
  }
}

/// Runs `body` with the address of a listener of its own on this machine, which gives each connection `answer`.
private func withListener(_ answer: Answer, _ body: (URL) async throws -> Void) async throws {
  let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
  do {
    let listener = try await ServerBootstrap(group: group)
      .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.addHandler(Answering(answer))
        }
      }
      .bind(host: "127.0.0.1", port: 0).get()
    let port = try #require(listener.localAddress?.port)
    try await body(try #require(URL(string: "http://127.0.0.1:\(port)/asked?for=this")))
  } catch {
    try await group.shutdownGracefully()
    throw error
  }
  // with it the listener closes, and each connection that is open
  try await group.shutdownGracefully()
}

@Test func anAnswerArrivesWholeUpToTheLimitAndNoLongerOne() async throws {
  let sent = Data((0..<300_000).map { UInt8($0 % 251) })
  var bytes = Answer.head("Content-Length: \(sent.count)\r\nX-Said: twice, once")
  bytes.writeBytes(sent)
  try await withListener(.whole(bytes)) { url in
    let answer = try await send(
      OutboundRequest(method: .get, url: url), timeout: timeOfAHang, answerLimit: sent.count)
    #expect(answer.status == 200)
    #expect(answer.header("x-said") == "twice, once")
    #expect(answer.body == sent)
    let refused = await #expect(throws: OutboundError.self) {
      try await send(
        OutboundRequest(method: .get, url: url), timeout: timeOfAHang, answerLimit: sent.count - 1)
    }
    #expect(refused?.description.hasSuffix("answered more than 299999 bytes") == true)
  }
}

/// The time is the whole answer's: one whose head came and whose body does not is late too.
@Test(.timeLimit(.minutes(10))) func anAnswerThatIsNotWholeInItsTimeIsGivenUp() async throws {
  let head = Answer.head("Content-Length: 1")
  let last = ByteBuffer(string: "x")
  for (first, late) in [
    (ByteBuffer(), ByteBuffer(bytes: Array(head.readableBytesView) + last.readableBytesView)),
    (head, last),
  ] {
    try await withListener(.parted(first: first, late: late)) { url in
      let refused = await #expect(throws: OutboundError.self) {
        try await send(OutboundRequest(method: .get, url: url), timeout: .milliseconds(200))
      }
      #expect(
        refused?.description
          == "http://127.0.0.1:\(url.port ?? 0)/asked did not answer within 0.2 seconds")
    }
  }
}

/// `localhost` is ::1 and 127.0.0.1, and nobody listens on the first: the refusal of one address is no failure of the call while
/// another is left. A machine whose `localhost` is 127.0.0.1 alone has no such address, and this holds nothing there.
@Test func aNameOfWhichOneAddressRefusesIsReachedByAnother() async throws {
  var bytes = Answer.head("Content-Length: 1")
  bytes.writeString("x")
  try await withListener(.whole(bytes)) { url in
    let named = try #require(URL(string: "http://localhost:\(url.port ?? 0)/asked"))
    let answer = try await send(OutboundRequest(method: .get, url: named), timeout: timeOfAHang)
    #expect(answer.body == Data("x".utf8))
  }
}

@Test func anAddressWhereNobodyListensIsToldByWhyItCouldNotBeReached() async throws {
  // a port that the system hands to no program that asks for a free one, so no test beside this one listens there
  let url = try #require(URL(string: "http://127.0.0.1:1/asked"))
  let refused = await #expect(throws: OutboundError.self) {
    try await send(OutboundRequest(method: .get, url: url), timeout: timeOfAHang)
  }
  guard case .unreachable(url, let reason) = refused else {
    Issue.record("found \(String(describing: refused)); wanted unreachable, with its reason")
    return
  }
  #expect(reason.contains("refused"), "\(reason)")
}

/// The first connection that fails ends the call: a client that tries again does so for as long as it gives a connection to
/// come about, and then names the same reason. Each try here is a connection whose TLS fails, as a refused one is seen by
/// nobody.
@Test func aConnectionThatFailsIsTriedOnce() async throws {
  let connections = Connections()
  try await withListener(.hangUp(connections)) { url in
    let secure = try #require(URL(string: "https://127.0.0.1:\(url.port ?? 0)/asked"))
    let refused = await #expect(throws: OutboundError.self) {
      try await send(OutboundRequest(method: .get, url: secure), timeout: timeOfAHang)
    }
    guard case .unreachable = refused else {
      Issue.record("found \(String(describing: refused)); wanted unreachable")
      return
    }
  }
  #expect(connections.count == 1)
}

@Test func anAnswerPastItsLimitIsGivenUpInItsMidst() async throws {
  // it has no end that is known, and no more of it comes
  var part = Answer.head("Content-Type: text/plain")
  part.writeRepeatingByte(120, count: 1 << 20)
  try await withListener(.parted(first: part, late: ByteBuffer())) { url in
    let refused = await #expect(throws: OutboundError.self) {
      try await send(
        OutboundRequest(method: .get, url: url), timeout: timeOfAHang, answerLimit: 100_000)
    }
    #expect(
      refused?.description
        == "http://127.0.0.1:\(url.port ?? 0)/asked answered more than 100000 bytes")
  }
}
