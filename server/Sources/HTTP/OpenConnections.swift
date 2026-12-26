import Domain
import Hummingbird
import HummingbirdCore
import Ingest
import Journal
import Logging
import NIOCore
import NIOHTTPTypes
import Synchronization

/// The places of `maxConnections` that vigil keeps free, by having connections give way: a call that comes is accepted at once,
/// and the system's queue holds it only while more than these came together. A guess, measured on no server.
let placesKept = 32

/// How long nothing happens on a connection before it is of the first that give way: no request came, or the system took nothing
/// of its answer. A guess, of what a caller that takes its answer never pauses for.
let stillFor: Duration = .seconds(2)

/// How often a connection whose answer is under way counts what was taken of it.
let lookAgain: TimeAmount = .seconds(1)

/// How long the server waits after each round in which it asked the open connections what they do and had some give way
/// (`OpenConnections.keepPlaces`), so that whoever opens connection after connection cannot keep it at that. A round with all
/// `maxConnections` open takes 2 to 9 ms, 0.3 of them the choice, and frees `placesKept` places and those that came meanwhile: so some 1,000 callers
/// have a place in a second, whoever opens as many takes under half of a processor, and with no wait it was 5,000 and one and a
/// half: measured on a desktop of 24 processors, the code optimized, by callers that each ask for an unknown path every second.
let roundEvery: Duration = .milliseconds(20)

/// What an open connection does, but for one whose request is being read or being answered, which gives way to none. One whose
/// caller sent that request before the system had taken the answer before is `answering`, by what is taken of that one.
enum ConnectionState: Equatable {
  /// Every request on it was answered, or none came, and the system took all of the answers.
  case silent(since: ContinuousClock.Instant)
  /// The system has not taken all of an answer; `takenAt` is when it last took some, or when the answer began.
  case answering(takenAt: ContinuousClock.Instant, pace: Pace)
}

/// The requests and answers of one connection, as its event loop sees them go by.
struct AnswersUnderWay {
  /// The heads of the requests that came, and of the answers that were written.
  private var requests = 0
  private var answers = 0
  /// The bytes of the answers that the system had not taken when they were last looked at.
  private var left = 0
  private var movedAt: ContinuousClock.Instant
  private var pace: Pace

  init(openedAt now: ContinuousClock.Instant) {
    movedAt = now
    pace = Pace(began: now)
  }

  mutating func requestCame() {
    requests += 1
  }

  mutating func answerBegan(at now: ContinuousClock.Instant) {
    answers += 1
    // one that is asked for before the last was taken goes on with that one's pace
    if left == 0 { pace = Pace(began: now) }
    movedAt = now
  }

  /// Sees what the system has yet to take.
  mutating func look(left now: Int, at time: ContinuousClock.Instant) {
    if now < left {
      pace.count(left - now, at: time)
      movedAt = time
    }
    left = now
  }

  /// The connection as it is at `time`, with `left` of its answers for the system to take. Nil of one that may not give way, as a
  /// request on it is being read or answered and nothing is left of an answer before.
  mutating func seen(as number: Int, left: Int, at time: ContinuousClock.Instant)
    -> SeenConnection?
  {
    look(left: left, at: time)
    return state.map {
      SeenConnection(number: number, requests: requests, state: $0)
    }
  }

  /// Whether the connection does at `time` what it was `chosen` for. One that is slow does until its caller has taken all that
  /// was left, which begins its pace anew: the bytes taken since are what a slow one takes, and they would else spare it, as
  /// would a request that its caller sends, or an answer that begins, before that. Any other does where nothing came and
  /// nothing was taken since.
  mutating func doesStill(_ chosen: GivesWay, left: Int, at time: ContinuousClock.Instant)
    -> Bool
  {
    look(left: left, at: time)
    let seen = chosen.connection
    if chosen.isSlow {
      guard case .answering(_, let pace) = state, case .answering(_, let seenPace) = seen.state
      else { return false }
      return pace.began == seenPace.began
    }
    return requests == seen.requests && state == seen.state
  }

