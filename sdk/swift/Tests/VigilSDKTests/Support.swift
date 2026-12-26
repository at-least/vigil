import Foundation
import Synchronization
import Testing
import VigilWire

@testable import VigilSDK

/// Gives a test a folder of its own, deleted at its end, passed or failed, which `temporaryDirectory()` makes its folders
/// in, once each recorder the test made (`endedBeforeItsFolderGoes`) has stopped: one still at work would lose a file it
/// deletes, or make its folder again.
struct OwnFolder: TestTrait, TestScoping {
  @TaskLocal static var current: OwnFolder.Place?

  func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    let place = try Place()
    do {
      try await Self.$current.withValue(place) { try await function() }
    } catch {
      await place.endRecorders()
      try? FileManager.default.removeItem(at: place.folder)
      throw error
    }
    await place.endRecorders()
    try FileManager.default.removeItem(at: place.folder)
  }

  /// A test's folder, and the recorders that may work in it.
  final class Place: Sendable {
    let folder: URL
    /// None is kept alive: a test may ask that its recorder goes by itself.
    private let recorders = Mutex<[Made]>([])

    private struct Made: Sendable {
      weak let recorder: Recorder?
    }

    init() throws {
      folder = FileManager.default.temporaryDirectory.appending(path: "vigil-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func add(_ recorder: Recorder) {
      recorders.withLock { $0.append(Made(recorder: recorder)) }
    }

    /// Stops each, which cancels its timer, and waits for what its queue was given: a send still under way is not waited
    /// for, as its answer does nothing once the recorder stopped. One that is gone has none left, as its queue's work and
    /// its timer each hold it.
    func endRecorders() async {
      let made = recorders.withLock { $0.compactMap(\.recorder) }
      for recorder in made { recorder.stop(TestEnded()) }
      for recorder in made { await recorder.settleWrites() }
    }
  }
}

extension Trait where Self == OwnFolder {
  static var ownFolder: Self { Self() }
}

private let hasNoFolder: Comment =
  "the test has no folder of its own: write @Test(.ownFolder)"

/// A new folder in the test's own.
func temporaryDirectory() throws -> URL {
  let own = try #require(OwnFolder.current, hasNoFolder)
  let dir = own.folder.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
  return dir
}

/// `recorder`, which has stopped before the test's folder is deleted: every way a test makes a recorder gives it by this.
func endedBeforeItsFolderGoes(_ recorder: Recorder) -> Recorder {
  if let own = OwnFolder.current {
    own.add(recorder)
  } else {
    Issue.record(hasNoFolder)
  }
  return recorder
}

let installA = "01020304-0506-0708-090a-0b0c0d0e0f10"

func launch(_ version: String, install: String = installA) -> API.AppLaunch {
  API.AppLaunch(
    installID: install, version: version, build: "227", environment: .production,
    osVersion: "18.2",
    deviceModel: "iPad16,10",
    platform: .ios(API.IOSBuild(executableUUID: installA, appBinaries: ["Shop"])),
    startedAt: Date(timeIntervalSince1970: 999))
}

/// Where a test's lines are logged from.
let site = API.SwiftSite(fileID: "Shop/Tests.swift", function: "run()", line: 1)

func site(_ line: Int) -> API.SwiftSite {
  API.SwiftSite(fileID: "Shop/Checkout.swift", function: "pay(for:)", line: line)
}

/// A line as the SDK keeps it, with no attributes.
func line(_ message: String, at: Date = Date(timeIntervalSince1970: 0.001)) -> API.LineBefore {
  API.LineBefore(at: at, severity: .info, message: message, attributes: [])
}

/// An error of the app's, logged at a site that no other of its `message` was.
func error(_ message: String, at: Date = Date(timeIntervalSince1970: 0.005)) -> API.AppRecord {
  .loggedError(
    API.AppError(
      at: at, severity: .error, message: message, attributes: [], count: 1,
      site: .swift(API.SwiftSite(fileID: "Shop/Cart.swift", function: message, line: 1)),
      before: []))
}

