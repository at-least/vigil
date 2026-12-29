import AsyncHTTPClient
import Foundation
import Logging
import Synchronization
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

private func configuration(
  url: String = "http://127.0.0.1:1", key: String = aKey, service: String = shop,
  version: String = "0c9e01", host: String = "web-1"
) throws -> Vigil.Configuration {
  Vigil.Configuration(
    url: try #require(URL(string: url)), key: key, service: service, version: version,
    environment: .production, host: host)
}

/// What vigil would refuse of every batch is refused at the start, before the server serves.
@Test func aSetUpVigilWouldRefuseIsRefusedAtTheStart() async throws {
  let cases: [(Vigil.Configuration, SetUpRefusal)] = [
    (try configuration(url: "vigil.example.com"), .notAURL("vigil.example.com")),
    (try configuration(url: "ftp://vigil.example.com"), .notAURL("ftp://vigil.example.com")),
    (try configuration(url: "https://ann:k3yword@vigil.example.com"), .namesAUser),
    (try configuration(url: "https://k3yword@vigil.example.com"), .namesAUser),
    (try configuration(url: "ann:k3yword@vigil.example.com"), .namesAUser),
    (try configuration(service: "Shop"), .notAServersName("Shop")),
    (try configuration(service: ""), .notAServersName("")),
    (try configuration(service: "1shop"), .notAServersName("1shop")),
    (try configuration(service: "ios"), .notAServersName("ios")),
    (
      try configuration(service: String(repeating: "a", count: maxNameLength + 1)),
      .notAServersName(String(repeating: "a", count: maxNameLength + 1))
    ),
    (try configuration(key: ""), .empty(.key)),
    (try configuration(version: ""), .empty(.version)),
    (try configuration(host: ""), .empty(.host)),
    (
      try configuration(version: String(repeating: "é", count: maxSetUpBytes / 2) + "a"),
      .tooLong(.version, bytes: maxSetUpBytes + 1, most: maxSetUpBytes)
    ),
    (
      try configuration(host: String(repeating: "a", count: maxSetUpBytes + 1)),
      .tooLong(.host, bytes: maxSetUpBytes + 1, most: maxSetUpBytes)
    ),
  ]
  for (configuration, refusal) in cases {
    let served = Mutex(false)
    await #expect(throws: refusal) {
      try await Vigil.run(configuration) { _ in served.withLock { $0 = true } }
    }
    #expect(!served.withLock { $0 })
    #expect(refusal.description.contains(": give "))
    #expect(!refusal.description.contains("k3y"))
  }
}

/// Another text in the key's place is no key of vigil's, and whoever reads the refusal is shown nothing of it.
@Test func aTextThatIsNoKeyIsRefusedAtTheStart() async throws {
  for text in [
    "k", "\"", aKey + "\n", aKey + " ", String(aKey.dropLast()), aKey + "0", aKey.uppercased(),
    String(aKey.dropLast()) + "g", String(aKey.dropLast()) + "é", String(aKey.dropLast(2)) + "é",
    String(repeating: aKey, count: 1_000),
  ] {
    let configuration = try configuration(key: text)
    let served = Mutex(false)
    await #expect(throws: SetUpRefusal.notAKey, "\(text.prefix(80))") {
      try await Vigil.run(configuration) { _ in served.withLock { $0 = true } }
    }
    #expect(!served.withLock { $0 })
  }
  let said = SetUpRefusal.notAKey.description
  #expect(said.contains("64 lower-case hex digits"), "\(said)")
}

/// A batch leaves this room beside its records, so none is past ingest's limit for what the server is set up with.
@Test func aBatchsOwnFieldsFitTheirRoomWhateverIsSetUp() throws {
  // six bytes in JSON for one here, the most
  let longest = String(repeating: "\u{1}", count: maxSetUpBytes)
  let process = try configuration(
    service: String(repeating: "a", count: maxNameLength), version: longest, host: longest
  ).process(startedAt: Date())
  let now = Date()
  let batch = API.SendServerBatch.Input(
    batchID: UUID().uuidString.lowercased(), sentAt: now, process: process,
    records: DroppedCounts(batches: .max, records: .max).records(at: now) + [
      .stopped(API.Stopped(at: now))
    ])
  let bytes = try JSONEncoder().encode(batch).count
  #expect(bytes > maxSetUpBytes * 12)
  #expect(bytes <= batchFieldsBytes)
}

