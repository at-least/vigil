import Budget
import Domain
import Foundation
import MarkRuns

/// The fields of an MXDiagnosticPayload's jsonRepresentation this server reads, named as an iPhone wrote them
/// (server/testdata/ios/crash-diagnostic.json).
private struct Payload: Decodable {
  struct CrashDiagnostic: Decodable {
    struct MetaData: Decodable {
      var exceptionType: Readable<WholeNumber<Int>>?
      var signal: Readable<WholeNumber<Int>>?
      var terminationReason: String?
    }
    struct Tree: Decodable {
      struct Stack: Decodable {
        var threadAttributed: Bool?
        var callStackRootFrames: Readable<Path>?
      }
      var callStacks: [Stack]?
    }
    var diagnosticMetaData: MetaData?
    var callStackTree: Tree?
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
  var crashDiagnostics: [CrashDiagnostic]?
}

/// No budget is drawn: JSONDecoder bounds the payload's nesting, and the loops walk a path of it.
func readDiagnostic(_ body: Data) throws(Unresolved) -> SentReport {
  guard isUTF8(json: body) else { throw .notAMetricKitPayload }
  let payload: Payload
  do {
    payload = try JSONDecoder().decode(Payload.self, from: body)
  } catch {
    throw .notAMetricKitPayload
  }
  guard let crash = payload.crashDiagnostics?.first else {
    return SentReport(outcome: .other, unreadTrace: nil, exceptions: [])
  }
  let meta = crash.diagnosticMetaData
  let signal = meta?.signal?.value.map { signals[$0.value] ?? String($0.value) }
  let message = [signal, meta?.terminationReason].compactMap { $0 }.joined(separator: ": ")
  let stack = crash.callStackTree?.callStacks?.first { $0.threadAttributed == true }?
    .callStackRootFrames
  if let stack, stack.value == nil {
    // the crash is told by the frames of this one thread
    throw .notAMetricKitPayload
  }
  let frames = (stack?.value?.frames ?? []).enumerated().map { index, frame in
    SentFrame.native(
      SentNativeFrame(
        binary: frame.binaryName,
        debugID: frame.binaryUUID.map { DebugID(kind: .machO, id: $0.lowercased()) },
        offset: frame.offset, isReturnAddress: index > 0, function: nil))
  }
  return SentReport(
    outcome: .crash, unreadTrace: nil,
    exceptions: [
      SentException(
        type: meta?.exceptionType?.value.map { machExceptions[$0.value] ?? String($0.value) }
          ?? "crash",
        message: message.isEmpty ? nil : message, frames: frames)
    ])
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
