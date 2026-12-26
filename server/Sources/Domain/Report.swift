/// Where a report is in the symbolication queue.
public enum Symbolication: Equatable, Sendable, Codable {
  case waiting
  /// The worker read the report, or ingest a server's logged error; each frame says what its symbol file named.
  case done(Resolved)
  /// The worker could not read the report at all.
  case raw(Unresolved)
  /// A file the report needs could not be read: the queue skips it until `nextTryAt`.
  case failed(FailedRead)
  /// A phone's kept lines, which name no frame: they never were in the queue.
  case nothingToRead
}

public struct FailedRead: Equatable, Sendable, Codable {
  public var file: ReportFile
  /// The reads that failed so far, this one counted.
  public var attempts: Int
  public var nextTryAt: Timestamp

  /// The failure after `attempts` earlier ones at `now`: the wait doubles from a minute up to a day, so a file a person
  /// fixes is read within a day and a lasting failure costs a read a day.
  public init(file: ReportFile, earlierAttempts attempts: Int, now: Timestamp) {
    self.file = file
    self.attempts = attempts + 1
    let minute: Int64 = 60_000_000
    let day = 1_440 * minute
    let wait = attempts >= 11 ? day : min(day, minute << Int64(attempts))
    nextTryAt = now.adding(wait)
  }
}

public enum Unresolved: String, Error, Equatable, Sendable, Codable, CaseIterable {
  /// The body is not the JSON of a MetricKit payload, nests its frames past what JSONDecoder reads, has a frame of the
  /// thread that crashed whose offset is no `WholeNumber`, or does not say its release as one does, so that nobody knows
  /// whose crash it is.
  case notAMetricKitPayload
  /// The body is not an android_exit item this build reads.
  case notAnExitRecord
  /// The body is not a logged error this build reads.
  case notALoggedError
  /// The body's file is gone: nothing can read the report again.
  case bodyMissing
  /// Reading the body took more work than a report of its size needs, or its symbol files together are larger than a
  /// report's may be.
  case tooMuchWork
  /// Its reading began as often as one may and never ended: vigil ended first each time, killed or crashed, as where the
  /// reading takes more memory than the machine has.
  case neverEnded
}

/// A file a report's reading needs.
public enum ReportFile: Equatable, Sendable, Codable {
  case body
  case symbolFile(DebugID)
}

/// The most frames read or symbolicated of one exception: the JVM's MaxJavaStackTraceDepth, so what a report holds grows
/// with its bytes and no faster.
public let maxFramesPerException = 1_024

/// Why a native crash's exit record gave no frames.
public enum UnreadTrace: String, Equatable, Sendable, Codable, CaseIterable {
  /// The record holds no trace: Android's buffer of tombstones was overwritten.
  case noTombstone
  /// The trace is not a tombstone's protobuf, or holds a group, which no tombstone has.
  case notATombstone
  /// The tombstone names no signal, or no thread with its tid.
  case noCrashingThread
}

/// What a report says happened, read from the platform's own words.
public enum Outcome: String, Equatable, Sendable, Codable, CaseIterable {
  case crash, hang
  /// Killed for memory or resources while the user could see it: a crashed session, and no error.
  case visibleKill
  /// A death that failed nobody: the app left, the user stopped it, Android reclaimed a process nobody saw; or a
  /// diagnostic that is no crash.
  case other
  /// An error the app logged at or above its launch's threshold: an error, grouped by where it was logged, that ends
  /// no session.
  case loggedError
}

/// What a look's places are parted by (`Settling`), so that an app which logs many errors holds no crash back in a look; and
/// what the daily pass's queries (`unnamedGroups`, `unnamedOperations`) order one day's candidates by, first the one that
/// waits behind no other. There a finding that is open holds its place whatever its kind, so a crash that comes later waits
/// for one to close.
public enum FaultKind: Int, Equatable, Sendable, CaseIterable {
  case crashOrHang, loggedError, operation

  /// The kind of a group's errors.
  public init(ofGroup outcome: Outcome) {
    self = outcome == .loggedError ? .loggedError : .crashOrHang
  }
}

