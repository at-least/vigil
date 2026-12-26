import Domain
import Hummingbird
import HummingbirdCore
import Ingest
import Journal
import NIOCore
import NIOHTTPTypes

/// How long a connection stays open while nothing comes on it and places are free: with no request on it, with a head that does not end,
/// or with an answer that is made, as Hummingbird counts a request as over once its answer is written into the channel. So this is also
/// the time that a caller has to take its answer in. It is past the 2 minutes for which
/// Caddy, by its default (`keepalive` of its `reverse_proxy`), keeps a connection to vigil open to send another request on.
/// Were vigil's the shorter, Caddy would at times send a request on a connection that vigil is closing, and would answer a
/// POST with a 502, as it repeats none. A proxy that keeps one longer is given a shorter `keepalive`. Where fewer than
/// `placesKept` places are free, one that is silent for `stillFor` is closed for the next caller all the same: Caddy keeps few such (32 to
/// one server, by its default) and sends on the newest first, where the one that is silent longest is closed first, and a
/// 502, on which an SDK sends its batch again, is less than a caller that finds no place.
let idleTimeout: TimeAmount = .minutes(3)

/// The most connections open at once, but for up to three more, as NIO accepts four at a time. Past it vigil accepts none: a
/// caller's waits in the system's queue until one closes, which has the listening socket take the next. From `placesKept` before it on,
/// connections give way (`OpenConnections`). Those whose request is being read or answered do not: the bodies that the
/// shares read (`leastBytesHeld`), the uploads (`mostUploads`) and the calls of `/health` that wait for the writer
/// (`mostWaitingForHealth`) hold fewer than there are, and a body gives way by `BodyRoom`'s rule. It is under 1,024, the files a systemd service may have open where its unit
/// says nothing, less what the database and the bodies' files take. A guess, measured on no server.
let maxConnections = 768

/// Holds the open connections to `most`, and says in the journal when they reach it. The listening socket owns the one value.
struct ConnectionsTaken: AvailableConnectionsDelegate {
  let most: Int
  let clock: @Sendable () -> Timestamp
  private var open = 0
  private var reached = RefusalTally()

  init(most: Int, clock: @escaping @Sendable () -> Timestamp) {
    self.most = most
    self.clock = clock
  }

  mutating func connectionOpened() {
    open += 1
    guard open == most, let times = reached.count(at: clock().rawValue / 1_000_000) else {
      return
    }
    journal(ConnectionsFull(connections: most, times: times))
  }

  mutating func connectionClosed() {
    open -= 1
  }

  func isAcceptingNewConnections() -> Bool {
    open < most
  }
}

/// One line a second at most.
struct ConnectionsFull: JournalEvent {
  var level: JournalLevel { .warning }
  var msg = "serve: connections full"
  /// How many are open, the most there may be.
  var connections: Int
  /// How often they came to that many since the line before this one, this time among them.
  var times: Int
}

/// The bytes a second that a body brings at the least, over each `bodyStretch`: a few times under what GPRS, the slowest
/// network of a phone, sends (20 to 40 kbit/s). A guess, measured on no phone.
let leastBodyBytesPerSecond = 1 << 10

/// The stretch of time over which `leastBodyBytesPerSecond` is asked of a body, so a phone may lose its network for a
/// moment. A body that vigil does not come to read for as long (its key waits for the database) ends so too, and is sent
/// again. It is also all that is left to a body that a stop meets, and to what still comes of one that is answered already:
/// a third of the unit's `TimeoutStopSec` (deploy/vigil.service), so a stop ends with time for the answer. A guess, measured
/// on no phone.
let bodyStretch: TimeAmount = .seconds(15)

/// The most time for a whole body, whatever it brings, so a slow one gives its room back. A guess, measured on no phone,
/// between two costs. The longer it is, the longer a slow body keeps its connection, and its room where no other asks for it. The shorter, the more
/// phones it shuts out: a batch at its limit, which the Swift SDK sends plain, comes within it at 70 kbit/s. An SDK sends its
/// oldest batch first and no other while that one fails, so a phone whose network never brings the oldest one in this time
/// sends none of those behind it either, and past its queue's limit the SDK deletes some of them.
///
/// A symbol file, which may be large, has a longer one, `wholeUploadTime`.
let wholeBodyTime: TimeAmount = .minutes(10)

/// The same of a symbol file, which takes no room of a share but holds one of the `mostUploads` places, which every project's
/// release steps share: at `leastBodyBytesPerSecond` alone one at `symbolFileLimitBytes` would hold its place for almost six
/// days. A file at that limit comes within this time at 1.2 Mbit/s, 142 KiB a second. A guess, measured on no build machine.
let wholeUploadTime: TimeAmount = .hours(1)

/// The time within which a body sent to `path` has to be whole. That of `/v1/batches` has none: a build that sends there takes a
/// connection that is closed in the body's midst as a send that failed, and sends the batch for ever, while the answer it is
/// to read drops it; the room it holds is taken from nobody who has a key.
private func wholeTime(ofBodyTo path: String) -> TimeAmount? {
  switch path {
  case symbolsPath: wholeUploadTime
  case oldFormatPath: nil
  default: wholeBodyTime
  }
}

