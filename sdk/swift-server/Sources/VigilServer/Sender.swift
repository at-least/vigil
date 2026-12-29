import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import Synchronization
import VigilServerWire

/// What vigil said to a batch.
enum Sent: Equatable, Sendable {
  case stored
  /// A 400 with vigil's error body: vigil never stores this batch, which is dropped.
  case refused(String)
  /// Every other answer (a 401, a 429, a 503, and whatever does not read as vigil's, a 200 and a 400 among them) and the
  /// network: the same batch, later, and not before the time that a 429 or a 503 named.
  case later(String, after: Duration?)
}

/// What the API's calls go over, and what it saw of an answer that the API's own words for one leave out.
protocol BatchTransport: OneRPCSignedInTransport where Failure: CustomStringConvertible {
  /// The seconds that the last answer's `Retry-After` named, nil where it named none.
  var retryAfterSeconds: Int? { get }
}

/// Sends what the recorder holds, one batch at a time, the oldest first.
actor Sender<Transport: BatchTransport> {
  private let recorder: Recorder
  private let process: API.ServerProcessRun
  private let transport: Transport
  /// Where it sends, for what it says of a send that failed.
  private let address: String
  /// Writes a line where the server's operator reads it: what vigil cannot be told, as it does not answer.
  private let say: @Sendable (String) -> Void
  /// The batch taken from the queue and not yet answered, sent again under its own id, so it is stored once.
  private var batch: API.SendServerBatch.Input?
  private var failures = 0
  private var nextSendAt: ContinuousClock.Instant
  /// The batches vigil refused. Its reason names a record's place and value, so each may be another, and is said at the
  /// first, the second, the fourth and so on, with their count, and at each while the process stops, as nothing says it later.
  private var refusals = 0
  private let startedAt: ContinuousClock.Instant
  /// When vigil last answered a batch, the start before it answered any: what a sign of life is due after.
  private var answeredAt: ContinuousClock.Instant
  private var hasLookedForBootstraps = false

  init(
    recorder: Recorder, process: API.ServerProcessRun, address: String, transport: Transport,
    say: @escaping @Sendable (String) -> Void
  ) {
    self.recorder = recorder
    self.process = process
    self.address = address
    self.transport = transport
    self.say = say
    startedAt = recorder.now()
    nextSendAt = startedAt
    answeredAt = startedAt
  }

  /// Until its task is cancelled.
  func run() async {
    while !Task.isCancelled {
      await round()
      // a cancelled sleep throws, which the loop's condition reads
      try? await Task.sleep(for: sendInterval)
    }
  }

  /// Ends the minute whose time is over, and sends batches until one took all that waited, or vigil cannot take more,
  /// which waits out a backoff. What is recorded while the last is on its way waits for the next round: a server that
  /// records without a pause would else send without one, a few records a batch.
  func round() async {
    recorder.with { $0.beginMinute(at: $1) }
    if !hasLookedForBootstraps, recorder.now() - startedAt >= bootstrapWait {
      hasLookedForBootstraps = true
      sayMissingBootstraps()
    }
    guard recorder.now() >= nextSendAt else { return }
    while true {
      let signOfLifeIsDue = recorder.now() - answeredAt >= signOfLifeInterval
      switch await sendNext(.round(signOfLifeIsDue: signOfLifeIsDue)) {
      case .failed(let reason, let after):
        later(reason, after: after)
        return
      case .answered(tookAll: false), .refused(_, tookAll: false): continue
      case .answered(tookAll: true), .refused(_, tookAll: true), nil: return
      }
    }
  }

  /// One line where nothing was recorded since the start and a call of the server's set-up was not seen: vigil knows of
  /// such a server that it sends nothing, as one with no traffic, and not why.
  func sayMissingBootstraps() {
    let missing = recorder.missingBootstraps()
    if missing.isEmpty { return }
    say(
      "no log line and no span was recorded since the start: "
        + missing.map(\.fact).joined(separator: " and ")
        + ". Written first in the body of try await Vigil.run(configuration) { vigil in ... }, before anything logs or "
        + "makes a span: " + missing.map(\.call).joined(separator: " and ")
        + ". A process may make each of the two bootstraps once, and a second one ends it: where the server has one already, "
        + "add none and change " + missing.map(\.change).joined(separator: " and ")
    )
  }

  /// A stop's sends: everything recorded, tried once each, all of it within `limit`, and behind it that the process
  /// stopped, where that `isAskedFor`: a server whose body threw ends by no stop. What cannot go is lost, and said, and what
  /// is recorded from then on is nothing, as nobody sends it.
  func finish(isAskedFor: Bool, within limit: Duration = Vigil.stopTimeout) async {
    await finish(isAskedFor: isAskedFor) {
      // a cancelled sleep throws: the sends were through first, and nobody reads that the time was over
      try? await Task.sleep(for: limit)
    }
  }

  /// The same, its time over once `time` returns, which is cancelled where the sends were through first.
  func finish(isAskedFor: Bool, before time: @escaping @Sendable () async -> Void) async {
    recorder.with { recording, _ in recording.sendCounts() }
    let failure = await withTaskGroup(of: String?.self) { group in
      group.addTask { await self.sendAll(.stop(isAskedFor: isAskedFor)) }
      group.addTask {
        await time()
        return "the stop's time was over"
      }
      let first = await group.next()
      // and with it the request in flight
      group.cancelAll()
      return first ?? nil
    }
    let left = recorder.with { recording, _ in recording.close() }
    let lost = (batch?.records ?? []) + left.unsent
    var dropped = left.dropped
    for case .dropped(let said) in lost {
      dropped.add(said)
    }
    let operations = lost.count { if case .operation = $0 { true } else { false } }
    let errors = lost.reduce(0) { count, record in
      switch record {
      case .loggedError: count + 1
      case .moreErrors(let more): count + more.count
      case .operation, .flow, .stopped, .dropped: count
      }
    }
    if operations + errors > 0 || dropped != DroppedCounts() {
      let untold =
        dropped == DroppedCounts()
        ? ""
        : ", and \(dropped.records) records and \(dropped.batches) batches thrown away before of which vigil was not told"
      say(
        "stopped with \(operations) operations and \(errors) errors not sent\(untold), which are lost: "
          + (failure ?? "recorded during the last send or after it"))
    }
    if isAskedFor, let failure {
      say("vigil was not told of this stop, and takes it for a process that died: \(failure)")
    }
  }

  /// Why it stopped before all was sent, nil when it did not. It begins no send once its task is cancelled, which `finish`
  /// does as the stop's time is over: the answer to the one in flight may come at that moment all the same.
  private func sendAll(_ occasion: Recording.Occasion) async -> String? {
    while !Task.isCancelled {
      switch await sendNext(occasion) {
      case .failed(let reason, after: _): return reason
      case .answered(tookAll: false), .refused(_, tookAll: false): continue
      case .refused(let why, tookAll: true): return "vigil refused the last batch: \(why)"
      case .answered(tookAll: true), nil: return nil
      }
    }
    return "the stop's time was over"
  }

  private enum Attempt {
    /// vigil stored the batch.
    case answered(tookAll: Bool)
    /// vigil refused it for good.
    case refused(String, tookAll: Bool)
    case failed(String, after: Duration?)
  }

  /// Sends the batch left from a failure, or the next one: nil when there is none to send.
  private func sendNext(_ occasion: Recording.Occasion) async -> Attempt? {
    let batch: API.SendServerBatch.Input
    let tookAll: Bool
    if let left = self.batch {
      batch = left
      // what a stop says goes behind it, in one more
      tookAll =
        switch occasion {
        case .round: recorder.with { recording, _ in recording.queue.count == 0 }
        case .stop: false
        }
    } else {
      let date = recorder.date()
      // under one hold of the lock: a record that comes after the batch was taken waits for the next round
      guard let taken = recorder.with({ recording, _ in recording.takeBatch(occasion, at: date) })
      else { return nil }
      tookAll = taken.tookAll
      batch = API.SendServerBatch.Input(
        batchID: UUID().uuidString.lowercased(), sentAt: date, process: process,
        records: taken.records)
      self.batch = batch
    }
    let attempt: Attempt
    switch await send(batch) {
    case .stored:
      recorder.with { recording, _ in recording.finishBatch() }
      attempt = .answered(tookAll: tookAll)
    case .refused(let why):
      refusals += 1
      recorder.with { recording, _ in recording.throwAwayBatch(batch.records) }
      let isStopping = if case .stop = occasion { true } else { false }
      if isStopping || refusals.nonzeroBitCount == 1 {
        say("vigil refused a batch, which is dropped: \(why) (\(refusals) refused since the start)")
      }
      attempt = .refused(why, tookAll: tookAll)
    case .later(let reason, let after):
      return .failed(reason, after: after)
    }
    self.batch = nil
    answeredAt = recorder.now()
    // vigil answered, if only to refuse: the next failure is a streak of its own
    if failures > 0 {
      say("vigil answers again")
    }
    failures = 0
    return attempt
  }

  /// Said once a streak, and sent again after a wait that doubles, or after the longer one that the answer named.
  private func later(_ reason: String, after named: Duration?) {
    // the server's stop cancels the send in flight, which `finish` sends again
    if Task.isCancelled { return }
    if failures == 0 {
      say("could not send to \(address), will try again: \(reason)")
    }
    failures += 1
    let backoff = min(maxBackoff, sendInterval * (1 << min(failures - 1, 10)))
    nextSendAt = recorder.now() + max(backoff, named ?? .zero)
  }

  /// One try, which says its own time: vigil takes what the machine's clock is wrong by off every time in the batch.
  private func send(_ batch: API.SendServerBatch.Input) async -> Sent {
    var batch = batch
    batch.sentAt = recorder.date()
    do {
      let answer = try await transport.sendServerBatch(batch)
      // vigil names the batch it stored; anything else that answers 200 stored nothing. By bytes, as the name is as long
      // as the answer's writer made it, and one of marks takes a comparison of Strings long
      guard answer.batchID.utf8.elementsEqual(batch.batchID.utf8) else {
        let named = cutBytes(answer.batchID, to: maxReasonBytes)
        return .later(
          "http 200: not vigil's answer: it names the batch \"\(named)\"", after: nil)
      }
      return .stored
    } catch {
      return unstored(error)
    }
  }

  private func unstored(_ error: OneRPCCallError<Transport.Failure>) -> Sent {
    switch error {
    case .sendFailed(_, let failure):
      return .later(failure.description, after: nil)
    case .unwritableInput(_, let why):
      // a batch JSON cannot hold is one it never will
      return .refused(why.description)
    case .refused(_, let status, let error):
      let detail = error.errors.first?.detail ?? ""
      let said = detail.isEmpty ? "no detail" : cutBytes(detail, to: maxReasonBytes)
      return status == 400
        ? .refused(said) : .later("http \(status): \(said)", after: wait(namedBy: status))
    case .unreadableAnswer(_, let response, _):
      // a proxy's, whose 200 stored no batch and whose 400 refused none: taken for vigil's, it would drop one batch after
      // another until the queue is empty
      let page = String(decoding: response.body, as: UTF8.self)
      let said = page.isEmpty ? "an empty body" : cutBytes(page, to: maxReasonBytes)
      return .later(
        "http \(response.status): not vigil's answer: \(said)",
        after: wait(namedBy: response.status))
    }
  }

  /// What a 429 or a 503 asks for before the next try: no other status says when it is over.
  private func wait(namedBy status: Int) -> Duration? {
    guard status == 429 || status == 503, let seconds = transport.retryAfterSeconds, seconds > 0
    else { return nil }
    return min(.seconds(seconds), maxNamedWait)
  }
}

