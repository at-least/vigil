import Foundation
import Synchronization
import Testing
import VigilWire

@testable import VigilSDK

/// What the stub answers and what it was sent, behind one lock: URLSession calls the stub on its own queue.
private struct Stubbed {
  var answer: (status: Int, body: String) = (200, storedAnswer)
  var failure: URLError?
  var request: URLRequest?
  var body = Data()
}

/// vigil's answer to a stored batch: its id and the service's settings.
private let storedAnswer =
  #"{"batchID":"0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b","#
  + #""settings":{"rate":1,"threshold":"error","budgets":[]}}"#

private let stubbed = Mutex(Stubbed())

private final class StubProtocol: URLProtocol {
  static var answer: (status: Int, body: String) {
    get { stubbed.withLock { $0.answer } }
    set { stubbed.withLock { $0.answer = newValue } }
  }
  static var failure: URLError? {
    get { stubbed.withLock { $0.failure } }
    set { stubbed.withLock { $0.failure = newValue } }
  }
  static var request: URLRequest? {
    get { stubbed.withLock { $0.request } }
    set { stubbed.withLock { $0.request = newValue } }
  }
  static var body: Data {
    get { stubbed.withLock { $0.body } }
    set { stubbed.withLock { $0.body = newValue } }
  }

  override class func canInit(with _: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    Self.request = request
    // URLSession hands a protocol the body as a stream
    if let stream = request.httpBodyStream {
      stream.open()
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      // unsafe: read writes at most maxLength bytes, the buffer's own count
      while case let n = unsafe stream.read(&buffer, maxLength: buffer.count), n > 0 {
        data.append(contentsOf: buffer.prefix(n))
      }
      Self.body = data
    }
    if let failure = Self.failure {
      client?.urlProtocol(self, didFailWithError: failure)
      return
    }
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: Self.answer.status, httpVersion: nil, headerFields: nil)
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(Self.answer.body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

/// The stub's answer is shared: these run one at a time.
@Suite(.serialized) struct HTTPSenderTests {
  init() {
    StubProtocol.answer = (200, storedAnswer)
    StubProtocol.failure = nil
  }

  private func sender() throws -> HTTPSender {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return HTTPSender(
      url: try #require(URL(string: "https://vigil.example.com")), key: "key-1",
      session: URLSession(configuration: configuration))
  }

  private let batch = API.SendRecords.Input(
    batchID: "0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b", launch: launch("2.2"), launchStart: true,
    records: [.line(line("nav login"))])

  /// vigil's error body, every field the API says it always has.
  private func refusal(_ status: Int, _ detail: String) -> String {
    #"{"errors":[{"code":"CODE","detail":"\#(detail)","status":"\#(status)","title":"Title"}]}"#
  }

  /// The API's batch method as ingest reads it: plain JSON, the ingest key as a bearer.
  @Test func aStoredBatchIsPostedWholeAsPlainJSONWithTheBearerKey() async throws {
    #expect(try await sender().send(batch) == storedAtOne)
    let request = try #require(StubProtocol.request)
    #expect(request.url?.absoluteString == "https://vigil.example.com/v1/SendRecords")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key-1")
    #expect(try JSONDecoder().decode(API.SendRecords.Input.self, from: StubProtocol.body) == batch)
  }

  /// A settings call names the install's release and is answered with the service's settings, which the next launch
  /// samples by.
  @Test func aSettingsCallIsAnsweredWithTheServicesSettings() async throws {
    StubProtocol.answer = (
      200,
      #"{"settings":{"rate":0.25,"threshold":"warn","budgets":[{"operation":"checkout","milliseconds":800}]}}"#
    )
    let named = launch("2.2")
    let call = API.GetSettings.Input(
      installID: named.installID, version: named.version, build: named.build,
      environment: named.environment, platform: named.platform)
    #expect(
      try await sender().ask(call)
        == .stored(
          settings(
            rate: 0.25, threshold: .warn,
            budgets: [API.OperationBudget(operation: "checkout", milliseconds: 800)])))
    let request = try #require(StubProtocol.request)
    #expect(request.url?.absoluteString == "https://vigil.example.com/v1/GetSettings")
    #expect(try JSONDecoder().decode(API.GetSettings.Input.self, from: StubProtocol.body) == call)
    StubProtocol.answer = (400, refusal(400, "no such release"))
    #expect(try await sender().ask(call) == .refused("no such release"))
  }

  @Test func a400IsRefusedWithVigilsDetail() async throws {
    StubProtocol.answer = (400, refusal(400, "the body is no batch"))
    #expect(try await sender().send(batch) == .refused("the body is no batch"))
  }

  /// Only a 400 says the batch itself is wrong; a wrong key or a busy vigil must not cost the device its lines.
  @Test func everyOtherStatusIsLater() async throws {
    StubProtocol.answer = (503, refusal(503, "ingest is behind"))
    #expect(try await sender().send(batch) == .later("http 503: ingest is behind"))
    StubProtocol.answer = (429, refusal(429, "rate limited"))
    #expect(try await sender().send(batch) == .later("http 429: rate limited"))
    StubProtocol.answer = (401, refusal(401, "unknown ingest key"))
    #expect(try await sender().send(batch) == .later("http 401: unknown ingest key"))
  }

  /// `sendRecords` encodes a sealed batch again: its bytes must be the file's, or a batch its limit let through could
  /// pass it as sent, and the queue measures a batch by the client's encoding (keys sorted, a `/` written bare, which a
  /// line with a path shows).
  @Test(.ownFolder) func aSealedBatchIsSentAsTheBytesItWasSealedAs() async throws {
    let queue = LogQueue(dir: try temporaryDirectory())
    _ = try queue.open(launch: launch("2.2"))
    _ = try queue.append(line("player.select path=/music/a"))
    _ = try queue.seal()
    let file = try #require(try queue.batches().first)
    #expect(try await sender().send(#require(try queue.read(file))) == storedAtOne)
    #expect(StubProtocol.body == (try Data(contentsOf: file)))
  }

  /// A 200 of something in front of vigil (Caddy's empty one where no route matches) stored nothing: the batch
  /// stays on the device.
  @Test func a200ThatIsNotVigilsAnswerIsLater() async throws {
    let long = String(repeating: "x", count: 300)
    // a batchID alone is no answer of a vigil this SDK speaks to, which answers settings too
    let noSettings = #"{"batchID":"0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b"}"#
    for (body, said) in [
      ("", "an empty body"), ("{}", "{}"), (long, String(long.prefix(200))),
      (noSettings, noSettings),
    ] {
      StubProtocol.answer = (200, body)
      #expect(try await sender().send(batch) == .later("http 200: not vigil's answer: \(said)"))
    }
  }

  /// A 400 that does not read as vigil's error body is another's (a captive portal's page, a proxy's whose TLS or Host is
  /// set up wrong), which would empty the queue in one tick: the batch stays, and a settings call is no more refused by it.
  @Test func a400ThatIsNotVigilsIsLater() async throws {
    let named = launch("2.2")
    let call = API.GetSettings.Input(
      installID: named.installID, version: named.version, build: named.build,
      environment: named.environment, platform: named.platform)
    for (body, said) in [
      ("<html>Bad Request</html>", "<html>Bad Request</html>"), ("", "an empty body"),
      (#"{"error":"bad request"}"#, #"{"error":"bad request"}"#),
      (
        "<html>" + String(repeating: "x", count: 300), "<html>" + String(repeating: "x", count: 194)
      ),
    ] {
      StubProtocol.answer = (400, body)
      let later = Sent.later("http 400: not vigil's answer: \(said)")
      #expect(try await sender().send(batch) == later)
      #expect(try await sender().ask(call) == later)
    }
  }

  @Test func a400OfVigilsThatNamesNoErrorIsRefused() async throws {
    StubProtocol.answer = (400, #"{"errors":[]}"#)
    #expect(try await sender().send(batch) == .refused("no detail"))
  }

  /// An answer's words are its writer's: a letter with 30,000 marks is one Character, and what a line carries of it is
  /// bounded in bytes.
  @Test func aReasonIsCutByItsBytes() async throws {
    let marks = String(repeating: "\u{301}", count: 30_000)
    StubProtocol.answer = (400, refusal(400, "e" + marks))
    let sent = try await sender().send(batch)
    guard case .refused(let reason) = sent else {
      Issue.record("a 400 of vigil's was to be refused, and its send gave \(sent)")
      return
    }
    // by bytes, as == takes a Character of so many marks long
    #expect(reason.utf8.count == 199)
    #expect(reason.utf8.elementsEqual(("e" + String(repeating: "\u{301}", count: 99)).utf8))
  }

  /// Whatever answers at vigil's address would be held whole in the app's memory: one past the most that is read stored
  /// nothing, a 400 too, which is not vigil's then. This one promises 1,000,000 bytes and sends one past the most and then
  /// nothing, so a call that read on would end by its time, of 10 seconds here.
  @Test(.timeLimit(.minutes(1)), arguments: ["200 OK", "400 Bad Request", "502 Bad Gateway"])
  func anAnswerPastTheMostIsReadNoFurtherAndIsLater(status: String) async throws {
    let most = 64 << 10
    let listener = try Listener([
      .whole(status, body: String(repeating: "x", count: most)),
      Listener.Answer(
        text: "HTTP/1.1 \(status)\r\nContent-Length: 1000000\r\n\r\n"
          + String(repeating: "x", count: most + 1), after: .isSilent),
    ])
    defer { listener.stop() }
    let sender = HTTPSender(
      url: try listener.url, key: "key-1", session: HTTPSender.session(timeout: 10))
    let code = status.prefix(3)
    // each before its #expect, which shows no value of a call that it awaits
    let atTheMost = await sender.send(batch)
    #expect(
      atTheMost
        == .later("http \(code): not vigil's answer: \(String(repeating: "x", count: 200))"),
      "one at the most is read")
    let pastTheMost = await sender.send(batch)
    #expect(pastTheMost == .later("http \(code): not vigil's answer: past 65536 bytes"))
  }

  /// No later try could write it either, so the recorder drops it, with a line that names the field.
  @Test func aBatchJSONCannotHoldIsRefusedWithItsFieldAndWhy() async throws {
    var unwritable = batch
    unwritable.records = [.line(line("nav login", at: Date(timeIntervalSince1970: .infinity)))]
    #expect(
      try await sender().send(unwritable)
        == .refused("the body: records[0].line.at: a time outside the years -9999 to 9999"))
  }

  @Test func aProxysErrorPageIsLaterAndSaidAsItIs() async throws {
    StubProtocol.answer = (502, "<html>Bad Gateway</html>")
    #expect(
      try await sender().send(batch)
        == .later("http 502: not vigil's answer: <html>Bad Gateway</html>"))
  }

