/// An app's release is a deploy once this many production installs have sent a batch of it or asked for settings naming
/// it: the developer's own device and the first testers run a build before it is out.
public let liveInstalls = 3

/// Calls (a batch or a settings call) a project may make in one second with its keys of one kind.
public let callsPerProjectPerSecond = 200

public enum ReportKind: String, Sendable, Codable, CaseIterable {
  case androidExit, metricKitDiagnostic, loggedError
}

/// What a symbol file is, told by the id inside it.
public enum SymbolFileKind: String, Sendable, Codable, CaseIterable {
  /// R8's mapping.txt, by its `# pg_map_id`.
  case r8Mapping
  /// A dSYM's DWARF file, by LC_UUID.
  case machO
  /// An unstripped ELF library, by its GNU build id.
  case elf

  /// The kind as prose says it, with its article.
  public var words: String {
    switch self {
    case .r8Mapping: "an R8 mapping"
    case .machO: "a dSYM's DWARF file"
    case .elf: "an unstripped ELF library"
    }
  }
}

/// A debug id of the app's own that a release named, with the kind of file that answers it.
public struct DebugID: Hashable, Sendable, Codable, Comparable {
  public var kind: SymbolFileKind
  public var id: String

  public init(kind: SymbolFileKind, id: String) {
    self.kind = kind
    self.id = id
  }

  public static func < (a: DebugID, b: DebugID) -> Bool {
    (a.kind.rawValue, a.id) < (b.kind.rawValue, b.id)
  }
}

/// A debug id a release named, with the file name of the binary a report's frame said it is of: nil for an R8
/// mapping's and for an id only a launch named.
public struct NamedDebugID: Hashable, Sendable, Codable, Comparable {
  public var kind: SymbolFileKind
  public var id: String
  public var binary: String?

  public init(_ debugID: DebugID, binary: String?) {
    kind = debugID.kind
    id = debugID.id
    self.binary = binary
  }

  public var debugID: DebugID { DebugID(kind: kind, id: id) }

  public static func < (a: NamedDebugID, b: NamedDebugID) -> Bool {
    (a.debugID, a.binary ?? "") < (b.debugID, b.binary ?? "")
  }
}

/// A binary's file name, as a declaration of a symbol-less binary and a setup gap say it: the last part of the
/// path a frame names it by, past the `!` of a library Android maps from inside the APK (`base.apk!libshop.so`).
public func binaryName(_ path: String) -> String {
  path.split(whereSeparator: { $0 == "/" || $0 == "!" }).last.map(String.init) ?? path
}

/// A binary of a project declared to have no symbol file and never get one (a vendor's library): its frames are
/// read as a platform's are.
public struct SymbollessBinary: Equatable, Sendable {
  public var name: String
  public var reason: String
  public var declaredAt: Timestamp

  public init(name: String, reason: String, declaredAt: Timestamp) {
    self.name = name
    self.reason = reason
    self.declaredAt = declaredAt
  }
}

/// The longest file name of a binary, in UTF-8 bytes, a file system's limit: a declaration of a symbol-less one takes no longer,
/// and a launch's list of its app's own is kept without a longer one.
public let maxBinaryNameBytes = 255

