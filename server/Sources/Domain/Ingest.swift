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

/// The commits that a release step registers, the newest first: far more than come between two releases, so that of a
/// commit it is known which release was the first to hold it. A guess, measured on no repository.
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
/// `status` counts those with no symbol file. A guess, measured on no app.
public let maxDebugIDsPerRelease = 1_000

/// The most releases of a service whose missing symbol files one call reads of each of two kinds, the newest of each: those that a release step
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

/// A binary's file name, as a declaration of a symbol-less binary and a line of `status` say it: the last part of the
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

/// Whether `name` is a binary's file name a declaration takes: ASCII letters, digits, `.`, `_`, `+` and `-` alone.
public func isBinaryName(_ name: String) -> Bool {
  !name.isEmpty && name.utf8.count <= maxBinaryNameBytes && name != "." && name != ".."
    && name.utf8.allSatisfy { byte in
      (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
        || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || "._+-".utf8.contains(byte)
    }
}

/// The symbol files a row of `unsymbolicated_minutes` names,
/// more than the frames that decide an honest error's group can lack. A guess, measured on no app.
public let maxMissingListed = 20

/// Distinct installs are an exact set of up to this many per group, release and hour, said as "at least" past it: no threshold
/// needs more.
public let installsPerHour = 10
