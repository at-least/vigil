/// An app's release is live once this many production installs have sent a batch of it or asked for settings naming it: the
/// developer's own device and the first testers run a build before it is out. It is a deploy once it is live and registered,
/// whichever comes last: an app's key is in every copy of the app, so installs alone may be made up, of a release that ships
/// next or of one that never does, and only the release step has a `ci` token.
public let liveInstalls = 3

/// Calls (a batch or a settings call) a project may make in one second with its keys of one kind.
public let callsPerProjectPerSecond = 200

/// The part of `callsPerProjectPerSecond` that calls with an app's key from one address take at the most, a tenth: so a machine
/// with a key taken out of an app does not use up the calls of the project's phones. A phone that is online makes few calls, so 20 a
/// second carry some hundreds of phones behind one address (a carrier's, an office's), which share the part. One that was offline makes
/// many: its SDK sealed a batch every 30 seconds and sends them one after the other without a pause once the network is back, so
/// where a call takes less than some 50 ms the 21st of a second is answered 429. That loses nothing: the batch stays in the
/// SDK's queue and is sent again by its backoff. A server's key has no such part: it is a secret, and a server calls from one
/// address. A guess, measured on no app.
public let callsPerAddressPerSecond = callsPerProjectPerSecond / 10

/// The commits that a release step registers, the newest first: far more than come between two releases, as a range starts
/// after the previous deploy's newest commit, which has to be among them. A guess, measured on no repository.
public let commitsOfARelease = 1_000

/// What prints a registration's body.
public let gitLogOfARelease = "git log --format=%H -n \(commitsOfARelease)"

public enum ReportKind: String, Sendable, Codable, CaseIterable {
  case androidExit, metricKitDiagnostic, loggedError
  /// The lines kept on a phone, which its person had sent as they wrote to support: no error, and in no group.
  case lines
}

/// What a symbol file is, told by the id inside it.
public enum SymbolFileKind: String, Sendable, Codable, CaseIterable {
  /// R8's mapping.txt, by its `# pg_map_id`.
  case r8Mapping
  /// A dSYM's DWARF file, by LC_UUID.
  case machO
  /// An unstripped ELF library, by its GNU build id.
  case elf

  /// Whether `text` has the form of the kind's ids: a UUID in lower case, or lower-case hex digits, `mostDigits` at most.
  public func isAnID(_ text: String) -> Bool {
    let bytes = Array(text.utf8.prefix(SymbolFileKind.mostDigits + 1))
    func isHex(_ bytes: some Sequence<UInt8>) -> Bool {
      bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    switch self {
    case .machO:
      let groups = bytes.split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
      return groups.map(\.count) == [8, 4, 4, 4, 12] && groups.allSatisfy { isHex($0) }
    case .r8Mapping, .elf:
      return !bytes.isEmpty && bytes.count <= SymbolFileKind.mostDigits && isHex(bytes)
    }
  }

  /// The most hex digits of an id: a GNU build id's, of which DebugInfo reads 64 bytes (`maxBuildIDBytes`), where a linker
  /// writes 20 and R8's map id is a SHA-256.
  public static let mostDigits = 128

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

  /// `text` as an id of the kind, nil where it has another form: whoever has an app's key may write any, and no symbol file
  /// answers one that no build gives.
  public init?(kind: SymbolFileKind, sent text: String) {
    guard kind.isAnID(text) else { return nil }
    self.init(kind: kind, id: text)
  }

  public static func < (a: DebugID, b: DebugID) -> Bool {
    (a.kind.rawValue, a.id) < (b.kind.rawValue, b.id)
  }
}

/// The most debug ids a release is kept with, the first that its launches and reports name: an app has one for each binary of
/// its own, of which `maxAppBinaries` are kept, so this is twice those. Any copy of an app may name others without end, and
/// `status` and a setup item count those with no symbol file. A guess, measured on no app.
public let maxDebugIDsPerRelease = 1_000

/// The most releases of a service whose gaps one call reads of each of two kinds, the newest of each: those that a release step
/// registered, or a server's, and those that nobody registered, so that no number of either keeps the other out. Any copy of
/// an app may name `maxDebugIDsPerRelease` ids of each of `maxNewReleasesPerDay` new releases a day and keep them all from the
/// sweep, and a day's fit in it. A guess, measured on no app.
public let maxReleasesRead = 200

/// The most releases of an app that its calls make in a day (UTC) while nobody registers them: an app has some a day at the
/// most, its testers' builds among them, and a stranger with its key could else make 100 with every batch, a report naming
/// each. A guess, measured on no app.
public let maxNewReleasesPerDay = 200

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
  /// This release or the previous deploy's was never registered: a server's, as an app's is no deploy until it is.
  case notRegistered
  /// The previous deploy's commit is not among the registered ones (a shallow checkout).
  case previousCommitMissing
}

