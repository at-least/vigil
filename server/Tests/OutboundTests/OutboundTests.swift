import Foundation
import NIOCore
import NIOPosix
import Outbound
import Testing

/// What a call looks for is in its URL's query, so an address that gave no answer is named without it.
@Test func anAddressThatDoesNotAnswerIsNamedWithoutTheCallsArguments() throws {
  let url = try #require(
    URL(string: "https://vigil.example.com/api/v1/logs?project=shop&text=a%20customer#x"))
  for (error, words) in [
    (OutboundError.unreachable(url, reason: "refused"), "did not answer: refused"),
    (.timedOut(url, after: .seconds(30)), "did not answer within 30.0 seconds"),
    (.answerTooLarge(url, limit: 7), "answered more than 7 bytes"),
  ] {
    #expect("\(error)" == "https://vigil.example.com/api/v1/logs \(words)")
  }
}

/// What the listener sends on each connection, once anything of a request came.
private enum Answer {
  case whole(ByteBuffer)
  /// Long after the test's own time for it.
  case late
  /// Its body goes on until the caller closes.
  case withoutEnd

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

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !isAnswered else { return }
    isAnswered = true
    switch answer {
    case .whole(let bytes):
      // a close before the system has taken it all would drop the rest
      context.writeAndFlush(wrapOutboundOut(bytes)).assumeIsolated()
        .whenComplete { _ in context.close(promise: nil) }
    case .late:
      let late = Answer.head("Content-Length: 0")
      context.eventLoop.assumeIsolated().scheduleTask(in: .seconds(20)) {
        context.writeAndFlush(self.wrapOutboundOut(late), promise: nil)
      }
    case .withoutEnd:
      context.write(wrapOutboundOut(Answer.head("Content-Type: text/plain")), promise: nil)
      sendOn(context)
    }
  }

  /// The next part once the one before it is with the system, so the listener holds one at a time.
  private func sendOn(_ context: ChannelHandlerContext) {
    context.writeAndFlush(wrapOutboundOut(ByteBuffer(repeating: 120, count: 1 << 14)))
      .assumeIsolated().whenSuccess { self.sendOn(context) }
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
      OutboundRequest(method: .get, url: url), timeout: .seconds(10), answerLimit: sent.count)
    #expect(answer.status == 200)
    #expect(answer.header("x-said") == "twice, once")
    #expect(answer.body == sent)
    let refused = await #expect(throws: OutboundError.self) {
      try await send(
        OutboundRequest(method: .get, url: url), timeout: .seconds(10), answerLimit: sent.count - 1)
    }
    #expect(refused?.description.hasSuffix("answered more than 299999 bytes") == true)
  }
}

@Test func anAnswerThatDoesNotComeInItsTimeIsGivenUp() async throws {
  try await withListener(.late) { url in
    let refused = await #expect(throws: OutboundError.self) {
      try await send(OutboundRequest(method: .get, url: url), timeout: .milliseconds(200))
    }
    #expect(
      refused?.description
        == "http://127.0.0.1:\(url.port ?? 0)/asked did not answer within 0.2 seconds")
  }
}

@Test func anAnswerPastItsLimitIsGivenUpInItsMidst() async throws {
  try await withListener(.withoutEnd) { url in
    let refused = await #expect(throws: OutboundError.self) {
      try await send(
        OutboundRequest(method: .get, url: url), timeout: .seconds(10), answerLimit: 100_000)
    }
    #expect(
      refused?.description
        == "http://127.0.0.1:\(url.port ?? 0)/asked answered more than 100000 bytes")
  }
}
