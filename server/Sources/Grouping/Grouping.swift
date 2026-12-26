import Crypto
public import Domain

/// The errors with one fingerprint in a project are one group.
public struct GroupKey: Equatable, Sendable {
  /// SHA-256 of the frames that decide it, in lower-case hex.
  public var fingerprint: String
  /// The exception and the first line of its message, as the client or the platform wrote them; for a logged error,
  /// its site and its message's first line.
  public var title: String
  /// A crash, a hang or a logged error.
  public var outcome: Outcome
  /// Whether it is of errors that were logged as `warn`: the severity is in the fingerprint, so a group is of one alone.
  public var isAWarning: Bool
}

/// The frames of each exception a group is told by: past them, a frame is the same bug called from elsewhere.
public let framesPerFingerprint = 5

/// The most UTF-8 bytes of a group's title, whole scalars: 200 Chinese characters. Never counted in characters, as one of
/// those may be a letter with any number that join it. A guess, measured on no app.
let maxTitleBytes = 600

/// What grouping makes of a read report.
public enum Grouped: Equatable, Sendable {
  /// A kill, or a death that failed nobody.
  case noError
  case group(GroupKey)
  /// An error whose deciding frames a symbol file of the app's own would name, read without it: the files it lacked,
  /// each once, sorted, with the binary's file name that a frame said. Its fingerprint would change once a file arrives, so it joins no group.
  case unsymbolicated(missing: [NamedDebugID])
}

/// An error's group, by each exception's type and its innermost `framesPerFingerprint` deciding frames: its frames in
/// the app's own binaries, or all of them when it has none there. Lines are left out of a frame, so an edit elsewhere
/// in its function keeps its group. A frame in a binary of `symbolless` (the project's declared symbol-less
/// binaries, by file name) lacks no file: it is its binary and offset, or the unwinder's name, as a platform's is. A
/// logged error is grouped by its site alone, its severity and its frames past the Kotlin SDK's own, which a retrace
/// names when R8 inlined the SDK's `log` into its caller: its message carries ids, addresses and the device's
/// language, which would make one bug many groups.
public func grouped(_ resolved: Resolved, appBinaries: AppBinaries, symbolless: [String]) -> Grouped
{
  guard resolved.outcome.isError, let first = resolved.exceptions.first else {
    return .noError
  }
  var parts: [String] = []
  // lookup: each file with its binary's name, sorted where it is answered
  var missing: [DebugID: String?] = [:]
  for thrown in resolved.exceptions {
    let frames = resolved.outcome == .loggedError ? sitesFrames(thrown.frames) : thrown.frames
    let own = frames.filter { isAppOwn($0, appBinaries: appBinaries) }
    let deciding = (own.isEmpty ? frames : own).prefix(framesPerFingerprint)
    // a mapping any of its frames names also names the exception's class
    for file in deciding.compactMap({
      lackedFile(of: $0, appBinaries: appBinaries, symbolless: symbolless)
    }) + thrown.frames.compactMap(lackedMapping) where missing[file.debugID] == nil {
      missing[file.debugID] = .some(file.binary)
    }
    parts.append(([thrown.type] + deciding.map(signature)).joined(separator: "\n"))
  }
  guard missing.isEmpty else {
    return .unsymbolicated(missing: missing.map { NamedDebugID($0, binary: $1) }.sorted())
  }
  let text = ([resolved.outcome.rawValue] + parts).joined(separator: "\n\n")
  let digest = SHA256.hash(data: Array(text.utf8))
  // "\r\n" is one Character. Other line breaks stay: a U+2028 is the message's own text
  let message = first.message?.split(maxSplits: 1) { $0 == "\n" || $0 == "\r\n" }
    .first.map(String.init)
  let named =
    resolved.outcome == .loggedError
    ? sitesFrames(first.frames).first.map(titleText) ?? first.type : first.type
  let title = message.map { "\(named): \($0)" } ?? named
  return .group(
    GroupKey(
      fingerprint: lowercaseHex(digest),
      title: beginning(of: title, atMost: maxTitleBytes), outcome: resolved.outcome,
      isAWarning: resolved.outcome == .loggedError && first.type == Severity.warn.rawValue))
}