/// Whoever holds the key can write the project's server records, and a server may log what it was set up with.
@Test func aConfigurationsTextsHoldNoKey() throws {
  let configuration = try configuration()
  var dumped = ""
  dump(configuration, to: &dumped)
  for text in [String(describing: configuration), String(reflecting: configuration), dumped] {
    #expect(!text.contains(aKey), "\(text)")
    // the rest is what its reader looks for
    #expect(text.contains(shop), "\(text)")
  }
}

/// The password in an address is no key of vigil's, and `run` refuses it: a server may log what it was set up with before.
@Test func aConfigurationsTextsHoldNoPassword() throws {
  let configuration = try configuration(url: "https://ann:s3cret@vigil.example.com")
  var dumped = ""
  dump(configuration, to: &dumped)
  for text in [String(describing: configuration), String(reflecting: configuration), dumped] {
    #expect(!text.contains("s3cret"), "\(text)")
    #expect(!text.contains("ann"), "\(text)")
    #expect(text.contains("not shown, as it holds a user or a password"), "\(text)")
  }
}

@Test func aProcessIsAnInstanceOfItsOwn() throws {
  let configuration = try configuration()
  let first = try configuration.process(startedAt: Date())
  let second = try configuration.process(startedAt: Date())
  #expect(first.instance != second.instance)
  #expect(first.instance == first.instance.lowercased())
  #expect(UUID(uuidString: first.instance) != nil)
  #expect([first.service, first.version, first.host] == [shop, "0c9e01", "web-1"])
  #expect(first.environment == .production)
}

/// A process has one tracer, which the server may have set up before it calls `run`: its own, or that of a `run` still
/// going, for which a recorder of the test's stands here. AsyncHTTPClient takes it where it is told of none, and each send
/// would be a span of the server's.
@Test func theSDKTracesNoSendWhereTheProcessHasATracer() async {
  await #expect(processExitsWith: .success) {
    let recorder = makeRecorder()
    InstrumentationSystem.bootstrap(VigilTracer(recorder: recorder))
    try await runToALoss(url: "http://127.0.0.1:1")
    #expect(recorder.sent().isEmpty)
  }
}

/// A vigil that does not answer costs the server nothing it does: `run` gives what the server gave, or threw.
@Test func aServerRunsWithNoVigilToSendTo() async throws {
  struct Stopped: Error {}
  let answer = try await Vigil.run(configuration()) { vigil in
    vigil.tracer.startSpan("GET /cart", context: .topLevel).end()
    return 7
  }
  #expect(answer == 7)
  await #expect(throws: Stopped.self) {
    try await Vigil.run(configuration()) { _ in throw Stopped() }
  }
}

/// Runs `Vigil.run` to `url` as a server does that ends with a request vigil cannot be told of: the stop says on standard
/// error what is lost, before `run` returns.
private func runToALoss(url: String) async throws {
  try await Vigil.run(configuration(url: url)) { vigil in
    vigil.tracer.startSpan("GET /cart", context: .topLevel).end()
  }
}

/// What the process of an exit test wrote on its standard error.
private func said(_ result: ExitTest.Result?) -> String {
  String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
}

/// The set-up that DESIGN.md asks for, but for its two calls, compiles and serves.
@Test func aServerThatForgotItsBootstrapsIsToldAtItsEnd() async {
  let result = await #expect(
    processExitsWith: .success, observing: [\.standardErrorContent]
  ) {
    try await Vigil.run(configuration()) { _ in }
  }
  for bootstrap in Bootstrap.allCases {
    #expect(said(result).contains(bootstrap.call), "\(said(result))")
  }
}

/// swift-log and swift-distributed-tracing let a process make each call once: a server that logs already and added the
/// one it was given would end at its next start.
@Test func theLineOfAForgottenBootstrapSaysThatACallThereAlreadyIsChanged() async {
  let result = await #expect(
    processExitsWith: .success, observing: [\.standardErrorContent]
  ) {
    LoggingSystem.bootstrap { StreamLogHandler.standardError(label: $0) }
    try await Vigil.run(configuration()) { vigil in
      InstrumentationSystem.bootstrap(vigil.tracer)
    }
  }
  let said = said(result)
  #expect(said.contains(Bootstrap.logging.call), "\(said)")
  #expect(!said.contains(Bootstrap.tracing.call), "\(said)")
  #expect(said.contains("a second one ends it"), "\(said)")
  // its own handler is kept
  #expect(
    said.contains(
      "add none and change its LoggingSystem.bootstrap to the one given, with its own handler in the place of "
        + "StreamLogHandler.standardError"), "\(said)")
}

