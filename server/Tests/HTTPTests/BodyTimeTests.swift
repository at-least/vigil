import Foundation
import HTTPTypes
import HummingbirdCore
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
import Testing

@testable import HTTP

/// What reads the connection's requests after `BodyTime`: how each body ended for it.
private final class Reader: ChannelInboundHandler {
  typealias InboundIn = HTTPRequestPart
  var ends = 0
  var tooSlow = 0
  var gaveWay = 0

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    if case .end = unwrapInboundIn(data) {
      ends += 1
    }
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    if error is BodyTooSlow {
      tooSlow += 1
    }
    if error is BodyGivesWay {
      gaveWay += 1
    }
  }
}

/// The time that went on at a connection.
private final class Passed {
  var time = TimeAmount.zero
}

/// One connection, whose time goes on as the test says.
private struct Connection {
  let channel = EmbeddedChannel()
  let reader = Reader()
  let passed = Passed()

  init() throws {
    try channel.pipeline.syncOperations.addHandlers([BodyTime(), reader])
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
  }

  func head(_ path: String = "/mcp") throws {
    try channel.writeInbound(
      HTTPRequestPart.head(
        HTTPRequest(method: .post, scheme: "http", authority: "vigil", path: path)))
  }

  func body(_ bytes: Int) throws {
    try channel.writeInbound(HTTPRequestPart.body(ByteBuffer(repeating: 0, count: bytes)))
  }

  func end() throws {
    try channel.writeInbound(HTTPRequestPart.end(nil))
  }

  func answer() throws {
    try channel.writeOutbound(HTTPResponsePart.head(HTTPResponse(status: .ok)))
    try channel.writeOutbound(HTTPResponsePart.end(nil))
  }

  func pass(_ time: TimeAmount) {
    channel.embeddedEventLoop.advanceTime(by: time)
    passed.time = passed.time + time
  }
}

private let leastOfAStretch = Int(bodyStretch.nanoseconds / 1_000_000_000) * leastBodyBytesPerSecond
private let aMoment = TimeAmount.milliseconds(1)

@Test(arguments: [0, leastOfAStretch - 1])
func aBodyThatBringsTooLittleInAStretchIsEndedAndItsConnectionClosesBehindTheAnswer(bytes: Int)
  throws
{
  let connection = try Connection()
  try connection.head()
  try connection.body(bytes)
  connection.pass(bodyStretch - aMoment)
  #expect(connection.reader.tooSlow == 0)
  connection.pass(aMoment)
  #expect(connection.reader.tooSlow == 1)
  // still open: whoever read the body answers it
  #expect(connection.channel.isActive)
  try connection.answer()
  #expect(!connection.channel.isActive)
}

@Test func aBodyThatGivesWayIsEndedAndItsConnectionClosesBehindTheAnswer() throws {
  let connection = try Connection()
  try connection.head()
  try connection.body(1)
  CallersConnection(channel: connection.channel, from: anyAddress).endTheBody()
  #expect(connection.reader.gaveWay == 1)
  #expect(connection.channel.isActive)
  connection.pass(wholeBodyTime)
  #expect(connection.reader.tooSlow == 0)
  try connection.answer()
  #expect(!connection.channel.isActive)
}

/// What ends a body comes from another thread, and may meet the next request's: that one's is not ended, and the connection closes
/// behind the answer of the one meant.
@Test func whatEndsABodyThatIsWholeByNowEndsNoneOfTheNextRequest() throws {
  let connection = try Connection()
  try connection.head()
  try connection.end()
  try connection.head()
  CallersConnection(channel: connection.channel, from: anyAddress).endTheBody()
  #expect(connection.reader.gaveWay == 0)
  #expect(connection.channel.isActive)
  try connection.answer()
  #expect(!connection.channel.isActive)
}