/// Whether `name` is a binary's file name a declaration takes and a gap's step writes into its command: ASCII
/// letters, digits, `.`, `_`, `+` and `-` alone, so a name a client crafted writes no word of the step.
public func isBinaryName(_ name: String) -> Bool {
  !name.isEmpty && name.utf8.count <= maxBinaryNameBytes && name != "." && name != ".."
    && name.utf8.allSatisfy { byte in
      (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
        || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || "._+-".utf8.contains(byte)
    }
}

/// A deploy's commits: those newer than the previous deploy's commit, or why they are unknown.
public enum CommitRange: Equatable, Sendable, Codable {
  case known(commits: [CommitSHA])
  case unknown(reason: UnknownRange)
}

public enum UnknownRange: String, Sendable, Codable, CaseIterable {
  /// A service's first deploy: there is no earlier one to start from.
  case baseline
  /// This release or the previous deploy's was never registered.
  case notRegistered
  /// The previous deploy's commit is not among the registered ones (a shallow checkout).
  case previousCommitMissing
}

/// The window after a deploy: watched until it decides, then its verdict on what the window held.
public enum Verification: Equatable, Sendable, Codable {
  /// `waitsFor` are the fixes its verdict is held back for, its sessions otherwise enough (`isWorthWaitingFor`).
  case watching(nextLookAt: Timestamp, waitsFor: [FindingID])
  case decided(verdict: Verdict, evidence: Evidence)
}

/// A deploy whose verification still looks, as the rules read it: what its window after ends at.
public struct WatchedDeploy: Equatable, Sendable {
  public var at: Timestamp
  public var kind: ServiceKind
  /// The service's first deploy.
  public var isBaseline: Bool
  /// When the service's next deploy was made, nil while there is none.
  public var replacedAt: Timestamp?

  public init(at: Timestamp, kind: ServiceKind, isBaseline: Bool, replacedAt: Timestamp?) {
    self.at = at
    self.kind = kind
    self.isBaseline = isBaseline
    self.replacedAt = replacedAt
  }
}

/// How much of a day the window of a look at a server's deploy held, which says what of its operations was judged.
public enum DayServed: String, Equatable, Sendable, Codable {
  /// The look came before the window's end, and judged no operation.
  case windowStillOpen
  /// The window ended within the day, or others answered a part of it: no operation's volume was judged.
  case underADay
  /// A whole day that the deployed release served.
  case wholeDay
}

/// What a look judged the deploy of, which says what its exposure counts.
public enum JudgedService: Equatable, Sendable, Codable {
  case app
  case server(DayServed)

  public var kind: ServiceKind {
    switch self {
    case .app: .app
    case .server: .server
    }
  }
}

/// What a verdict compared: the counts of both windows and what rose. Its sentences are rendered when read.
public struct Evidence: Equatable, Sendable, Codable {
  public var service: JudgedService
  /// The look that decided: the window after runs from the deploy to it, the window before is as long.
  public var lookedAt: Timestamp
  /// The project's other releases in the window before the deploy.
  public var before: Exposure
  /// The deployed release in the window after it.
  public var after: Exposure
  /// The units sampled that decide it: of an app the sessions in which a doubled crash rate would show, of a server
  /// `minRoots`, the least a pass needs at its window's end.
  public var unitsToDecide: Sampled
  public var regressions: [Regression]
  /// The deployed release's errors in the window after that made no group.
  public var unsymbolicated: Unsymbolicated
  /// The deployed release's production reports in the window after that were still to be read at the look: waiting, or
  /// their read failed and is due again. The crashes they hold are in no count here. A report the worker gave up on
  /// is none of them.
  public var pendingReports: Int

  public init(
    service: JudgedService, lookedAt: Timestamp, before: Exposure, after: Exposure,
    unitsToDecide: Sampled,
    regressions: [Regression], unsymbolicated: Unsymbolicated, pendingReports: Int
  ) {
    self.service = service
    self.lookedAt = lookedAt
    self.before = before
    self.after = after
    self.unitsToDecide = unitsToDecide
    self.regressions = regressions
    self.unsymbolicated = unsymbolicated
    self.pendingReports = pendingReports
  }
}

/// A release's unsymbolicated errors in a window: each is a crash, a hang or a logged error whose own frames a symbol
/// file of the release would name, read while that file was missing or unreadable, so it made no group: a window that
/// holds one shows neither that the release is clean nor that a fix worked.
public struct Unsymbolicated: Equatable, Sendable, Codable {
  public var errors: Int
  /// The symbol files they lacked when they were read, sorted.
  public var missing: [DebugID]

  public init(errors: Int, missing: [DebugID]) {
    self.errors = errors
    self.missing = missing
  }

  public static let none = Unsymbolicated(errors: 0, missing: [])
}

/// What a service's problems are counted over: an app's sessions, or a server's root operations, each sampled and
/// estimated.
public struct Exposure: Equatable, Sendable, Codable {
  public var units: Counted
  /// An app's crashed sessions, each of its session's weight, so crashed over units is a rate either way; none of a
  /// server's, whose own crash its SDK cannot send.
  public var crashed: Counted

  public init(units: Counted, crashed: Counted) {
    self.units = units
    self.crashed = crashed
  }
}

/// What a regression's `after` was held against.
public enum RegressionBasis: Equatable, Sendable, Codable {
  /// The window before, scaled by the exposures.
  case exposure
  /// Of a failure rate: each origin's runs apart, as their shares of the runs move between windows.
  case origins([OriginWindow])
  /// Of a server's volume: a whole day against the day before, each origin's runs apart (`dayCompared`).
  case days([OriginWindow])

  public var origins: [OriginWindow] {
    switch self {
    case .exposure: []
    case .origins(let origins), .days(let origins): origins
    }
  }
}

/// What a rule found: the subject a finding opens on, and the counts it compared.
public struct Regression: Equatable, Sendable, Codable {
  public var subject: FindingSubject
  /// The group's events, whole as every problem is sent; the crashed sessions sampled; or of the operation's runs
  /// sampled, the problems (failureRate), the p95 in microseconds (duration) or their number (volume): in the window
  /// before.
  public var before: Int
  /// The same in the window after.
  public var after: Int
  /// What the window before predicts for the window after, scaled by the rule's exposure: the units estimated for a
  /// group, sampled for the crash rate and an app's volume, the runs sampled for a failure rate; of a server's volume the
  /// day before's, at the lower of each origin's two rates, as `after` is; the p95 before of a duration; 0 for a new or
  /// returned error.
  public var expected: Double
  /// `expected` without the 1 a rule adds to a count before (`smoothedExpectation`, `smoothedExpectedFailures`): the
  /// rate before itself, which a fix may bring back. A rule that adds none has `expected` here too.
  public var unsmoothed: Double
  /// What `after` was counted over in the window after: the deployed release's units, or of failureRate and duration
  /// the operation's runs. It is the rate a finding is opened
  /// at, which scales to another window's.
  public var exposure: Counted
  public var basis: RegressionBasis

  public init(
    subject: FindingSubject, before: Int, after: Int, expected: Double, unsmoothed: Double,
    exposure: Counted, basis: RegressionBasis
  ) {
    self.subject = subject
    self.before = before
    self.after = after
    self.expected = expected
    self.unsmoothed = unsmoothed
    self.exposure = exposure
    self.basis = basis
  }
}

/// Distinct installs are an exact set of up to this many per group, release and hour, said as "at least" past it: no threshold
/// needs more.
public let installsPerHour = 10