extension Outcome {
  /// A crash, a hang or a kill the user saw ends its session crashed.
  public var crashesItsSession: Bool {
    switch self {
    case .crash, .hang, .visibleKill: true
    case .other, .loggedError: false
    }
  }

  /// A crash, a hang or a logged error is an error: it joins a group.
  public var isError: Bool {
    switch self {
    case .crash, .hang, .loggedError: true
    case .visibleKill, .other: false
    }
  }
}

public struct Resolved: Equatable, Sendable, Codable {
  public var outcome: Outcome
  /// Why an exit record's trace gave no frames, when it did not: the tombstone's decoding error.
  public var unreadTrace: UnreadTrace?
  /// An error's exception, then each cause, nearest first; one for an ANR, a tombstone or a diagnostic; none for a
  /// report that is no error.
  public var exceptions: [Thrown]

  public init(outcome: Outcome, unreadTrace: UnreadTrace?, exceptions: [Thrown]) {
    self.outcome = outcome
    self.unreadTrace = unreadTrace
    self.exceptions = exceptions
  }

  /// The frames of its exceptions that are not in it.
  public var framesLeftOut: Int { exceptions.reduce(0) { $0 + $1.framesLeftOut } }
  /// Those and the ones in it.
  public var frameCount: Int { exceptions.reduce(framesLeftOut) { $0 + $1.frames.count } }
  /// The causes of its chain that are not in it, whose frames no count here has.
  public var causesLeftOut: Int { exceptions.reduce(0) { $0 + $1.causesLeftOut } }
  /// Those and the exceptions in it.
  public var exceptionCount: Int { exceptions.count + causesLeftOut }
}

/// The most bytes of the Java stack of an exit record, which its body holds. Of a longer one the SDK keeps the first frames of
/// each exception, the root's too, with a line in the place of the others (its JavaStack.kt), so none of its is past this;
/// ingest cuts another client's at its end.
public let maxStackBytes = 128 << 10

public struct Thrown: Equatable, Sendable, Codable {
  /// A Java class ("java.lang.IllegalStateException"), "ANR", a signal ("SIGSEGV"), a Mach exception
  /// ("EXC_BAD_ACCESS"), or an exit reason's name when the report holds no stack.
  public var type: String
  /// What the client or the platform wrote beside it.
  public var message: String?
  /// Innermost first.
  public var frames: [Frame]
  /// How many more it had, past the innermost in `frames`: the app's SDK leaves out those of a Java stack past its bound,
  /// the readers take `maxFramesPerException`, a line that begins as a frame's and does not read as one is counted here
  /// alone, and a stored report's are bounded (Ingest's `kept`).
  public var framesLeftOut = 0
  /// How many causes stood between the exception before it and it that the app's SDK did not send or that are not read: a
  /// chain keeps its first and its last.
  public var causesLeftOut = 0

  public init(type: String, message: String?, frames: [Frame]) {
    self.type = type
    self.message = message
    self.frames = frames
  }

  public init(from decoder: any Decoder) throws {
    let stored = try decoder.container(keyedBy: CodingKeys.self)
    type = try stored.decode(String.self, forKey: .type)
    message = try stored.decodeIfPresent(String.self, forKey: .message)
    frames = try stored.decode([Frame].self, forKey: .frames)
    framesLeftOut = try stored.storedCount(forKey: .framesLeftOut)
    causesLeftOut = try stored.storedCount(forKey: .causesLeftOut)
  }
}

extension KeyedDecodingContainer {
  /// A count of a stored report, which is summed with others as the report is shown: one outside 0 to `maxStoredCount` is
  /// refused here, as such a sum past what an Int holds would end the process.
  fileprivate func storedCount(forKey key: Key) throws -> Int {
    let count = try decode(Int.self, forKey: key)
    guard (0...maxStoredCount).contains(count) else {
      throw DecodingError.dataCorruptedError(
        forKey: key, in: self,
        debugDescription:
          "\(count) is no count of a stored report, which is from 0 to \(maxStoredCount)")
    }
    return count
  }
}

/// A frame as its platform names it, after its symbol file: an inlined call is a frame of its own.
public enum Frame: Equatable, Sendable, Codable {
  case java(JavaFrame)
  case javaChoice(JavaChoice)
  case native(NativeFrame)
  /// Where Swift code of the app's logged an error: its names are the source's, and no symbol file is needed.
  case source(SourceFrame)