  /// As of the last look: whoever asks for it looks first (`seen`, `doesStill`).
  private var state: ConnectionState? {
    if left > 0 { return .answering(takenAt: movedAt, pace: pace) }
    return answers >= requests ? .silent(since: movedAt) : nil
  }
}

/// Sees the requests and answers of its connection go by, on the connection's event loop, and what the system took of a large
/// answer meanwhile: that one is written whole, and what is left of it is looked at each `lookAgain`, for its pace, and whenever
/// the connection is asked what it does.
final class AnswerWatch: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPRequestPart
  typealias InboundOut = HTTPRequestPart
  typealias OutboundIn = HTTPResponsePart
  typealias OutboundOut = HTTPResponsePart

  private var answers = AnswersUnderWay(openedAt: .now)
  private var nextLook: Scheduled<Void>?

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    if case .head = unwrapInboundIn(data) { answers.requestCame() }
    context.fireChannelRead(data)
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    if case .head(let head) = unwrapOutboundIn(data), head.status.kind != .informational {
      look(context)
      answers.answerBegan(at: .now)
    }
    context.write(data, promise: promise)
  }

  func flush(context: ChannelHandlerContext) {
    context.flush()
    look(context)
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    nextLook?.cancel()
  }

  /// `AnswersUnderWay.seen`, at this moment.
  static func seen(_ channel: any Channel, as number: Int) -> SeenConnection? {
    guard let (watch, left) = now(channel) else { return nil }
    return watch.answers.seen(as: number, left: left, at: .now)
  }

  /// Closes the channel where it does still what it was `chosen` for, and answers whether it did.
  static func close(_ channel: any Channel, chosen: GivesWay) -> Bool {
    guard let (watch, left) = now(channel), watch.answers.doesStill(chosen, left: left, at: .now)
    else { return false }
    channel.close(promise: nil)
    return true
  }

  /// The channel's own handler, and what is left of its answers; nil of a channel that is closed.
  private static func now(_ channel: any Channel) -> (AnswerWatch, left: Int)? {
    guard let watch = try? channel.pipeline.syncOperations.handler(type: AnswerWatch.self),
      let left = bytesLeft(channel)
    else { return nil }
    return (watch, left)
  }

  /// Nil of a channel that is closed.
  private static func bytesLeft(_ channel: any Channel) -> Int? {
    try? channel.syncOptions?.getOption(.bufferedWritableBytes)
  }

  private func look(_ context: ChannelHandlerContext) {
    guard let left = Self.bytesLeft(context.channel) else { return }
    answers.look(left: left, at: .now)
    guard left > 0, nextLook == nil else { return }
    nextLook = context.eventLoop.assumeIsolated().scheduleTask(in: lookAgain) {
      self.nextLook = nil
      self.look(context)
    }
  }
}

/// One open connection as the choice of those that give way sees it.
struct SeenConnection {
  /// Its number among all that were opened, in the order they came.
  let number: Int
  /// The requests that had come on it: one more spares one that was chosen as nothing happens on it, and none that was chosen
  /// as slow.
  let requests: Int
  let state: ConnectionState
}

/// One that `giveWay` chose.
struct GivesWay {
  let connection: SeenConnection
  /// Whether it was chosen by its pace, as the system takes its answer the slowest, and not as nothing happens on it.
  let isSlow: Bool
}

