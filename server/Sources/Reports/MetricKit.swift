public import Budget
public import Domain
public import Foundation
import MarkRuns

/// The first crash of an MXDiagnosticPayload's jsonRepresentation, named as an iPhone wrote it
/// (server/testdata/ios/crash-diagnostic.json), with the fields this server reads. Of each list one element is read and
/// kept, so what is made of a payload is the frames of one path beside what the decoder holds of the JSON.
private struct Payload: Decodable {
  struct CrashDiagnostic: Decodable {
    struct MetaData: Decodable {
      var exceptionType: Readable<WholeNumber<Int>>?
      var signal: Readable<WholeNumber<Int>>?
      var terminationReason: String?
    }
    struct Tree: Decodable {
      var callStacks: Attributed?
    }
    var diagnosticMetaData: MetaData?
    var callStackTree: Tree?
  }
  /// The stack of the thread that crashed.
  struct Attributed: Decodable {
    struct Stack: Decodable {
      var threadAttributed: Bool?
      var callStackRootFrames: Readable<Path>?
    }
    var stack: Stack?

    init(from decoder: any Decoder) throws {
      var stacks = try decoder.unkeyedContainer()
      // bounded: one turn an element of the JSON, whose bytes are drawn before it is decoded
      while !stacks.isAtEnd {
        let stack = try stacks.decode(Stack.self)
        if stack.threadAttributed == true {
          self.stack = stack
          return
        }
      }
    }
  }
  /// The first element of a list; the others are not read.
  struct First<Element: Decodable>: Decodable {
    var element: Element?

    init(from decoder: any Decoder) throws {
      var list = try decoder.unkeyedContainer()
      element = list.isAtEnd ? nil : try list.decode(Element.self)
    }
  }
  /// A field that a crash may be told without: nil where it is there and cannot be read, which loses it alone.
  struct Readable<Value: Decodable>: Decodable {
    var value: Value?

    init(from decoder: any Decoder) {
      value = try? Value(from: decoder)
    }
  }
  /// The frames of a crash's stack, which is one path: the root is the innermost frame, its one subFrame its caller. Another
  /// root or subFrame is not read. A loop goes down the path, as a type that holds itself takes the thread's stack at each
  /// frame: at 253 of them more, in a debug build, than the 512 KiB of a thread of Swift's concurrency on macOS.
  struct Path: Decodable {
    struct Frame {
      var binaryUUID: String?
      var binaryName: String
      var offset: UInt64
    }
    private enum Key: CodingKey {
      case binaryUUID, binaryName, offsetIntoBinaryTextSegment, subFrames
    }
    var frames: [Frame] = []

    init(from decoder: any Decoder) throws {
      var next = try decoder.unkeyedContainer()
      // bounded: JSONDecoder refuses JSON nested past 512 levels, two of them a frame (253 frames)
      while !next.isAtEnd {
        let frame = try next.nestedContainer(keyedBy: Key.self)
        frames.append(
          Frame(
            binaryUUID: try frame.decodeIfPresent(String.self, forKey: .binaryUUID),
            binaryName: try frame.decode(String.self, forKey: .binaryName),
            offset: try frame.decode(
              WholeNumber<UInt64>.self, forKey: .offsetIntoBinaryTextSegment
            ).value))
        guard try frame.contains(.subFrames) && !frame.decodeNil(forKey: .subFrames) else { return }
        next = try frame.nestedUnkeyedContainer(forKey: .subFrames)
      }
    }
  }
  var crashDiagnostics: First<CrashDiagnostic>?
}

/// The release of a MetricKit payload: that of its first crash, which is the diagnostic read of it, whatever another names;
/// of a payload with no crash, the first that one of its other diagnostics names.
public enum DiagnosticRelease: Equatable, Sendable {
  /// A version and a build, neither empty.
  case named(ReleaseName)
  /// It was read, and names none.
  case unnamed
  /// The payload was not read, or its first crash was not, or it has none and names no release where one was not read:
  /// whose it is nobody knows.
  case unread
}

/// The release of a payload, each diagnostic read by itself: one that is written as none is spoils no other.
private struct NamedRelease: Decodable {
  enum List: String, CodingKey, CaseIterable {
    case crashDiagnostics, hangDiagnostics, cpuExceptionDiagnostics, diskWriteExceptionDiagnostics
    case appLaunchDiagnostics
  }
  struct Diagnostic: Decodable {
    struct Named: Decodable {
      struct MetaData: Decodable {
        var appVersion: String?
        var appBuildVersion: String?
      }
      var diagnosticMetaData: MetaData?
    }
    var release: DiagnosticRelease

    init(from decoder: any Decoder) {
      guard let read = try? Named(from: decoder) else {
        release = .unread
        return
      }
      guard let version = read.diagnosticMetaData?.appVersion, !version.isEmpty,
        let build = read.diagnosticMetaData?.appBuildVersion, !build.isEmpty
      else {
        release = .unnamed
        return
      }
      release = .named(ReleaseName(version: version, build: build))
    }
  }
  var release = DiagnosticRelease.unnamed

