public import Domain

/// What a production release's release step left: what the gaps are computed from.
public struct ReleaseFacts: Equatable, Sendable {
  /// The release's service's name.
  public var service: String
  public var version: String
  public var build: String
  /// It runs in production: `liveInstalls` installs of an app ran it, or it is a server's deploy.
  public var isLive: Bool
  public var isRegistered: Bool
  /// An app's, live before its service's newest deploy was made.
  public var isReplaced: Bool
  /// The debug ids of the app's own the release named that have no symbol file, and whose binary is not declared
  /// symbol-less: the first of them, sorted, each with its binary's file name when a frame said it.
  public var missing: [NamedDebugID]
  /// It has more than those, which nobody counted.
  public var lacksMore: Bool

  public init(
    service: String, version: String, build: String, isLive: Bool, isRegistered: Bool,
    isReplaced: Bool, missing: [NamedDebugID], lacksMore: Bool
  ) {
    self.service = service
    self.version = version
    self.build = build
    self.isLive = isLive
    self.isRegistered = isRegistered
    self.isReplaced = isReplaced
    self.missing = missing
    self.lacksMore = lacksMore
  }
}

/// A release that holds as many debug ids as one may (`maxDebugIDsPerRelease`): what else names one of it is left out, so a
/// file of the app's own that only such an id is of is in no gap.
public struct FullRelease: Equatable, Sendable {
  /// The release's service's name.
  public var service: String
  public var release: ReleaseName

  public init(service: String, release: ReleaseName) {
    self.service = service
    self.release = release
  }
}

/// A release step's missing part, computed when read and never stored.
public enum Gap: Equatable, Sendable {
  /// A live release that no release step registered: an app's is no deploy, so no verdict judges it, and may be a version
  /// that someone who has the app made up; a server's is a deploy, whose commit range, and every fix it brought, are unknown.
  case notRegistered(service: String, version: String, build: String)
  /// A binary of the app's own with no symbol file: its crashes stay unreadable. `binary` is its file name, which a
  /// declaration of a symbol-less binary takes, when a frame said it.
  case noSymbolFile(service: String, version: String, build: String, DebugID, binary: String?)
}

/// The gaps of a project's releases that were read.
public struct Gaps: Equatable, Sendable {
  /// Those known: of each release its first missing files.
  public var rows: [Gap]
  /// How many there are, or where `isAtLeast` the least that can be.
  public var count: Int
  /// A release lacks more files than it lists.
  public var isAtLeast: Bool

  public init(_ rows: [Gap], of count: Int, isAtLeast: Bool) {
    self.rows = rows
    self.count = count
    self.isAtLeast = isAtLeast
  }
}

/// Gaps held whole.
extension Gaps: ExpressibleByArrayLiteral {
  public init(arrayLiteral rows: Gap...) {
    self.init(rows, of: rows.count, isAtLeast: false)
  }
}

/// The gaps of a project's production releases, in the order given, a release's registration before its files, and how many
/// there are at the least: one more of each release that lacks more files than it lists.
public func gaps(_ releases: [ReleaseFacts]) -> Gaps {
  let listed = releases.flatMap { release -> [Gap] in
    // an app's old release registered now would be its newest deploy; and a version that made-up calls named leaves the
    // list at the app's next deploy
    let isOwed =
      switch ServiceKind(named: release.service) {
      case .app: !release.isReplaced
      case .server: true
      }
    let registration: [Gap] =
      release.isLive && !release.isRegistered && isOwed
      ? [.notRegistered(service: release.service, version: release.version, build: release.build)]
      : []
    let files = release.missing.map {
      Gap.noSymbolFile(
        service: release.service, version: release.version, build: release.build, $0.debugID,
        binary: $0.binary)
    }
    return registration + files
  }
  let lackingMore = releases.count { $0.lacksMore }
  return Gaps(listed, of: listed.count + lackingMore, isAtLeast: lackingMore > 0)
}

extension Gap {
  /// The release step's part that fills the gap, for the project named `slug`.
  public func step(project slug: String) -> String {
    switch self {
    case .notRegistered(let service, _, _):
      // a server's release is its version alone
      let (step, build) =
        switch ServiceKind(named: service) {
        case .app: ("the release step registers the release last", "&build=<build>")
        case .server: ("the deploy step registers the release before it starts", "")
        }
      return "\(step): git log --format=%H -n 1000 <the commit its build was made from> posted to "
        + "/api/v1/releases?project=\(slug)&service=\(service)&version=<version>\(build) with a ci token; a later "
        + "commit would register what the build does not hold, a fix among it"
    case .noSymbolFile(_, _, _, let id, let binary):
      let upload =
        switch id.kind {
        case .r8Mapping: "upload the build's R8 mapping.txt to /api/v1/symbols?project=\(slug)"
        case .machO:
          "upload the DWARF file inside the build's dSYM to /api/v1/symbols?project=\(slug)"
        case .elf:
          "upload the unstripped library the NDK build leaves to /api/v1/symbols?project=\(slug)"
        }
      guard let binary, id.kind != .r8Mapping, isBinaryName(binary) else { return upload }
      return upload
        + "; or, when \(binary) is a vendor's binary no symbol file exists for, a person declares it "
        + "on the server: \(declareCommand(project: slug, binary: binary))"
    }
  }
}

/// The admin command that declares `binary` symbol-less, as a gap's step and the setup item's refusal say it.
public func declareCommand(project slug: String, binary: String) -> String {
  "vigil-admin binary declare \(slug) \(binary) --reason <why it has no symbol file>"
}