/// Those of `seen` that give way, `count` at the most: first those that are silent for `stillFor`, the longest silent first; then
/// those of whose answer the system took nothing for as long, the longest so first; then the slowest of the answers that have
/// gone on for a `paceSpan`, by the pace that a body gives way by; and last those that had a request answered and are silent for
/// less than `stillFor`, the longest silent first, as callers that each ask for something every now and then would else keep every
/// place. One that is open for less than that and has sent no request is none of them: its first is on its way.
func giveWay(
  _ count: Int, of seen: [SeenConnection], at now: ContinuousClock.Instant
) -> [GivesWay] {
  var silent: [(connection: SeenConnection, since: ContinuousClock.Instant)] = []
  var untaken: [(connection: SeenConnection, since: ContinuousClock.Instant)] = []
  var slow: [(connection: SeenConnection, lately: Int)] = []
  var justAnswered: [(connection: SeenConnection, since: ContinuousClock.Instant)] = []
  for connection in seen {
    switch connection.state {
    case .silent(let since):
      if now - since >= stillFor {
        silent.append((connection, since))
      } else if connection.requests > 0 {
        justAnswered.append((connection, since))
      }
    case .answering(let takenAt, let pace):
      if now - takenAt >= stillFor {
        untaken.append((connection, takenAt))
      } else if !pace.isYoungerThanASpan(at: now) {
        slow.append((connection, pace.lately(at: now)))
      }
    }
  }
  silent.sort { $0.since < $1.since }
  untaken.sort { $0.since < $1.since }
  slow.sort { $0.lately < $1.lately }
  justAnswered.sort { $0.since < $1.since }
  let inTurn =
    (silent + untaken).map { GivesWay(connection: $0.connection, isSlow: false) }
    + slow.map { GivesWay(connection: $0.connection, isSlow: true) }
    + justAnswered.map { GivesWay(connection: $0.connection, isSlow: false) }
  return Array(inTurn.prefix(count))
}

/// The connections that are open, and which of them give way while fewer than `placesKept` places are free. `serve` owns the one
/// value. What a connection does is its own event loop's (`AnswerWatch`), which is asked for it. `ConnectionsTaken` counts them too, as
/// the listening socket cannot wait for an actor's answer.
actor OpenConnections {
  private let most: Int
  private let clock: @Sendable () -> Timestamp
  private var opened = 0
  // lookup: a connection found by its number, but for those that gave way: `most` bounds how many there are
  private var channels: [Int: any Channel] = [:]
  // lookup: the address that an open connection comes from, found by its channel, one that gave way too until its work has ended
  private var addresses: [ObjectIdentifier: SocketAddress] = [:]
  private var said = RefusalTally()
  /// How many rounds of `keepPlaces` have begun.
  private(set) var rounds = 0
  /// Has a value where a connection was opened and fewer than `placesKept` places are free.
  private let isCrowded: AsyncStream<Void>
  private let crowded: AsyncStream<Void>.Continuation

  init(most: Int, clock: @escaping @Sendable () -> Timestamp) {
    self.most = most
    self.clock = clock
    (isCrowded, crowded) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
  }

  /// Runs `work`, all of the time of a connection that comes from `address`, with it among the open ones.
  nonisolated func holding(
    _ channel: any Channel, from address: SocketAddress, _ work: () async -> Void
  ) async {
    let number = await open(channel, from: address)
    await work()
    await close(number, channel)
  }

  /// The connection of `channel`, whose work is under way, as a call on it is answered.
  func callers(_ channel: any Channel) -> CallersConnection {
    guard let address = addresses[ObjectIdentifier(channel)] else {
      fatalError("a call came on a connection that is not held")
    }
    return CallersConnection(channel: channel, from: address)
  }

  private func open(_ channel: any Channel, from address: SocketAddress) -> Int {
    opened += 1
    channels[opened] = channel
    addresses[ObjectIdentifier(channel)] = address
    if missing > 0 { crowded.yield() }
    return opened
  }

  private func close(_ number: Int, _ channel: any Channel) {
    channels[number] = nil
    addresses[ObjectIdentifier(channel)] = nil
  }

  /// How many of the kept places are taken.
  private var missing: Int { channels.count - (most - placesKept) }

  /// Has connections give way for as long as the task runs, as many as it takes for `placesKept` places to be free: each that closes
  /// has the listening socket take the next caller of the system's queue at once. It looks again after `roundEvery`, whether any
  /// gave way or none may yet.
  func keepPlaces() async {
    for await _ in isCrowded {
      while missing > 0, !Task.isCancelled {
        rounds += 1
        let now = ContinuousClock.now
        for chosen in giveWay(missing, of: await seen(), at: now) {
          // one that ended by itself since the count, or since the close before, freed its place
          guard missing > 0 else { break }
          if await close(chosen) { say(chosen.connection.state) }
        }
        // a stop ends the wait, and then the loop
        try? await Task.sleep(for: roundEvery)
      }
    }
  }

  /// What each connection does now that may give way.
  private func seen() async -> [SeenConnection] {
    // each event loop is asked once for all of its own, which takes a tenth of the time of a question for each; then each answer
    // is waited for
    // lookup: the connections of one event loop, found by it: `giveWay` puts what they answer in order
    let ofEachLoop = Dictionary(grouping: channels) { ObjectIdentifier($0.value.eventLoop) }
    let asked = ofEachLoop.values.compactMap { ofOne in
      ofOne.first?.value.eventLoop.submit {
        ofOne.compactMap { number, channel in AnswerWatch.seen(channel, as: number) }
      }
    }
    var seen: [SeenConnection] = []
    for answer in asked { seen += (try? await answer.get()) ?? [] }
    return seen
  }

  /// Closes a connection that does still what it was chosen for, and answers whether it did.
  private func close(_ chosen: GivesWay) async -> Bool {
    let number = chosen.connection.number
    guard let channel = channels[number] else { return false }
    let isClosed = channel.eventLoop.submit { AnswerWatch.close(channel, chosen: chosen) }
    guard (try? await isClosed.get()) == true else { return false }
    channels[number] = nil
    return true
  }

  private func say(_ state: ConnectionState) {
    guard let connections = said.count(at: clock().rawValue / 1_000_000) else { return }
    let was: ConnectionGaveWay.Was =
      switch state {
      case .silent: .silent
      case .answering: .answering
      }
    journal(ConnectionGaveWay(was: was, connections: connections))
  }
}