/// A logged error's frames from the app's call of the SDK's `log`: the SDK's own frames before it go, all of them
/// when nothing follows (a site made of the SDK alone is still the SDK's). One that may be either of several methods is the
/// SDK's where each of them is.
private func sitesFrames(_ frames: [Frame]) -> [Frame] {
  let past = frames.drop {
    switch $0 {
    case .java(let java): java.className.hasPrefix(kotlinSDKPackage)
    case .javaChoice(let choice):
      choice.methodsLeftOut == 0
        && choice.methods.allSatisfy { $0.className.hasPrefix(kotlinSDKPackage) }
    case .native, .source: false
    }
  }
  return past.isEmpty ? frames : Array(past)
}

/// The package of the Kotlin SDK's classes, as a mapping retraces them.
let kotlinSDKPackage = "vigil.sdk."

/// The symbol file of the app's own a native frame was read without: one missing, or one that could not be read,
/// which depends on the other files its report named. A platform's binary never lacks one: no upload answers it, and
/// its frame is told by its binary and offset, or the unwinder's name.
private func lackedFile(of frame: Frame, appBinaries: AppBinaries, symbolless: [String])
  -> NamedDebugID?
{
  guard case .native(let native) = frame, isAppOwn(frame, appBinaries: appBinaries),
    case let binary = binaryName(native.binary), !symbolless.contains(binary)
  else {
    return nil
  }
  return native.naming.lacked.map { NamedDebugID($0, binary: binary) }
}

private func lackedMapping(_ frame: Frame) -> NamedDebugID? {
  switch frame {
  case .java, .javaChoice: frame.naming.lacked.map { NamedDebugID($0, binary: nil) }
  case .native, .source: nil
  }
}

extension Naming {
  fileprivate var lacked: DebugID? {
    switch self {
    case .noSymbolFile(let id), .unreadable(let id, _): id
    case .asSent, .named, .unnamed: nil
    }
  }
}

/// A Java frame is never told apart: R8 moves an app's classes out of its package. A Swift site is the app's.
func isAppOwn(_ frame: Frame, appBinaries: AppBinaries) -> Bool {
  switch frame {
  case .java, .javaChoice: false
  case .native(let native): isAppOwn(binary: native.binary, appBinaries: appBinaries)
  case .source: true
  }
}

/// A binary the app ships: one its launch listed (iOS), or one inside its APK (Android).
public func isAppOwn(binary: String, appBinaries: AppBinaries) -> Bool {
  appBinaries.contains(binary) || binary.hasPrefix("/data/app/")
}

/// A frame its symbol file names nothing at, or a platform's the unwinder gave no name, is its binary and offset. One that may be
/// either of several methods is all of them, sorted, as they may be the same at another line, where the mapping gives them
/// in another order; and the number of those that it does not name. One of a single method, whatever its lines, is the
/// frame of that method.
private func signature(_ frame: Frame) -> String {
  switch frame {
  case .java(let java): "\(java.className).\(java.method)"
  case .javaChoice(let choice):
    (choice.methods.map { "\($0.className).\($0.method)" }.sorted()
      + (choice.methodsLeftOut > 0 ? ["\(choice.methodsLeftOut) others"] : []))
      .joined(separator: "\t")
  case .native(let native):
    native.function ?? "\(binaryName(native.binary))+\(native.offset)"
  case .source(let source): "\(source.fileID) \(source.function)"
  }
}

/// A frame as a group's title names it.
private func titleText(_ frame: Frame) -> String {
  if case .javaChoice(let choice) = frame { choice.wordsOfItsMethods } else { signature(frame) }
}

/// The debug ids of the app's own its frames named, sorted: an R8 mapping's, and a native frame's binary when the app
/// ships it, with that binary's file name. A system library's never: no upload can answer it; nor a declared
/// symbol-less binary's, which waits for none.
public func appDebugIDs(of resolved: Resolved, appBinaries: AppBinaries, symbolless: [String])
  -> [NamedDebugID]
{
  Set(
    resolved.exceptions.flatMap(\.frames).compactMap { frame -> NamedDebugID? in
      switch frame {
      case .java, .javaChoice:
        return frame.naming.debugID.map { NamedDebugID($0, binary: nil) }
      case .native(let native):
        let name = binaryName(native.binary)
        guard isAppOwn(frame, appBinaries: appBinaries), !symbolless.contains(name) else {
          return nil
        }
        return native.naming.debugID.map { NamedDebugID($0, binary: name) }
      case .source:
        return nil
      }
    }
  ).sorted()
}

extension Naming {
  var debugID: DebugID? {
    switch self {
    case .asSent: nil
    case .named(let id), .unnamed(let id), .unreadable(let id, _), .noSymbolFile(let id): id
    }
  }
}