/// The words of the app that the tests are of.
enum Declined: String, Vigil.Word {
  case noStock, card
}

/// A word of a text that a test makes.
struct AnyWord: Vigil.Word {
  let word: String
}

extension API.AppRecord {
  var operation: API.AppOperation? {
    if case .operation(let operation) = self { operation } else { nil }
  }
  var error: API.AppError? { if case .loggedError(let error) = self { error } else { nil } }
  var diagnostic: API.AppDiagnostic? {
    if case .metricKitDiagnostic(let diagnostic) = self { diagnostic } else { nil }
  }
  var lines: API.KeptLines? { if case .lines(let lines) = self { lines } else { nil } }
  var dropped: API.Dropped? { if case .dropped(let dropped) = self { dropped } else { nil } }
}

extension [API.AppRecord] {
  var operations: [API.AppOperation] { compactMap(\.operation) }
  var errors: [API.AppError] { compactMap(\.error) }
}

extension [API.SendBatch.Input] {
  var operations: [API.AppOperation] { flatMap(\.records).operations }
  var errors: [API.AppError] { flatMap(\.records).errors }
  var diagnostics: [API.AppDiagnostic] { flatMap(\.records).compactMap(\.diagnostic) }
  var lines: [API.KeptLines] { flatMap(\.records).compactMap(\.lines) }
  /// What the batches count as thrown away, each as `what count`.
  var dropped: [String] {
    flatMap(\.records).compactMap(\.dropped).map { "\($0.what.rawValue) \($0.count)" }
  }
  var withRecords: [API.SendBatch.Input] { filter { !$0.records.isEmpty } }
}

extension [API.LineBefore] {
  var messages: [String] { map(\.message) }
}

/// The names of the files in `dir` that end in `suffix`, in order.
func files(in dir: URL, endingIn suffix: String) throws -> [String] {
  try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(suffix) }
    .sorted()
}

/// The names of the batches in a queue's folder, in order.
func batchNames(in dir: URL) throws -> [String] { try files(in: dir, endingIn: ".batch") }

/// The batches that wait in `dir`, oldest first.
func sealed(in dir: URL) throws -> [SealedBatch] {
  let queue = BatchQueue(dir: dir, say: { Issue.record("a batch did not read: \($0)") })
  return try queue.batches().map {
    try #require(try queue.read($0, at: Date(timeIntervalSince1970: 0)))
  }
}

/// The messages of the lines that the ring in `dir` holds.
func kept(in dir: URL) throws -> [String] {
  let ring = Ring(
    file: dir.appending(path: "ring.lines"), say: { Issue.record("a line did not read: \($0)") })
  return try ring.all().lines.messages
}

/// What a process killed mid-write leaves at the end of the file `name`.
func cutLine(_ text: String, atTheEndOf name: String, in dir: URL) throws {
  try append(Data(text.utf8), to: dir.appending(path: name))
}

final class FakeSender: Sender {
  private struct State {
    var sent: [API.SendBatch.Input] = []
    var answer = Sent.stored
  }

  private let state = Mutex(State())
  /// How a test answers a batch by what it is or by how many came: `answer` where nil.
  private let answering: (@Sendable (API.SendBatch.Input) -> Sent)?

  init(_ answering: (@Sendable (API.SendBatch.Input) -> Sent)? = nil) { self.answering = answering }

  /// What it was asked to send, in order.
  var sent: [API.SendBatch.Input] { state.withLock { $0.sent } }
  /// What a batch sent is answered.
  var answer: Sent {
    get { state.withLock { $0.answer } }
    set { state.withLock { $0.answer = newValue } }
  }

  func forget() { state.withLock { $0.sent = [] } }

  func send(_ batch: API.SendBatch.Input) async -> Sent {
    let answer = state.withLock {
      $0.sent.append(batch)
      return $0.answer
    }
    return answering?(batch) ?? answer
  }
}