  public var naming: Naming {
    switch self {
    case .java(let java): java.naming
    case .javaChoice(let choice): choice.naming
    case .native(let native): native.naming
    case .source: .asSent
    }
  }
}

/// `#fileID`, `#function` and `#line` where the app's Swift code called `Vigil.log`.
public struct SourceFrame: Equatable, Sendable, Codable {
  /// The module and the file: `Shop/Checkout.swift`.
  public var fileID: String
  /// The function as Swift names it, without its type: `pay(for:)`.
  public var function: String
  public var line: Int

  public init(fileID: String, function: String, line: Int) {
    self.fileID = fileID
    self.function = function
    self.line = line
  }
}

public struct JavaFrame: Equatable, Sendable, Codable {
  public var className: String
  public var method: String
  public var file: String?
  public var line: Int?
  public var naming: Naming

  public init(className: String, method: String, file: String?, line: Int?, naming: Naming) {
    self.className = className
    self.method = method
    self.file = file
    self.line = line
    self.naming = naming
  }
}

/// A Java frame of which its mapping leaves open which method it was, or at which line: one call, of one of `methods`. None of
/// them called another, and the frame after it called whichever it was.
public struct JavaChoice: Equatable, Sendable, Codable {
  public struct Method: Equatable, Sendable, Codable {
    public var className: String
    public var method: String
    public var file: String
    /// It was at one of these or of `linesLeftOut` others; empty where the mapping knows none.
    public var lines: [Int]
    public var linesLeftOut: Int

    public init(className: String, method: String, file: String, lines: [Int], linesLeftOut: Int) {
      self.className = className
      self.method = method
      self.file = file
      self.lines = lines
      self.linesLeftOut = linesLeftOut
    }

    public init(from decoder: any Decoder) throws {
      let stored = try decoder.container(keyedBy: CodingKeys.self)
      className = try stored.decode(String.self, forKey: .className)
      method = try stored.decode(String.self, forKey: .method)
      file = try stored.decode(String.self, forKey: .file)
      lines = try stored.decode([Int].self, forKey: .lines)
      linesLeftOut = try stored.storedCount(forKey: .linesLeftOut)
    }
  }

  /// Each once, whatever its arguments, in the order that R8's retrace gives them: Retrace's `maxMethodsPerCall` at the most.
  public var methods: [Method]
  /// How many others it may have been.
  public var methodsLeftOut: Int
  /// Whether there may have been no call here: some of what the frame before it may be was inlined into fewer methods.
  public var mayBeNone: Bool
  public var naming: Naming

  public init(methods: [Method], methodsLeftOut: Int, mayBeNone: Bool, naming: Naming) {
    self.methods = methods
    self.methodsLeftOut = methodsLeftOut
    self.mayBeNone = mayBeNone
    self.naming = naming
  }

  public init(from decoder: any Decoder) throws {
    let stored = try decoder.container(keyedBy: CodingKeys.self)
    methods = try stored.decode([Method].self, forKey: .methods)
    methodsLeftOut = try stored.storedCount(forKey: .methodsLeftOut)
    mayBeNone = try stored.decode(Bool.self, forKey: .mayBeNone)
    naming = try stored.decode(Naming.self, forKey: .naming)
  }

  /// The choice in words. Of several methods they begin with the number of them, and where there may have been no call with
  /// that, so that a text cut at its end still says it: `one of 2 methods: a.A.b (A.java:7) or a.A.c (A.java:9)`,
  /// `possibly also called here: a.A.b (A.java:7)`. Where the lines alone differ they begin with the method's own name, and
  /// the number of lines stands after the file, so that one cut before it names the method and no line: `a.A.b (A.java at one
  /// of 3 lines: 1, 2 or 3)`.
  public var words: String {
    inWords(
      methods.map { method in
        let count = method.lines.count + method.linesLeftOut
        let place =
          switch (method.lines.first, count) {
          case (nil, 0): method.file
          case (nil, 1): "\(method.file) at 1 line that is left out"
          case (let line?, 1): "\(method.file):\(line)"
          default:
            "\(method.file) at one of \(count) lines: "
              + alternatives(method.lines.map(String.init), leftOut: method.linesLeftOut)
          }
        return "\(method.className).\(method.method) (\(place))"
      })
  }