/// The window after a deploy: watched until it decides, then its verdict on what the window held.
public enum Verification: Equatable, Sendable, Codable {
  /// `waitsFor` are the fixes its verdict is held back for, its sessions otherwise enough (`isWorthWaitingFor`).
  /// `newErrorsLeftOut` are the groups new in its release that its last look opened no finding of (`maxNamedOfARule`): while
  /// there is one of a kind, the daily pass takes the release's new groups of that kind, as no look of the deploy opens
  /// another.
  /// `lastLook` is what that look compared, which says what the verdict waits for; nil until the first.
  case watching(
    nextLookAt: Timestamp, waitsFor: [FindingID], newErrorsLeftOut: NewErrorsLeftOut,
    lastLook: Evidence?)
  case decided(verdict: Verdict, evidence: Evidence, found: Found)

  /// A deploy no look was at yet, the first at `firstLookAt`.
  public static func made(firstLookAt: Timestamp) -> Verification {
    .watching(nextLookAt: firstLookAt, waitsFor: [], newErrorsLeftOut: .none, lastLook: nil)
  }
}

/// How many groups new in a deploy's release no finding names, by the kinds whose places are parted.
public struct NewErrorsLeftOut: Equatable, Sendable, Codable {
  public var crashesAndHangs: Int
  public var loggedErrors: Int

  public init(crashesAndHangs: Int, loggedErrors: Int) {
    self.crashesAndHangs = crashesAndHangs
    self.loggedErrors = loggedErrors
  }

  public static let none = NewErrorsLeftOut(crashesAndHangs: 0, loggedErrors: 0)

  public var count: Int { crashesAndHangs + loggedErrors }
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

/// What a look compared: the counts of both windows. Its sentences are rendered when read. What it found stands beside it: a
/// verdict's is a `Found`, a finding's log entry's the one regression of its subject.
public struct Evidence: Equatable, Sendable, Codable {
  public var service: JudgedService
  /// The look that decided: the window after runs from the deploy to it, the window before is as long.
  public var lookedAt: Timestamp
  /// The service's other releases in the window before the deploy.
  public var before: Exposure
  /// The deployed release in the window after it.
  public var after: Exposure
  /// The units sampled that decide it: of an app the sessions in which a doubled crash rate would show, of a server
  /// `minRoots`, the least a pass needs at its window's end.
  public var unitsToDecide: Sampled
  /// The deployed release's errors in the window after that made no group.
  public var unsymbolicated: Unsymbolicated
  /// The deployed release's production reports in the window after that were still to be read at the look: waiting, or
  /// their read failed and is due again. The crashes they hold are in no count here. A report the worker gave up on
  /// is none of them.
  public var pendingReports: Int