/// A sender that answers a call when the test does, so a test sees what the recorder does while a send is under way.
final class HeldSender: Sender {
  /// A call the recorder made and awaits the answer of.
  struct Held: Sendable {
    let batch: API.SendBatch.Input
    fileprivate let answers: AsyncStream<Sent>.Continuation

    func answer(_ sent: Sent) { answers.yield(sent) }
  }

  /// How long a call waits for the test's answer, and a test for the next call: none waits so long but where what the
  /// one waits for never comes, and the test fails then instead of never ending. Under `neverTicks`, as the timer's first tick
  /// would send what the recorder failed to send without it.
  private static let limit = Duration.seconds(600)
  private let made = AsyncStream.makeStream(of: Held.self)
  private let keptCount = Mutex(0)

  /// How many calls the recorder made.
  var count: Int { keptCount.withLock { $0 } }

  /// The next call the recorder makes, or made and the test has not taken yet, waited for.
  func next() async throws -> Held {
    let limit = Task { [made] in
      try await Task.sleep(for: Self.limit)
      made.continuation.finish()
    }
    defer { limit.cancel() }
    var calls = made.stream.makeAsyncIterator()
    return try #require(await calls.next(), "the recorder made no call in \(Self.limit)")
  }

  func send(_ batch: API.SendBatch.Input) async -> Sent {
    let (stream, answers) = AsyncStream.makeStream(of: Sent.self)
    keptCount.withLock { $0 += 1 }
    made.continuation.yield(Held(batch: batch, answers: answers))
    let limit = Task {
      try await Task.sleep(for: Self.limit)
      answers.finish()
    }
    defer { limit.cancel() }
    for await sent in stream { return sent }
    Issue.record(
      "the test answered no call in \(Self.limit), as what it waits for waits for one: \(batch)")
    return .later("the test did not answer")
  }
}

final class Clock: Sendable {
  private let keptNow = Mutex(Date(timeIntervalSince1970: 1000))
  var now: Date {
    get { keptNow.withLock { $0 } }
    set { keptNow.withLock { $0 = newValue } }
  }
}

final class Said: Sendable {
  private let keptLines = Mutex<[String]>([])
  var lines: [String] { keptLines.withLock { $0 } }
  func append(_ line: String) { keptLines.withLock { $0.append(line) } }
}

/// Why a recorder that a test made stops at the test's end, in words that are the same on each system.
struct TestEnded: Error, CustomStringConvertible {
  let description = "the test ended"
}

/// The interval of a timer that ticks after each test's end.
let neverTicks: TimeInterval = 3_600

/// A device that a test's launches run on, its folder given to each.
struct Device {
  let sender = FakeSender()
  let clock = Clock()
  let said = Said()

  var sent: [API.SendBatch.Input] { sender.sent }

  func recorder(
    dir: URL? = nil, version: String = "2.2", limits: BatchQueue.Limits = .app,
    tickInterval: TimeInterval = neverTicks, sender other: (any Sender)? = nil,
    elapsedMs: (@Sendable () -> Int64)? = nil, whenTimerIsCancelled: (@Sendable () -> Void)? = nil
  ) throws -> Recorder {
    let clock = clock
    let said = said
    return endedBeforeItsFolderGoes(
      Recorder(
        dir: try dir ?? temporaryDirectory(), launch: launch(version), sender: other ?? sender,
        now: { clock.now }, elapsedMs: elapsedMs ?? { milliseconds(clock.now) },
        say: { said.append($0) }, limits: limits, tickInterval: tickInterval,
        whenTimerIsCancelled: whenTimerIsCancelled))
  }

  /// A launch as `Vigil.start` opens it.
  func open(_ dir: URL, version: String) -> Recorder {
    let said = said
    let clock = clock
    return endedBeforeItsFolderGoes(
      Vigil.open(
        dir: dir, launch: { launch(version, install: $0) }, sender: sender, now: { clock.now },
        elapsedMs: { milliseconds(clock.now) }, say: { said.append($0) }))
  }
}
