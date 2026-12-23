import Foundation
import Synchronization
import Testing
import VigilWire

@testable import VigilSDK

/// Gives a test a folder of its own, deleted at its end, passed or failed, which `temporaryDirectory()` makes its folders
/// in, once each recorder the test made (`endedBeforeItsFolderGoes`) has ended: one still at work would lose a file it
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
      place.endRecorders()
      try? FileManager.default.removeItem(at: place.folder)
      throw error
    }
    place.endRecorders()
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

    /// Stops each, which cancels its timer, and waits for what its queue was given. One that is gone has none left, as its
    /// queue's work and its timer each hold it.
    func endRecorders() {
      let made = recorders.withLock { $0.compactMap(\.recorder) }
      for recorder in made { recorder.stop(TestEnded()) }
      for recorder in made { recorder.settle() }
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

/// `recorder`, which has ended before the test's folder is deleted: every way a test makes a recorder gives it by this.
func endedBeforeItsFolderGoes(_ recorder: Recorder) -> Recorder {
  if let own = OwnFolder.current {
    own.add(recorder)
  } else {
    Issue.record(hasNoFolder)
  }
  return recorder
}

let installA = "01020304-0506-0708-090a-0b0c0d0e0f10"

func launch(_ version: String, install: String = installA) -> API.Launch {
  API.Launch(
    installID: install, version: version, build: "227", environment: .production,
    osVersion: "18.2",
    deviceModel: "iPad16,10",
    platform: .ios(API.IOSBuild(executableUUID: installA, appBinaries: ["Shop"])),
    sampled: true, rate: 1, threshold: .error
  )
}

/// Where a test's lines are logged from.
let site = API.SwiftSite(fileID: "Shop/Tests.swift", function: "run()", line: 1)

/// A line as the SDK writes it, with no attributes and in no operation.
func line(_ message: String, at: Date = Date(timeIntervalSince1970: 0.001)) -> API.LogLine {
  API.LogLine(at: at, severity: .info, message: message, attributes: [])
}

extension API.SendRecords.Input {
  var version: String { launch.version }
  /// The lines the batch holds.
  var logs: [API.LogLine] {
    records.compactMap {
      if case .line(let line) = $0 { line } else { nil }
    }
  }
  /// The records of the batch that are no line: its reports.
  var reports: [API.BatchRecord] {
    records.filter {
      if case .line = $0 { false } else { true }
    }
  }
  var messages: [String] { logs.map(\.message) }
  /// The operations the batch holds.
  var operations: [API.Operation] {
    records.compactMap {
      if case .operation(let operation) = $0 { operation } else { nil }
    }
  }
  /// The errors the app logged that the batch holds.
  var loggedErrors: [API.LoggedError] {
    records.compactMap {
      if case .loggedError(let logged) = $0 { logged } else { nil }
    }
  }
  /// Its reports, each as a test names it.
  var payloads: [String] {
    records.compactMap {
      switch $0 {
      case .line: nil
      case .metricKitDiagnostic(let diagnostic): diagnostic.payloadJSON
      case .androidExit(let exit): "an Android exit record: \(exit)"
      case .loggedError(let logged): "a logged error: \(logged.message)"
      case .operation(let operation): "an operation: \(operation.name)"
      }
    }
  }
}

func sealed(_ queue: LogQueue) throws -> [API.SendRecords.Input] {
  try queue.batches().map { try #require(try queue.read($0)) }
}

/// What a process killed mid-write leaves at the end of `current.items`.
func cutLineAtTheEnd(of dir: URL, _ bytes: [UInt8]) throws {
  let handle = try FileHandle(forWritingTo: dir.appendingPathComponent("current.items"))
  try handle.seekToEnd()
  try handle.write(contentsOf: Data(bytes))
  try handle.close()
}

/// Settings as `vigil-admin service set` writes them, no budget unless named.
func settings(
  rate: Double, threshold: API.LogSeverity = .error, budgets: [API.OperationBudget] = []
) -> API.Settings {
  API.Settings(rate: rate, threshold: threshold, budgets: budgets)
}

/// vigil's answer of a stored batch or a settings call, at the rate 1.
let storedAtOne = Sent.stored(settings(rate: 1))

final class FakeSender: Sender {
  /// What the sender was asked, in order: a batch sent, or a settings call.
  enum Call: Equatable {
    case send(API.SendRecords.Input)
    case ask(API.GetSettings.Input)
  }

  /// Signalled by each send, for a test that waits for one the recorder makes by itself.
  let arrived = DispatchSemaphore(value: 0)
  private let keptCalls = Mutex<[Call]>([])
  private let keptAnswer = Mutex(storedAtOne)
  private let keptAskAnswer = Mutex(storedAtOne)

  var calls: [Call] { keptCalls.withLock { $0 } }
  var sent: [API.SendRecords.Input] {
    calls.compactMap {
      if case .send(let batch) = $0 { batch } else { nil }
    }
  }
  var asked: [API.GetSettings.Input] {
    calls.compactMap {
      if case .ask(let call) = $0 { call } else { nil }
    }
  }
  /// What a batch sent is answered.
  var answer: Sent {
    get { keptAnswer.withLock { $0 } }
    set { keptAnswer.withLock { $0 = newValue } }
  }
  /// What a settings call is answered.
  var askAnswer: Sent {
    get { keptAskAnswer.withLock { $0 } }
    set { keptAskAnswer.withLock { $0 = newValue } }
  }

  func send(_ batch: API.SendRecords.Input) -> Sent {
    keptCalls.withLock { $0.append(.send(batch)) }
    defer { arrived.signal() }
    return answer
  }

  func ask(_ call: API.GetSettings.Input) -> Sent {
    keptCalls.withLock { $0.append(.ask(call)) }
    return askAnswer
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