  /// The same without files and lines, as a group's title names a frame: `one of 2 methods: a.A.b or a.A.c`.
  public var wordsOfItsMethods: String {
    inWords(methods.map { "\($0.className).\($0.method)" })
  }

  private func inWords(_ methods: [String]) -> String {
    let count = methods.count + methodsLeftOut
    return (mayBeNone ? "possibly also called here: " : "")
      + (count > 1 ? "one of \(count) methods: " : "")
      + alternatives(methods, leftOut: methodsLeftOut)
  }
}

/// `a`, `a or b`, `a, b or c`, `a, b or 5 others`.
private func alternatives(_ named: [String], leftOut: Int) -> String {
  let all = named + (leftOut > 0 ? ["\(leftOut) other\(leftOut == 1 ? "" : "s")"] : [])
  let last = all.suffix(1).joined()
  return all.count > 1 ? all.dropLast().joined(separator: ", ") + " or " + last : last
}

public struct NativeFrame: Equatable, Sendable, Codable {
  /// The binary's name (MetricKit's) or path (a tombstone's).
  public var binary: String
  /// From the binary's start, as its symbol file counts.
  public var offset: UInt64
  /// The symbol file's name, else the unwinder's.
  public var function: String?
  public var file: String?
  public var line: UInt32?
  public var naming: Naming

  public init(
    binary: String, offset: UInt64, function: String?, file: String?, line: UInt32?,
    naming: Naming
  ) {
    self.binary = binary
    self.offset = offset
    self.function = function
    self.file = file
    self.line = line
    self.naming = naming
  }
}

/// What the frame's symbol file did for it.
public enum Naming: Equatable, Sendable, Codable {
  /// The frame needs no symbol file: its names are the source's.
  case asSent
  case named(by: DebugID)
  /// The symbol file was there and named nothing at the frame: a reader's gap, or the wrong file.
  case unnamed(DebugID)
  /// The symbol file was there and gave the frame nothing, as it could not be read.
  case unreadable(DebugID, why: Unreadable)
  case noSymbolFile(DebugID)
}

/// Why an uploaded symbol file could not be read: what is done of it is another thing for each. The journal has what was
/// found.
public enum Unreadable: String, Equatable, Sendable, Codable, CaseIterable {
  /// It is not what a build made: the build's own is uploaded again.
  case malformed
  /// A universal Mach-O file that holds no architecture of the id it was found by.
  case noSliceOfItsID
  /// Reading it, or looking the report's frames up in it, takes more than it may: uploading it again changes nothing. It
  /// is right where the build wrote it, and the journal says which bound it passed.
  case pastItsBudget
}
/// The binaries of its own an app's launch listed, asked for by the binary of each frame of a report.
public struct AppBinaries: Equatable, Sendable, ExpressibleByArrayLiteral {
  // lookup: asked for by name
  private var names: Set<String> = []

  public init(_ names: [String]) {
    self.names.formUnion(names)
  }

  public init(arrayLiteral names: String...) {
    self.init(names)
  }

  public func contains(_ binary: String) -> Bool {
    names.contains(binary)
  }
}

/// What a report's launch said of where it ran: what grouping and the counts read beside the body.
public struct ReportLaunch: Equatable, Sendable, Codable {
  public var osVersion: String
  public var deviceModel: String
  /// iOS: the bundle's binaries, since a MetricKit frame names its binary but not whose it is.
  public var appBinaries: [String]
  /// The rate the install was sampled at; nil when it was not in the sample, so a crash it sends ends no session
  /// counted: crash_rate reads the sampled installs alone.
  public var sampledAt: SamplingRate?

  public init(
    osVersion: String, deviceModel: String, appBinaries: [String], sampledAt: SamplingRate?
  ) {
    self.osVersion = osVersion
    self.deviceModel = deviceModel
    self.appBinaries = appBinaries
    self.sampledAt = sampledAt
  }
}