  public init(
    service: JudgedService, lookedAt: Timestamp, before: Exposure, after: Exposure,
    unitsToDecide: Sampled, unsymbolicated: Unsymbolicated, pendingReports: Int
  ) {
    self.service = service
    self.lookedAt = lookedAt
    self.before = before
    self.after = after
    self.unitsToDecide = unitsToDecide
    self.unsymbolicated = unsymbolicated
    self.pendingReports = pendingReports
  }
}

/// A release's unsymbolicated errors in a window: each is a crash, a hang or a logged error that made no group, as a symbol
/// file of the release that would name its own frames was missing or unreadable when it was read, or as its day had made
/// `maxNewGroupsPerDay` groups: a window that holds one shows neither that the release is clean nor that a fix worked.
public struct Unsymbolicated: Equatable, Sendable, Codable {
  public var errors: Int
  /// The symbol files they lacked when they were read, sorted; none where each was past its day's groups.
  public var missing: LackedFiles

  public init(errors: Int, missing: LackedFiles) {
    self.errors = errors
    self.missing = missing
  }

  public static let none = Unsymbolicated(errors: 0, missing: [])
}

/// The symbol files that unsymbolicated errors lacked: the first `maxMissingListed` of those that their rows name, as an
/// app's key is enough to send errors that lack any number, and how many there are.
public struct LackedFiles: Equatable, Sendable, Codable {
  public var rows: [DebugID]
  /// How many different files they lacked, or where `isAtLeast` the least that can be.
  public var count: Int
  /// An error lacked more files than its row of `unsymbolicated_minutes` names, and nobody knows which of those another
  /// error lacked too.
  public var isAtLeast: Bool

  public init(_ rows: [DebugID], of count: Int, isAtLeast: Bool) {
    self.rows = rows
    self.count = count
    self.isAtLeast = isAtLeast
  }
}

/// A list held whole, of errors whose rows name every file.
extension LackedFiles: ExpressibleByArrayLiteral {
  public init(arrayLiteral rows: DebugID...) {
    self.init(rows, of: rows.count, isAtLeast: false)
  }
}

/// The symbol files a look's evidence names, more than a brief shows, and those a row of `unsymbolicated_minutes` does,
/// more than the frames that decide an honest error's group can lack. A guess, measured on no app.
public let maxMissingListed = 20

/// What a verdict's rules found, by what each names: the list a deploy holds once, as the log of a finding holds the
/// regression of its own subject.
public struct Found: Equatable, Sendable, Codable {
  /// Those a finding names first, then the first of those left out, of each rule in turn, the most counted first, up to
  /// `maxListedRegressions` of them. Of the new errors without a finding only those are listed that the look read, as many
  /// of a kind as it has places for; `counts` has them all.
  public var regressions: [Regression]
  /// How many each rule found, of the rules that found any.
  public var counts: [RuleCount]

  public init(regressions: [Regression], counts: [RuleCount]) {
    self.regressions = regressions
    self.counts = counts
  }

  public static let nothing = Found(regressions: [], counts: [])
}

/// The most regressions a verdict lists; past it they are in its counts alone. A guess, measured on no app.
public let maxListedRegressions = 100

/// How many regressions one rule of a look found.
public struct RuleCount: Equatable, Sendable, Codable {
  public var rule: LookRule
  public var found: Int
  /// Those of them that no finding names (`maxNamedOfARule`).
  public var leftOut: Int