/// What stands in an answer for the key. It has no character a JSON string escapes, so an error body that repeats the key is
/// one still.
let keyNotShown = "[the key, not shown]"

/// The API's requests, over AsyncHTTPClient, which is handed no Logger and so logs nothing.
final class HTTPTransport: BatchTransport {
  private let client: HTTPClient
  private let base: URL
  private let key: String
  /// How long a request may take, its answer's last byte among it.
  private let limit: Duration
  private let named = Mutex<Int?>(nil)

  var retryAfterSeconds: Int? { named.withLock { $0 } }

  init(client: HTTPClient, base: URL, key: String, limit: Duration = requestTimeout) {
    self.client = client
    self.base = base
    self.key = key
    self.limit = limit
  }

  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// The most of an answer that is read: vigil's own names a batch or a refusal's reason, and is far under it.
  private static let maxAnswerBytes = 1 << 20

  func send(_ request: OneRPCRequest) async throws(Failure) -> OneRPCResponse {
    named.withLock { $0 = nil }
    var http = HTTPClientRequest(url: base.appending(path: request.path).absoluteString)
    http.method = .init(rawValue: request.verb.rawValue)
    http.headers.add(name: "Content-Type", value: "application/json")
    http.headers.add(name: "Authorization", value: "Bearer \(key)")
    if let body = request.body {
      http.body = .bytes(ByteBuffer(bytes: body))
    }
    do {
      return try await answer(to: http)
    } catch let failure as Failure {
      throw failure
    } catch let error as HTTPClientError {
      // its description may hold a header's value, the key's among them: this one holds nothing of the request
      throw Failure(description: error.shortDescription)
    } catch {
      throw Failure(description: String(describing: error))
    }
  }