/// What a request's body ends with where it did not come in its time.
struct BodyTooSlow: Error {}

/// What a request's body ends with where it gave way to another (`BodyRoom`).
struct BodyGivesWay: Error {}

/// The connection that a request came on.
struct CallersConnection: Sendable {
  let channel: any Channel
  /// The address it comes from, read as it was accepted (`AcceptedConnection`): the channel forgets it once the connection is closed,
  /// which a caller may do while its call is answered.
  let from: SocketAddress

  /// Ends the body of the request that is being answered, and has the connection close behind its answer: `BodyTime` does it.
  /// It is done before anything that is written after this call.
  func endTheBody() {
    channel.pipeline.fireUserInboundEventTriggered(BodyGivesWay())
  }
}

/// A connection's time of the bodies sent on it, owned by the connection and touched on its event loop alone. A body that brings
/// fewer than `leastBodyBytesPerSecond` in a stretch, or is not whole within its route's time (`wholeTime`), is ended: whoever reads it is
/// told `BodyTooSlow`, and the connection closes behind the answer. What still comes of a body once its request is answered, which Hummingbird reads on to its end,
/// has one stretch, whatever it brings, and so has every body once the server stops.
final class BodyTime: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPRequestPart
  typealias InboundOut = HTTPRequestPart
  typealias OutboundIn = HTTPResponsePart
  typealias OutboundOut = HTTPResponsePart

  /// The requests whose head came and those answered: with pipelining an answer may be of one before the body that comes.
  private var requests = 0
  private var answers = 0
  /// Whether the newest request's body has not ended.
  private var isBodyComing = false
  /// The bytes of it that this stretch brought.
  private var arrived = 0
  private var isLastStretch = false
  private var isStopping = false
  /// The answer behind which the connection closes, as the body of its request was ended: 1 for the first on the connection.
  private var last: Int?
  private var stretch: Scheduled<Void>?
  /// The end of the newest body's whole time, where it has one.
  private var whole: Scheduled<Void>?

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    switch unwrapInboundIn(data) {
    case .head(let request):
      requests += 1
      isBodyComing = true
      isLastStretch = isStopping
      beginStretch(context)
      whole?.cancel()
      if let time = wholeTime(ofBodyTo: URI(request.path ?? "/").path) {
        whole = context.eventLoop.assumeIsolated().scheduleTask(in: time) {
          self.endBody(context)
        }
      }
    case .body(let part):
      arrived += part.readableBytes
    case .end:
      isBodyComing = false
      endTimes()
    }
    context.fireChannelRead(data)
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    guard case .end = unwrapOutboundIn(data) else {
      context.write(data, promise: promise)
      return
    }
    answers += 1
    if answers == last {
      context.writeAndFlush(data, promise: promise)
      context.close(promise: nil)
      return
    }
    guard answers == requests else {
      context.write(data, promise: promise)
      return
    }
    if isBodyComing {
      isLastStretch = true
      whole?.cancel()
      beginStretch(context)
    }
    context.write(data, promise: promise)
  }

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    if event is BodyGivesWay {
      // the request that is being answered, which with pipelining may not be the newest
      last = answers + 1
      if last == requests, isBodyComing {
        endTimes()
        context.fireErrorCaught(BodyGivesWay())
      }
      return
    }
    if event is ChannelShouldQuiesceEvent {
      isStopping = true
      if isBodyComing, !isLastStretch {
        isLastStretch = true
        beginStretch(context)
      }
    }
    context.fireUserInboundEventTriggered(event)
  }

  func channelInactive(context: ChannelHandlerContext) {
    endTimes()
    context.fireChannelInactive()
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    endTimes()
  }

  private func endTimes() {
    stretch?.cancel()
    whole?.cancel()
  }

  private func beginStretch(_ context: ChannelHandlerContext) {
    stretch?.cancel()
    arrived = 0
    stretch = context.eventLoop.assumeIsolated().scheduleTask(in: bodyStretch) {
      self.endStretch(context)
    }
  }

  private func endStretch(_ context: ChannelHandlerContext) {
    let least = Int(bodyStretch.nanoseconds / 1_000_000_000) * leastBodyBytesPerSecond
    guard isLastStretch || arrived < least else {
      beginStretch(context)
      return
    }
    endBody(context)
  }

  private func endBody(_ context: ChannelHandlerContext) {
    endTimes()
    guard answers < requests else {
      context.close(promise: nil)
      return
    }
    last = requests
    context.fireErrorCaught(BodyTooSlow())
  }
}

/// How `listen` sets up each connection.
func channelConfiguration(idleTimeout: TimeAmount) -> HTTP1Channel.Configuration {
  // the handlers are made anew for each connection: the argument is a closure
  HTTP1Channel.Configuration(
    additionalChannelHandlers: [BodyTime(), AnswerWatch()], idleTimeout: idleTimeout)
}