/// A body is whole within its whole time, however much it brings, so none holds its room for longer, nor a symbol file its
/// place.
@Test(arguments: [("/mcp", wholeBodyTime), ("/api/v1/symbols?project=shop", wholeUploadTime)])
func aBodyIsEndedAtItsWholeTimeHoweverMuchItBrings(_ path: String, _ wholeTime: TimeAmount) throws {
  let connection = try Connection()
  try connection.head(path)
  while connection.passed.time + bodyStretch < wholeTime {
    try connection.body(leastOfAStretch * 10)
    connection.pass(bodyStretch)
  }
  try connection.body(leastOfAStretch * 10)
  connection.pass(wholeTime - connection.passed.time - aMoment)
  #expect(connection.reader.tooSlow == 0)
  connection.pass(aMoment)
  #expect(connection.reader.tooSlow == 1)
  #expect(connection.channel.isActive)
  try connection.answer()
  #expect(!connection.channel.isActive)
}

/// The same line would end a large symbol file the same way each time.
@Test func whoSendsTooSlowlyIsToldWhatDoesNotEndSoAgain() {
  let said = APIError(.tooSlow(read: 7), pastLimit: "").detail
  #expect(
    said.hasSuffix(
      "send the request again, and a symbol file that this line does not bring within that time from a faster one"
    ),
    "\(said)")
}

/// The next body on the connection has a whole time of its own: each lasts for more than half of one, so that of the first
/// would end within the second.
@Test func aBodyThatEndedInItsWholeTimeLeavesTheNextItsOwn() throws {
  let connection = try Connection()
  for _ in 0..<3 {
    try connection.head()
    let began = connection.passed.time
    while (connection.passed.time - began) * 2 <= wholeBodyTime {
      try connection.body(leastOfAStretch)
      connection.pass(bodyStretch)
    }
    try connection.end()
    try connection.answer()
    connection.pass(bodyStretch)
  }
  #expect(connection.channel.isActive)
  #expect(connection.reader.tooSlow == 0)
}

/// An old build whose connection is closed sends its batch for ever: it may take as long as it likes at the least rate, and is
/// ended where it stalls.
@Test func aBodyWithNoWholeTimeHasTheLeastRateAloneAndIsEndedWhereItStalls() throws {
  let connection = try Connection()
  try connection.head("/v1/batches")
  while connection.passed.time <= wholeUploadTime * 2 {
    try connection.body(leastOfAStretch)
    connection.pass(bodyStretch)
  }
  #expect(connection.reader.tooSlow == 0)
  connection.pass(bodyStretch)
  #expect(connection.reader.tooSlow == 1)
}

@Test func aBodyThatEndedHasNoTime() throws {
  let connection = try Connection()
  try connection.head()
  try connection.end()
  // the answer takes long to make
  connection.pass(wholeBodyTime)
  #expect(connection.reader.tooSlow == 0)
  try connection.answer()
  #expect(connection.channel.isActive)
  connection.pass(wholeBodyTime)
  #expect(connection.channel.isActive)
}

@Test func whatStillComesOfAnAnsweredBodyHasOneStretchHoweverMuchItBrings() throws {
  let connection = try Connection()
  try connection.head()
  try connection.answer()
  #expect(connection.channel.isActive)
  try connection.body(leastOfAStretch * 10)
  connection.pass(bodyStretch - aMoment)
  #expect(connection.channel.isActive)
  connection.pass(aMoment)
  #expect(!connection.channel.isActive)
  #expect(connection.reader.tooSlow == 0)
}

/// An answer given just before the body's whole time is over is read by a caller that still sends: the stretch is whole.
@Test func whatStillComesOfABodyAnsweredLateHasItsStretchPastTheWholeTime() throws {
  let connection = try Connection()
  try connection.head()
  while connection.passed.time + bodyStretch < wholeBodyTime {
    try connection.body(leastOfAStretch)
    connection.pass(bodyStretch)
  }
  try connection.body(leastOfAStretch)
  connection.pass(wholeBodyTime - connection.passed.time - aMoment)
  try connection.answer()
  connection.pass(bodyStretch - aMoment)
  #expect(connection.channel.isActive)
  connection.pass(aMoment)
  #expect(!connection.channel.isActive)
  #expect(connection.reader.tooSlow == 0)
}

