import Foundation
import Synchronization
import Testing
import VigilWire

@testable import VigilSDK

/// What the stub answers and what it was sent, behind one lock: URLSession calls the stub on its own queue.
private struct Stubbed {
  var answer: (status: Int, body: String) = (200, storedAnswer)
  var headers: [String: String]?
  var failure: URLError?
  var request: URLRequest?
  var body = Data()
}

/// vigil's answer to a stored batch: its id.
private let storedAnswer = #"{"batchID":"0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b"}"#

/// The most bytes of an answer that the SDK reads.
private let mostAnswerBytes = 65_536

/// What the first bytes of a long answer are: vigil's own whole answer, or nothing of the kind.
enum AnswerBegun: Sendable {
  case asVigils, asNoneOfVigils
}

private let stubbed = Mutex(Stubbed())

private final class StubProtocol: URLProtocol {
  static var answer: (status: Int, body: String) {
    get { stubbed.withLock { $0.answer } }
    set { stubbed.withLock { $0.answer = newValue } }
  }
  static var headers: [String: String]? {
    get { stubbed.withLock { $0.headers } }
    set { stubbed.withLock { $0.headers = newValue } }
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
        url: url, statusCode: Self.answer.status, httpVersion: nil,
        headerFields: Self.headers)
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
    StubProtocol.headers = nil
  }

  private func sender() throws -> HTTPSender {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return HTTPSender(
      url: try #require(URL(string: "https://vigil.example.com")), key: "key-1",
      session: URLSession(configuration: configuration))
  }

  private let batch = API.SendBatch.Input(
    batchID: "0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b", sentAt: Date(timeIntervalSince1970: 1_000),
    launch: launch("2.2"), launchStart: true, records: [error("cart.load_fail path=/a")])

  /// vigil's error body, every field the API says it always has.
  private func refusal(_ status: Int, _ detail: String) -> String {
    #"{"errors":[{"code":"CODE","detail":"\#(detail)","status":"\#(status)","title":"Title"}]}"#
  }

  /// The API's batch method as ingest reads it: plain JSON, the ingest key as a bearer.
  @Test func aStoredBatchIsPostedWholeAsPlainJSONWithTheBearerKey() async throws {
    #expect(try await sender().send(batch) == .stored)
    let request = try #require(StubProtocol.request)
    #expect(request.url?.absoluteString == "https://vigil.example.com/v1/SendBatch")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key-1")
    #expect(try JSONDecoder().decode(API.SendBatch.Input.self, from: StubProtocol.body) == batch)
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

  /// A 429 and a 503 may name the time to wait: by the header, a proxy's too, or, where that is no number of seconds past 0,
  /// by vigil's own field. No other status does.
  @Test func theTimeToWaitIsTheAnswers() async throws {
    let detail = { (status: Int, seconds: String) in
      #"{"errors":[{"code":"CODE","detail":"wait","status":"\#(status)","title":"Title","#
        + #""meta":{"retry_after_seconds":\#(seconds)}}]}"#
    }
    let cases: [(status: Int, header: String?, body: String, wait: Duration?)] = [
      (429, "7", refusal(429, "wait"), .seconds(7)),
      (503, " 7 ", refusal(503, "wait"), .seconds(7)),
      (429, nil, detail(429, "9"), .seconds(9)),
      (429, "7", detail(429, "9"), .seconds(7)),
      (429, "7", "<html>Too many</html>", .seconds(7)),
      (429, String(Int.max), refusal(429, "wait"), .seconds(Int.max)),
      (429, nil, refusal(429, "wait"), nil),
      (429, "0", refusal(429, "wait"), nil),
      (429, "-7", refusal(429, "wait"), nil),
      (429, "Wed, 21 Oct 2026 07:28:00 GMT", refusal(429, "wait"), nil),
      (429, "0", detail(429, "9"), .seconds(9)),
      (503, "-7", detail(503, "9"), .seconds(9)),
      (429, "Wed, 21 Oct 2026 07:28:00 GMT", detail(429, "9"), .seconds(9)),
      (429, "0", detail(429, "0"), nil),
      (429, "7", detail(429, "0"), .seconds(7)),
      (401, "7", refusal(401, "wait"), nil),
      (502, "7", "<html>Bad Gateway</html>", nil),
    ]
    for one in cases {
      StubProtocol.answer = (one.status, one.body)
      StubProtocol.headers = one.header.map { ["Retry-After": $0] }
      let sent = try await sender().send(batch)
      guard case .later(_, let after) = sent else {
        Issue.record("\(one) is later, and its send gave \(sent)")
        continue
      }
      #expect(after == one.wait, "\(one)")
    }
  }

  /// A 200 of something in front of vigil (Caddy's empty one where no route matches) stored nothing: the batch
  /// stays on the device.
  @Test func a200ThatIsNotVigilsAnswerIsLater() async throws {
    let long = String(repeating: "x", count: 300)
    for (body, said) in [
      ("", "an empty body"), ("{}", "{}"), (long, String(long.prefix(200))),
    ] {
      StubProtocol.answer = (200, body)
      #expect(try await sender().send(batch) == .later("http 200: not vigil's answer: \(said)"))
    }
    StubProtocol.answer = (200, #"{"batchID":"\#(installA)"}"#)
    #expect(
      try await sender().send(batch)
        == .later("http 200: not vigil's answer: it names another batch"))
  }

  /// Two Strings of other bytes may be equal, and comparing two that hold long runs of marks takes long.
  @Test func aBatchIsStoredWhereTheAnswerNamesItByItsBytes() async throws {
    var named = batch
    named.batchID = "caf\u{E9}"
    StubProtocol.answer = (200, #"{"batchID":"cafe\#u{301}"}"#)
    #expect(
      try await sender().send(named)
        == .later("http 200: not vigil's answer: it names another batch"))
    StubProtocol.answer = (200, #"{"batchID":"caf\#u{E9}"}"#)
    #expect(try await sender().send(named) == .stored)
  }

  /// A 400 that does not read as vigil's error body is another's (a captive portal's page, a proxy's whose TLS or Host is
  /// set up wrong), which would empty the queue in one tick: the batch stays.
  @Test func a400ThatIsNotVigilsIsLater() async throws {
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

  /// Whatever answers at vigil's address would be held whole in the app's memory, so no more than a bound is read of it, and
  /// one that is longer is vigil's of no kind, whatever stands before the cut: taken for a stored or a refused one, it would
  /// delete a batch that vigil may never have had. The time that its head names counts, and that of its body, which is not
  /// known whole, does not. This one promises 1,000,000 bytes and sends one past the most and then nothing, so a call that
  /// read on would end by its time, of 10 seconds here.
  @Test(
    .timeLimit(.minutes(10)),
    arguments: [
      "200 OK", "400 Bad Request", "429 Too Many Requests", "500 Internal Server Error",
      "503 Service Unavailable",
    ], [AnswerBegun.asVigils, .asNoneOfVigils])
  func anAnswerPastTheMostIsReadNoFurtherAndIsLater(status: String, begun: AnswerBegun) async throws
  {
    let code = try #require(Int(status.prefix(3)))
    let body = try padded(begun, code, to: mostAnswerBytes + 1)
    let head = "HTTP/1.1 \(status)\r\nContent-Length: 1000000\r\n"
    let listener = try Listener([
      Listener.Answer(text: head + "Retry-After: 40\r\n\r\n" + body, after: .isSilent),
      Listener.Answer(text: head + "\r\n" + body, after: .isSilent),
    ])
    defer { listener.stop() }
    let sender = HTTPSender(
      url: try listener.url, key: "key-1", session: HTTPSender.session(timeout: 10))
    let said =
      "http \(code): not vigil's answer, as it is longer than 65536 bytes: \(body.prefix(200))"
    // each before its #expect, which shows no value of a call that it awaits
    let named = await sender.send(batch)
    #expect(
      named == .later(said, after: code == 429 || code == 503 ? .seconds(40) : nil),
      "what its head says is taken")
    let unnamed = await sender.send(batch)
    #expect(unnamed == .later(said))
  }

  /// An answer of exactly the most bytes that are read is whole.
  @Test func anAnswerOfTheMostBytesIsRead() async throws {
    StubProtocol.answer = (200, try padded(.asVigils, 200, to: mostAnswerBytes))
    #expect(try await sender().send(batch) == .stored)
    StubProtocol.answer = (400, try padded(.asVigils, 400, to: mostAnswerBytes))
    #expect(try await sender().send(batch) == .refused("not now"))
    StubProtocol.answer = (503, try padded(.asVigils, 503, to: mostAnswerBytes))
    #expect(try await sender().send(batch) == .later("http 503: not now", after: .seconds(7)))
    let page = try padded(.asNoneOfVigils, 200, to: mostAnswerBytes)
    StubProtocol.answer = (200, page)
    #expect(
      try await sender().send(batch) == .later("http 200: not vigil's answer: \(page.prefix(200))"))
  }

  /// An answer of `code` in `bytes` bytes. vigil's own has spaces behind it, so that any part that ends in them reads as the
  /// whole does.
  private func padded(_ begun: AnswerBegun, _ code: Int, to bytes: Int) throws -> String {
    let text =
      switch begun {
      case .asNoneOfVigils: String(repeating: "x", count: bytes)
      case .asVigils where code == 200: storedAnswer
      case .asVigils:
        #"{"errors":[{"code":"CODE","detail":"not now","status":"\#(code)","title":"Title","#
          + #""meta":{"retry_after_seconds":7}}]}"#
      }
    return text + String(repeating: " ", count: bytes - text.utf8.count)
  }

  /// No later try could write it either, so the recorder drops it, with a line that names the field.
  @Test func aBatchJSONCannotHoldIsRefusedWithItsFieldAndWhy() async throws {
    var unwritable = batch
    unwritable.records = [error("nav login", at: Date(timeIntervalSince1970: .infinity))]
    #expect(
      try await sender().send(unwritable)
        == .refused("the body: records[0].loggedError.at: a time outside the years -9999 to 9999"))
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

  /// Else the call would hold up every send of the launch, and nothing would say so. The call's time here is what a slow machine
  /// may need to write the answer's head. An answer that is silent would end by URLSession's own wait for a byte too, of 60 s,
  /// which is within the test's limit: that the call has its own time is asked of its session.
  @Test(.timeLimit(.minutes(10)), arguments: [Listener.Answer.After.isSilent, .trickles])
  func anAnswerThatDoesNotEndFailsItsSendAlone(after head: Listener.Answer.After) async throws {
    let listener = try Listener([
      Listener.Answer(text: "HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\n", after: head)
    ])
    defer { listener.stop() }
    let session = HTTPSender.session(timeout: 5)
    let sender = HTTPSender(url: try listener.url, key: "key-1", session: session)
    let sent = await sender.send(batch)
    guard case .later = sent else {
      Issue.record(
        "a batch whose answer never ends was to be kept for later, and its send gave \(sent)")
      return
    }
    #expect(listener.headsWritten == 1, "its answer's end was waited for, and not its head")
    #expect(
      session.configuration.timeoutIntervalForResource == 5, "the session of this call")
    #expect(
      HTTPSender.session().configuration.timeoutIntervalForResource == HTTPSender.callTimeout,
      "the session an app sends by")
  }

  /// What refuses at once, as a proxy may, answers a batch of 5 MB with none of its body read, and closes, which resets the
  /// connection. URLSession gives the answer in some calls and loses it in others, so what is held is what follows of each: an
  /// answer that was read is acted on, and one that was lost is a failed send, which names no time and so waits by the backoff.
  @Test(.timeLimit(.minutes(10)), arguments: ["400 Bad Request", "429 Too Many Requests"])
  func anAnswerBeforeALargeBodyIsReadIsTakenOrAFailedSend(status: String) async throws {
    let code = try #require(Int(status.prefix(3)))
    let text = Listener.Answer.whole(
      status, headers: ["Retry-After: 40"], body: refusal(code, "not now")
    ).text
    let listener = try Listener([Listener.Answer(text: text, isBeforeTheBody: true)])
    defer { listener.stop() }
    let sender = HTTPSender(
      url: try listener.url, key: "key-1", session: HTTPSender.session(timeout: 30))
    var large = batch
    let message = String(repeating: "x", count: 1_000_000)
    large.records = (0..<5).map { error(message, at: Date(timeIntervalSince1970: Double($0))) }
    let sent = await sender.send(large)
    if case .later(let reason, let after) = sent, !reason.hasPrefix("http ") {
      #expect(after == nil, "\(reason)")
      return
    }
    #expect(
      sent
        == (code == 400 ? .refused("not now") : .later("http 429: not now", after: .seconds(40))))
  }

  @Test func aRequestTheNetworkFailsIsLater() async throws {
    StubProtocol.failure = URLError(.notConnectedToInternet)
    let sent = try await sender().send(batch)
    guard case .later(let reason, _) = sent else {
      Issue.record(
        "a batch that never reached vigil was to be kept for later, and its send gave \(sent)")
      return
    }
    #expect(!reason.isEmpty)
  }
}