/// A connection was closed so that a place is free for the next caller. One line a second at most.
struct ConnectionGaveWay: JournalEvent {
  /// What it did: nothing, or its caller did not take its answer, or took it the slowest.
  enum Was: String, Encodable {
    case silent
    case answering
  }

  var level: JournalLevel { .notice }
  var msg = "serve: connection gave way"
  /// The newest's.
  var was: Was
  /// How many gave way since the line before this one, this one among them.
  var connections: Int
}

/// HTTP/1.1's connections, each among `OpenConnections` for as long as it is open.
struct WatchedHTTP1: ServerChildChannel {
  let http: HTTP1Channel
  let connections: OpenConnections

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<AcceptedConnection> {
    http.setup(channel: channel, logger: logger).map(AcceptedConnection.init)
  }

  func handle(value: AcceptedConnection, logger: Logger) async {
    // the caller had reset the connection before it was accepted: it hears no answer, and what it sent before may still be read. Not
    // taken up, it is closed, so no call is counted for an address that nobody knows
    guard let address = value.address else { return }
    await connections.holding(value.channel, from: address) {
      await http.handle(value: value.takenUp(), logger: logger)
    }
  }
}

/// A connection that was accepted. One that nobody takes up is closed: Hummingbird drops those that it is handed as the server ends, and
/// NIO ends the process, with the requests under way in it, where a connection's writer is dropped without its end.
final class AcceptedConnection: ServerChildChannelValue {
  private let connection: HTTP1Channel.Value
  /// Where it comes from, which its channel tells for as long as it is open alone. Nil where the caller had reset it already.
  let address: SocketAddress?
  /// An atomic, as `deinit` reads it, which can wait for no owner.
  private let isTakenUp = Atomic(false)

  var channel: any Channel { connection.channel }

  init(_ connection: HTTP1Channel.Value) {
    self.connection = connection
    address = connection.channel.remoteAddress
  }

  func takenUp() -> HTTP1Channel.Value {
    isTakenUp.store(true, ordering: .relaxed)
    return connection
  }

  deinit {
    guard !isTakenUp.load(ordering: .relaxed) else { return }
    Task { [connection] in
      // what it throws is that the connection was closed by then
      try? await connection.executeThenClose { _, _ in }
    }
  }
}