  init(from decoder: any Decoder) throws {
    let payload = try decoder.container(keyedBy: List.self)
    // bounded: the lists that a payload has are five
    for list in List.allCases {
      if try !payload.contains(list) || payload.decodeNil(forKey: list) { continue }
      guard var diagnostics = try? payload.nestedUnkeyedContainer(forKey: list) else {
        release = .unread
        // the list may hold a crash, so no other diagnostic's release is taken for the payload's
        if list == .crashDiagnostics { return }
        continue
      }
      // bounded: one turn an element of the JSON, whose bytes are drawn before it is decoded
      while !diagnostics.isAtEnd {
        let read = try diagnostics.decode(Diagnostic.self).release
        // the crash that is read: the release of any other is not its own
        if list == .crashDiagnostics {
          release = read
          return
        }
        switch read {
        case .named(let name):
          release = .named(name)
          return
        case .unnamed: break
        case .unread: release = .unread
        }
      }
    }
  }
}

/// Decodes a payload, and draws what the decoder holds of it meanwhile, which the budget of a payload has
/// (`WorkBudget(decodingJSON:)`); nil where it is none of the type. Those seen are of 20 and 30 KB.
private func decoded<Read: Decodable>(_: Read.Type, _ body: Data, budget: inout WorkBudget)
  throws(TooMuchWork) -> Read?
{
  let decoding = body.count * bytesPerJSONByteDecoded
  try budget.allocate(decoding)
  try budget.step(stepsPerJSONDecoded)
  defer { budget.letGo(decoding) }
  guard isUTF8(json: body) else { return nil }
  return try? JSONDecoder().decode(Read.self, from: body)
}

/// The release that the payload names: `unread` too where reading it costs more than its budget, as the worker then reads it
/// no more than ingest did.
public func release(ofDiagnostic body: Data, budget: inout WorkBudget) -> DiagnosticRelease {
  let read = try? decoded(NamedRelease.self, body, budget: &budget)
  return read?.release ?? .unread
}

/// The payload's first crash. One whose release was not read is none: stored under its launch's release, it would else be
/// that one's crash.
func readDiagnostic(_ body: Data, budget: inout WorkBudget) throws(Unresolved) -> SentReport {
  let payload: Payload?
  do throws(TooMuchWork) {
    payload = try decoded(Payload.self, body, budget: &budget)
  } catch {
    throw .tooMuchWork
  }
  guard let payload, release(ofDiagnostic: body, budget: &budget) != .unread else {
    throw .notAMetricKitPayload
  }
  guard let crash = payload.crashDiagnostics?.element else {
    return SentReport(outcome: .other, unreadTrace: nil, exceptions: [])
  }
  let meta = crash.diagnosticMetaData
  // the type is part of the group's fingerprint and the message is not, so what was not read is said there
  let typeNotRead = meta?.exceptionType.flatMap { $0.value == nil ? "exceptionType not read" : nil }
  let signal = meta?.signal.map { sent in
    sent.value.map { signals[$0.value] ?? String($0.value) } ?? "signal not read"
  }
  let message = [typeNotRead, signal, meta?.terminationReason].compactMap { $0 }
    .joined(separator: ": ")
  let stack = crash.callStackTree?.callStacks?.stack?.callStackRootFrames
  if let stack, stack.value == nil {
    // the crash is told by the frames of this one thread
    throw .notAMetricKitPayload
  }
  var frames: [SentFrame] = []
  var debugIDsLeftOut = 0
  // bounded: `Path` has a frame for every two of the JSON's levels, which JSONDecoder bounds
  for frame in stack?.value?.frames ?? [] {
    let id = frame.binaryUUID.flatMap { DebugID(kind: .machO, sent: $0.lowercased()) }
    if frame.binaryUUID != nil, id == nil { debugIDsLeftOut += 1 }
    frames.append(
      .native(
        SentNativeFrame(
          binary: frame.binaryName, debugID: id, offset: frame.offset,
          isReturnAddress: !frames.isEmpty, function: nil)))
  }
  return SentReport(
    outcome: .crash, unreadTrace: nil,
    exceptions: [
      SentException(
        type: meta?.exceptionType?.value.map { machExceptions[$0.value] ?? String($0.value) }
          ?? "crash",
        message: message.isEmpty ? nil : message, frames: frames)
    ], debugIDsLeftOut: debugIDsLeftOut)
}

// lookup: <mach/exception_types.h>'s names, read by number
private let machExceptions: [Int: String] = [
  1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 4: "EXC_EMULATION",
  5: "EXC_SOFTWARE", 6: "EXC_BREAKPOINT", 7: "EXC_SYSCALL", 8: "EXC_MACH_SYSCALL",
  9: "EXC_RPC_ALERT",
  10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD", 13: "EXC_CORPSE_NOTIFY",
]

// lookup: Darwin's <sys/signal.h> names, read by number
private let signals: [Int: String] = [
  1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 7: "SIGEMT",
  8: "SIGFPE", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS", 13: "SIGPIPE",
  14: "SIGALRM",
  15: "SIGTERM",
]