  public init(rule: LookRule, found: Int, leftOut: Int) {
    self.rule = rule
    self.found = found
    self.leftOut = leftOut
  }
}

/// The rules of a deploy's look, by the names a finding's subject has them by.
public enum LookRule: String, Sendable, Codable, CaseIterable {
  case newError, errorReturned, errorRate, crashRate, failureRate, duration, volume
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

/// What a deploy's look found, a case for each rule (server/SPEC.md section 7, hazard 16). The daily pass's rule is none of
/// them, as it compares nothing (`Untracked`).
public enum Regression: Equatable, Sendable, Codable {
  /// A group's events in the first release that has it, over the estimated units of the window after.
  case newError(group: GroupID, events: WholeCount, over: Estimated)
  /// The same of a group whose finding was verified. `before` is its events in the window before, which predict nothing.
  case errorReturned(group: GroupID, before: WholeCount, events: WholeCount, over: Estimated)
  case errorRate(group: GroupID, risen: Risen<WholeCount>)
  /// An app's crashed sessions sampled, over its sessions sampled.
  case crashRate(service: ServiceID, risen: Risen<Sampled>)
  /// The runs sampled that failed or passed their budget, over the runs sampled. `origins` has each origin's runs apart, as
  /// their shares of the runs move between windows.
  case failureRate(operation: OperationName, risen: Risen<Sampled>, origins: [OriginWindow])
  /// `runs` is what the p95 after was read from.
  case duration(
    operation: OperationName, p95BeforeMicroseconds: Int64, p95AfterMicroseconds: Int64,
    runs: Sampled)
  /// An app's operation reached less: its runs sampled, over the sessions sampled of the window after.
  case volume(
    operation: OperationName, before: Sampled, after: Sampled, expected: Expected<Sampled>,
    sessions: Sampled)
  /// A server's: a whole day against the day before, each origin's runs apart. `after` and `expected` have each at the
  /// lower of its rates in the two (`dayCompared`), and `before` is the runs sampled as they came.
  case dailyVolume(
    operation: OperationName, before: Sampled, after: Sampled, expected: Expected<Sampled>,
    days: [OriginWindow])

  /// What a finding of it opens on, and a recurrence must match.
  public var subject: FindingSubject {
    switch self {
    case .newError(let group, _, _): .group(id: group, rule: .newError)
    case .errorReturned(let group, _, _, _): .group(id: group, rule: .errorReturned)
    case .errorRate(let group, _): .group(id: group, rule: .errorRate)
    case .crashRate(let service, _): .crashRate(service: service)
    case .failureRate(let operation, _, _): operation.subject(of: .failureRate)
    case .duration(let operation, _, _, _): operation.subject(of: .duration)
    case .volume(let operation, _, _, _, _), .dailyVolume(let operation, _, _, _, _):
      operation.subject(of: .volume)
    }
  }

  public var rule: LookRule {
    switch self {
    case .newError: .newError
    case .errorReturned: .errorReturned
    case .errorRate: .errorRate
    case .crashRate: .crashRate
    case .failureRate: .failureRate
    case .duration: .duration
    case .volume, .dailyVolume: .volume
    }
  }

  /// What its rule counted in the window after, or of a volume before it, as what fell is told by what there was: where a
  /// look opens no finding of each, it opens those of the most.
  public var countToRankBy: Int {
    switch self {
    case .newError(_, let events, _), .errorReturned(_, _, let events, _): events.problems
    case .errorRate(_, let risen): risen.after.problems
    case .crashRate(_, let risen), .failureRate(_, let risen, _): risen.after.records
    case .duration(_, _, _, let runs): runs.records
    case .volume(_, let before, _, _, _), .dailyVolume(_, let before, _, _, _): before.records
    }
  }

  /// The origins the rule compared apart, none of a rule that compares none.
  public var origins: [OriginWindow] {
    switch self {
    case .failureRate(_, _, let origins), .dailyVolume(_, _, _, _, let origins): origins
    case .newError, .errorReturned, .errorRate, .crashRate, .duration, .volume: []
    }
  }
}

/// An operation by its service and its name, as the client sent it.
public struct OperationName: Equatable, Sendable, Codable {
  public var service: ServiceID
  public var name: String

  public init(service: ServiceID, name: String) {
    self.service = service
    self.name = name
  }

  func subject(of rule: OperationRule) -> FindingSubject {
    .operation(service: service, name: name, rule: rule)
  }
}

/// Distinct installs are an exact set of up to this many per group, release and hour, said as "at least" past it: no threshold
/// needs more.
public let installsPerHour = 10