/// Its connection takes the next request, whose body has its own time.
@Test func anAnsweredBodyThatEndsInItsStretchKeepsItsConnection() throws {
  let connection = try Connection()
  try connection.head()
  try connection.answer()
  try connection.end()
  connection.pass(bodyStretch)
  #expect(connection.channel.isActive)
  try connection.head()
  connection.pass(bodyStretch)
  #expect(connection.reader.tooSlow == 1)
}

/// Pipelined: the answer to the first request says nothing of the second's body.
@Test func theAnswerToTheRequestBeforeABodyLeavesItsTime() throws {
  let connection = try Connection()
  try connection.head()
  try connection.end()
  try connection.head()
  try connection.answer()
  for _ in 0..<3 {
    try connection.body(leastOfAStretch)
    connection.pass(bodyStretch)
  }
  #expect(connection.channel.isActive)
  #expect(connection.reader.tooSlow == 0)
}

@Test func aStopLeavesABodyOneStretchHoweverMuchItBrings() throws {
  let connection = try Connection()
  try connection.head()
  connection.pass(bodyStretch - aMoment)
  connection.channel.pipeline.fireUserInboundEventTriggered(ChannelShouldQuiesceEvent())
  try connection.body(leastOfAStretch * 10)
  connection.pass(bodyStretch - aMoment)
  #expect(connection.reader.tooSlow == 0)
  connection.pass(aMoment)
  #expect(connection.reader.tooSlow == 1)
}

/// What `listen` gives each connection: a time of its own for the bodies on it, and the idle time.
@Test func eachConnectionHasABodyTimeOfItsOwnAndTheIdleTime() throws {
  let configuration = channelConfiguration(idleTimeout: idleTimeout)
  #expect(configuration.idleTimeout == idleTimeout)
  let handlers = [configuration, configuration].map {
    $0.additionalChannelHandlers().compactMap { $0 as? BodyTime }
  }
  #expect(handlers.map(\.count) == [1, 1])
  #expect(handlers[0].first !== handlers[1].first)
}

/// Caddy keeps a connection to vigil open for 2 minutes by its default, and sends a POST that vigil closes on no second time.
@Test func aConnectionWithNoRequestStaysOpenLongerThanCaddyUsesIt() {
  #expect(idleTimeout > .minutes(2))
}

/// The unit's `TimeoutStopSec` is the box's: a stop ends within it with time left for the answers.
@Test func theStretchIsAThirdOfWhatSystemdWaitsForAStop() throws {
  let unit = try String(
    contentsOf: URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../../../deploy/vigil.service"), encoding: .utf8)
  let waits = try #require(unit.firstMatch(of: /\nTimeoutStopSec=([0-9]+)s\n/)?.1)
  #expect(Int64(waits).map { TimeAmount.seconds($0) } == bodyStretch * 3)
}

/// journald drops whichever lines come past the unit's rate, so that is far above what the bound of the calls' lines lets through:
/// a hundred kinds of them at their bound at once.
@Test func theUnitsRateOfLinesIsFarAboveTheBoundOfTheCallsLines() throws {
  let unit = try String(
    contentsOf: URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../../../deploy/vigil.service"), encoding: .utf8)
  let seconds = try #require(unit.firstMatch(of: /\nLogRateLimitIntervalSec=([0-9]+)s\n/)?.1)
  let lines = try #require(unit.firstMatch(of: /\nLogRateLimitBurst=([0-9]+)\n/)?.1)
  let perSecond = try #require(Int(lines)) / #require(Int(seconds))
  #expect(perSecond >= 100 * linesOfAKindPerSecond)
}
