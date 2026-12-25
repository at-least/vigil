import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import VigilServerWire

/// What vigil said to a batch, or to a call for the settings.
enum Sent: Equatable, Sendable {
  case stored(API.ServerSettings)
  /// A 400 with vigil's error body: vigil never stores this batch, which is dropped; or never answers this call for the
  /// settings as it is.
  case refused(String)
  /// Every other answer (a 401, a 429, a 503, and whatever does not read as vigil's, a 200 and a 400 among them) and the
  /// network: the same batch, later.
  case later(String)
}

/// Sends what the recorder holds, one batch at a time, the oldest first.
actor Sender<Transport: OneRPCSignedInTransport> where Transport.Failure: CustomStringConvertible {
  private let recorder: Recorder
  private let process: API.ServerProcess
  private let transport: Transport
  /// Where it sends, for what it says of a send that failed.
  private let address: String
  /// Writes a line where the server's operator reads it: what vigil cannot be told, as it does not answer.
  private let say: @Sendable (String) -> Void
  /// The batch taken from the queue and not yet answered, sent again under its own id, so it is stored once.
  private var batch: API.SendServerRecords.Input?
  private var failures = 0
  private var nextSendAt: ContinuousClock.Instant
  /// When vigil refused a call for the settings: asked again a day later, as the batches go meanwhile.
  private var settingsRefusedAt: ContinuousClock.Instant?
  /// The batches vigil refused. Its reason names a record's place and value, so each may be another, and is said at the
  /// first, the second, the fourth and so on, with their count: the line that says one is in a batch, which may be
  /// refused too.
  private var refusals = 0
  private let startedAt: ContinuousClock.Instant
  private var hasLookedForBootstraps = false

  init(
    recorder: Recorder, process: API.ServerProcess, address: String, transport: Transport,
    say: @escaping @Sendable (String) -> Void
  ) {
    self.recorder = recorder
    self.process = process
    self.address = address
    self.transport = transport
    self.say = say
    startedAt = recorder.now()
    nextSendAt = startedAt
  }

  /// Until its task is cancelled.
  func run() async {
    while !Task.isCancelled {
      await round()
      // a cancelled sleep throws, which the loop's condition reads
      try? await Task.sleep(for: sendInterval)
    }
  }

  /// Ends the minute and the traces whose time is over, asks for the settings where they are due, and sends batches until
  /// one took all that waited, or vigil cannot take more, which waits out a backoff. What is recorded while the last is on
  /// its way waits for the next round: a server that records without a pause would else send without one, a few records a
  /// batch.
  func round() async {
    recorder.with { $0.tick(at: $1) }
    if !hasLookedForBootstraps, recorder.now() - startedAt >= bootstrapWait {
      hasLookedForBootstraps = true
      sayMissingBootstraps()
    }
    guard recorder.now() >= nextSendAt else { return }
    guard await askWhereDue() else { return }
    while let attempt = await sendNext() {
      switch attempt {
      case .failed(let reason):
        later(reason)
        return
      case .answered(let tookAll):
        if tookAll { return }
        recorder.with { $0.tick(at: $1) }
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

  /// A stop's sends: everything recorded, tried once each, all of it within `limit`. What cannot go is lost, and said, and
  /// what is recorded from then on is nothing, as nobody sends it.
  func finish(within limit: Duration = Vigil.stopTimeout) async {
    await finish {
      // a cancelled sleep throws: the sends were through first, and nobody reads that the time was over
      try? await Task.sleep(for: limit)
    }
  }

  /// The same, its time over once `time` returns, which is cancelled where the sends were through first.
  func finish(before time: @escaping @Sendable () async -> Void) async {
    recorder.with { $0.finish(at: $1) }
    let failure = await withTaskGroup(of: String?.self) { group in
      group.addTask { await self.sendAll() }
      group.addTask {
        await time()
        return "the stop's time was over"
      }
      let first = await group.next()
      // and with it the request in flight
      group.cancelAll()
      return first ?? nil
    }
    var lost = recorder.with { $0.close(at: $1) }
    for record in batch?.records ?? [] {
      lost.count(record)
    }
    guard !lost.isEmpty else { return }
    say(
      "stopped with \(lost.lines) lines and spans and \(lost.payloads) problems not sent, which are lost: \(failure ?? "recorded during the last send or after it")"
    )
  }

  /// Why it stopped before the queue was empty, nil when it did not. It begins no send once its task is cancelled, which
  /// `finish` does as the stop's time is over: the answer to the one in flight may come at that moment all the same.
  private func sendAll() async -> String? {
    while !Task.isCancelled, let attempt = await sendNext() {
      if case .failed(let reason) = attempt { return reason }
    }
    return nil
  }

  private enum Attempt {
    /// vigil stored the batch, or refused it for good.
    case answered(tookAll: Bool)
    case failed(String)
  }

  /// Sends the batch left from a failure, or the next one: nil when nothing waits.
  private func sendNext() async -> Attempt? {
    let batch: API.SendServerRecords.Input
    let tookAll: Bool
    if let left = self.batch {
      batch = left
      tookAll = recorder.with { recording, _ in recording.queue.count == 0 }
    } else {
      let records: [API.ServerRecord]
      // under one hold of the lock: a record that comes after the batch was taken waits for the next round
      (records, tookAll) = recorder.with { recording, _ in
        let taken = recording.takeBatch(at: Date())
        return (taken, recording.queue.count == 0)
      }
      if records.isEmpty { return nil }
      batch = API.SendServerRecords.Input(
        batchID: UUID().uuidString.lowercased(), process: process, records: records.map(\.asSent))
      self.batch = batch
    }
    switch await send(batch) {
    case .stored(let settings):
      recorder.with {
        $0.finishBatch()
        $0.take(settings, at: $1)
      }
    case .refused(let why):
      refusals += 1
      let reason = "\(why) (\(refusals) refused since the start)"
      let isSaid = refusals.nonzeroBitCount == 1
      recorder.with { recording, _ in
        recording.finishBatch()
        if isSaid {
          recording.say("vigil.send status=refused reason=\(reason)")
        }
      }
      if isSaid {
        say("vigil refused a batch, which is dropped: \(reason)")
      }
    case .later(let reason):
      return .failed(reason)
    }
    self.batch = nil
    endFailures()
    return .answered(tookAll: tookAll)
  }

  /// vigil answered, if only to refuse: the next failure is a streak of its own.
  private func endFailures() {
    if failures > 0 {
      say("vigil answers again")
    }
    failures = 0
  }

  /// Whether the sends may go on: vigil answered, or was not to be asked.
  private func askWhereDue() async -> Bool {
    let now = recorder.now()
    if let settingsRefusedAt, now - settingsRefusedAt <= settingsMaxAge { return true }
    guard recorder.with({ $0.areSettingsDue(at: $1) }) else { return true }
    switch await ask() {
    case .stored(let settings):
      settingsRefusedAt = nil
      recorder.with { $0.take(settings, at: $1) }
    case .refused(let reason):
      settingsRefusedAt = now
      recorder.with { recording, _ in
        recording.say("vigil.settings status=refused reason=\(reason)")
      }
      say("vigil refused a call for the settings, asked again in a day: \(reason)")
    case .later(let reason):
      later(reason)
      return false
    }
    endFailures()
    return true
  }

  /// Said once a streak, and sent again after a wait that doubles.
  private func later(_ reason: String) {
    // the server's stop cancels the send in flight, which `finish` sends again
    if Task.isCancelled { return }
    if failures == 0 {
      say("could not send to \(address), will try again: \(reason)")
    }
    failures += 1
    nextSendAt = recorder.now() + min(maxBackoff, sendInterval * (1 << min(failures - 1, 10)))
  }

  private func send(_ batch: API.SendServerRecords.Input) async -> Sent {
    do {
      let answer = try await transport.sendServerRecords(batch)
      // vigil names the batch it stored; anything else that answers 200 stored nothing. By bytes, as the name is as long
      // as the answer's writer made it, and one of marks takes a comparison of Strings long
      guard answer.batchID.utf8.elementsEqual(batch.batchID.utf8) else {
        let named = cutBytes(answer.batchID, to: maxReasonBytes)
        return .later("http 200: not vigil's answer: it names the batch \"\(named)\"")
      }
      return .stored(answer.settings)
    } catch {
      return unstored(error)
    }
  }

  private func ask() async -> Sent {
    do {
      return .stored(
        try await transport.getServerSettings(API.GetServerSettings.Input(process: process))
          .settings)
    } catch {
      return unstored(error)
    }
  }
}

private func unstored<Failure: Error & CustomStringConvertible>(_ error: OneRPCCallError<Failure>)
  -> Sent
{
  switch error {
  case .sendFailed(_, let failure):
    return .later(failure.description)
  case .unwritableInput(_, let why):
    // a batch JSON cannot hold is one it never will
    return .refused(why.description)
  case .refused(_, let status, let error):
    let detail = error.errors.first?.detail ?? ""
    let said = detail.isEmpty ? "no detail" : cutBytes(detail, to: maxReasonBytes)
    return status == 400 ? .refused(said) : .later("http \(status): \(said)")
  case .unreadableAnswer(_, let response, _):
    // a proxy's, whose 200 stored no batch and whose 400 refused none: taken for vigil's, it would drop one batch after
    // another until the queue is empty
    let page = String(decoding: response.body, as: UTF8.self)
    let said = page.isEmpty ? "an empty body" : cutBytes(page, to: maxReasonBytes)
    return .later("http \(response.status): not vigil's answer: \(said)")
  }
}

/// What stands in an answer for the key. It has no character a JSON string escapes, so an error body that repeats the key is
/// one still.
let keyNotShown = "[the key, not shown]"

/// The API's requests, over AsyncHTTPClient, which is handed no Logger and so logs nothing.
struct HTTPTransport: OneRPCSignedInTransport {
  let client: HTTPClient
  let base: URL
  let key: String
  /// How long a request may take, its answer's last byte among it.
  var limit = requestTimeout

  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// The most of an answer that is read: the settings of a project's services are far under it.
  private static let maxAnswerBytes = 1 << 20

  func send(_ request: OneRPCRequest) async throws(Failure) -> OneRPCResponse {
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
      group.addTask { [client, key] in
        let answer = try await client.execute(request, deadline: .distantFuture)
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