  /// The whole answer, within `limit`, with `keyNotShown` wherever it repeats the key: what answers at the address may send
  /// a request's headers back (a debug endpoint, a proxy's page), and the sender says and records what an answer holds that
  /// stored nothing. The client's own deadline ends with the answer's head, and its read timeout begins
  /// anew at each byte: neither ends an answer that comes a byte at a time.
  private func answer(to request: HTTPClientRequest) async throws -> OneRPCResponse {
    try await withThrowingTaskGroup(of: OneRPCResponse.self) { group in
      // and with it the connection, where the time is over first
      defer { group.cancelAll() }
      group.addTask { [self] in
        let answer = try await client.execute(request, deadline: .distantFuture)
        // a number of seconds, as vigil writes it; a date there names no time that is read
        let seconds = answer.headers.first(name: "Retry-After").flatMap { Int($0) }
        named.withLock { $0 = seconds }
        let body = try await answer.body.collect(upTo: Self.maxAnswerBytes)
        return OneRPCResponse(
          status: Int(answer.status.code),
          body: Data(body.readableBytesView).replacing(key.utf8, with: keyNotShown.utf8))
      }
      group.addTask { [limit] in
        try await Task.sleep(for: limit)
        throw Failure(description: "no whole answer in \(limit)")
      }
      // two tasks, so there is a first
      guard let first = try await group.next() else { throw CancellationError() }
      return first
    }
  }
}