/// A server that makes handlers of its own for each label meets this one, and none of its lines.
@Test func theLoggerThatLooksForABootstrapIsLabelledVigilAndLogsNothing() async {
  let result = await #expect(
    processExitsWith: .success, observing: [\.standardErrorContent]
  ) {
    try await Vigil.run(configuration()) { vigil in
      LoggingSystem.bootstrap { label in
        say("made for \(label)")
        return MultiplexLogHandler([StreamLogHandler.standardError(label: label), vigil.logHandler])
      }
      InstrumentationSystem.bootstrap(vigil.tracer)
    }
  }
  let lines = said(result).split(separator: "\n")
  // the SDK's own are of the stop that vigil could not be told of
  #expect(lines.filter { !$0.hasPrefix("vigil: ") } == ["made for vigil"], "\(lines)")
}

/// Writes a line on the standard error of an exit test's process.
private func say(_ line: String) {
  FileHandle.standardError.write(Data("\(line)\n".utf8))
}

/// It made no Logger, at which alone `LoggingSystem` asks for the handler it was given.
@Test func aQuietServerThatIsSetUpIsToldOfNoBootstrap() async {
  let result = await #expect(
    processExitsWith: .success, observing: [\.standardErrorContent]
  ) {
    try await Vigil.run(configuration()) { vigil in
      LoggingSystem.bootstrap { label in
        MultiplexLogHandler([StreamLogHandler.standardError(label: label), vigil.logHandler])
      }
      InstrumentationSystem.bootstrap(vigil.tracer)
    }
  }
  #expect(!said(result).contains("bootstrap"), "\(said(result))")
}

/// It may have failed at what it does before them.
@Test func aServerThatThrewIsToldOfNoBootstrap() async {
  struct NoDatabase: Error {}
  let result = await #expect(
    processExitsWith: .success, observing: [\.standardErrorContent]
  ) {
    await #expect(throws: NoDatabase.self) {
      try await Vigil.run(configuration()) { _ in throw NoDatabase() }
    }
  }
  #expect(!said(result).contains("bootstrap"), "\(said(result))")
}

/// The collector of the server's log has died: a line to a pipe with no reader raises SIGPIPE, which ends a process that
/// takes it as it began. The name does not resolve, so a send to it fails before swift-nio makes a socket, at which it
/// would have a process on Linux ignore the signal, once. A server that made one before, and set the signal back to its
/// default, is not helped by that.
@Test(arguments: ["http://nohost.invalid", "http://127.0.0.1:1"], [false, true])
func aServerGoesOnWhenStandardErrorsReaderIsGone(url: String, madeASocketBefore: Bool) async {
  await #expect(processExitsWith: .exitCode(7)) { [url, madeASocketBefore] in
    if madeASocketBefore {
      try await runToALoss(url: "http://127.0.0.1:1")
    }
    signal(SIGPIPE, SIG_DFL)
    var ends: [Int32] = [0, 0]
    guard unsafe pipe(&ends) == 0, dup2(ends[1], STDERR_FILENO) == STDERR_FILENO else { exit(1) }
    close(ends[0])
    close(ends[1])
    try await runToALoss(url: url)
    exit(7)
  }
}

/// A server may close its standard error: the SDK's line is dropped.
@Test func aServerGoesOnWhenItClosedItsStandardError() async {
  await #expect(processExitsWith: .exitCode(7)) {
    try FileHandle.standardError.close()
    try await runToALoss(url: "http://127.0.0.1:1")
    exit(7)
  }
}

/// What the sender says of a failed send is a line on standard error, so it holds nothing of the request's headers.
@Test func aFailedSendIsSaidWithoutTheKey() async throws {
  let client = HTTPClient(
    eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: Vigil.clientConfiguration())
  // no header holds a line's end, which the client says with the value it refused
  let transport = HTTPTransport(
    client: client, base: try #require(URL(string: "http://127.0.0.1:1")), key: aKey + "\n")
  let process = try configuration().process(startedAt: Date())
  do throws(OneRPCCallError<HTTPTransport.Failure>) {
    let answer = try await transport.sendServerBatch(
      API.SendServerBatch.Input(
        batchID: UUID().uuidString.lowercased(), sentAt: Date(), process: process, records: []))
    Issue.record("a key that ends in a line's end was sent, and answered: \(answer)")
  } catch {
    let said = "\(error)"
    #expect(said.contains("Invalid header field values"), "\(said)")
    #expect(!said.contains(aKey), "\(said)")
  }
  try await client.shutdown()
}