  /// What answers at vigil's address may name any other: it is asked nothing, and the batch stays.
  @Test func aRedirectIsNotFollowed() async throws {
    let elsewhere = try Listener([.whole("400 Bad Request")])
    defer { elsewhere.stop() }
    let moved = try Listener([
      .whole(
        "307 Temporary Redirect", headers: ["Location: \(try elsewhere.url.absoluteString)/"])
    ])
    defer { moved.stop() }
    let sender = HTTPSender(
      url: try moved.url, key: "key-1", session: URLSession(configuration: .ephemeral))
    #expect(await sender.send(batch) == .later("http 307: not vigil's answer: an empty body"))
    #expect(moved.requests.count == 1)
    #expect(
      elsewhere.requests.isEmpty,
      "a redirect followed carries the device's lines to an address the app did not name")
  }

  /// Else the call would hold up every send of the launch, and nothing would say so. URLSession's own limits are longer than
  /// the test's, and the call's here is what a slow machine may need to write the answer's head.
  @Test(.timeLimit(.minutes(1)), arguments: [Listener.Answer.After.isSilent, .trickles])
  func anAnswerThatDoesNotEndFailsItsSendAlone(after head: Listener.Answer.After) async throws {
    let listener = try Listener([
      Listener.Answer(text: "HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\n", after: head)
    ])
    defer { listener.stop() }
    let sender = HTTPSender(
      url: try listener.url, key: "key-1", session: HTTPSender.session(timeout: 5))
    let sent = await sender.send(batch)
    guard case .later = sent else {
      Issue.record(
        "a batch whose answer never ends was to be kept for later, and its send gave \(sent)")
      return
    }
    #expect(listener.headsWritten == 1, "its answer's end was waited for, and not its head")
    #expect(
      HTTPSender.session().configuration.timeoutIntervalForResource == HTTPSender.callTimeout,
      "the session an app sends by")
  }

  @Test func aRequestTheNetworkFailsIsLater() async throws {
    StubProtocol.failure = URLError(.notConnectedToInternet)
    let sent = try await sender().send(batch)
    guard case .later(let reason) = sent else {
      Issue.record(
        "a batch that never reached vigil was to be kept for later, and its send gave \(sent)")
      return
    }
    #expect(!reason.isEmpty)
  }
}
