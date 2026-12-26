public import Domain

// The most UTF-8 bytes kept of each text of a caller, an app's batch and a server's alike: whoever has an app's key may write
// any, and an SDK's bound holds only an honest app. Where an SDK bounds a text too, the bound here is that SDK's own or above
// it (checks/' SharedValues holds them to one another), so what an SDK cut, which ends as `bounded` ends a text, is not cut again. No SDK bounds a name of the
// source, so an honest app's may be past the bound here. A text past its bound is cut (`bounded`), but what names a
// release, which is refused. What a launch says of its device and its binaries is bounded in Plan.swift, and a body, which
// is read a report at a time, by its batch alone.

/// Of a line's or a logged error's message, a Java stack in it included. A guess, measured on no app.
public let maxMessageBytes = 64 << 10

/// Of an operation's name and of an attribute's key. A guess, measured on no app.
public let maxNameBytes = 128

/// Of an attribute's value, of an operation's reason, and of an exit record's description and process name. A guess,
/// measured on no app.
public let maxValueBytes = 1_024

/// The most attributes kept of a line or an operation, the first it lists; the batch's journal line counts the others. A
/// guess, measured on no app.
public let maxAttributes = 32

/// Of a version, a build and a server's host. A commit's hash has 64 at most and a host's name 255.
public let maxReleaseTextBytes = 1_024

/// Of each name of the source: a file, a function, a class, a method, a binary. A guess, measured on no app.
public let maxSourceNameBytes = 1_024

/// The bytes of a report as the worker read it (`kept(_:)`), its texts and `bytesPerFrame` for each frame: as many as the most
/// frames of one exception with 512 each, where a frame's names have some 100. JSON writes a control character of them
/// in six bytes. A guess, measured on no app.
public let maxReadReportBytes = 512 << 10

/// What a frame is counted as beside its names: the keys, numbers and the symbol file's id of its JSON.
let bytesPerFrame = 256

/// A read report as it is stored, and what of it is not, which the worker's journal line says.
public struct KeptReport: Equatable, Sendable {
  /// Each exception says how many of its frames are left out, those that its reader left out among them.
  public var resolved: Resolved
  /// The frames whose binary's id has the form of none, and the ids that its release has no room for.
  public var debugIDsLeftOut = 0
}

/// `read` in `maxReadReportBytes`: the type and the message of every exception, as the last cause is the root,
/// then the innermost frame of each, then the next of each, until the room is spent. The types and the messages leave room for frames:
/// a chain is read of a Java stack alone, whose messages are in its `maxStackBytes`, and has some 60 types of `maxSourceNameBytes`
/// at the most. It is grouped by all it was read with.
public func kept(_ read: Resolved) -> KeptReport {
  var kept = read
  var room = maxReadReportBytes
  for place in kept.exceptions.indices {
    let thrown = read.exceptions[place]
    kept.exceptions[place].type = bounded(thrown.type, to: maxSourceNameBytes)
    kept.exceptions[place].message = thrown.message.map { bounded($0, to: maxMessageBytes) }
    kept.exceptions[place].frames = []
    kept.exceptions[place].framesLeftOut = thrown.framesLeftOut + thrown.frames.count
    room -=
      kept.exceptions[place].type.utf8.count + (kept.exceptions[place].message?.utf8.count ?? 0)
  }
  let deepest = read.exceptions.map(\.frames.count).max() ?? 0
  outward: for depth in 0..<deepest {
    for (place, thrown) in read.exceptions.enumerated() where depth < thrown.frames.count {
      let (frame, bytes) = bounded(thrown.frames[depth])
      guard bytes <= room else { break outward }
      room -= bytes
      kept.exceptions[place].frames.append(frame)
      kept.exceptions[place].framesLeftOut -= 1
    }
  }
  return KeptReport(resolved: kept)
}

/// `frame` with each of its names bounded, and what it is counted as.
private func bounded(_ frame: Frame) -> (Frame, bytes: Int) {
  func name(_ text: String) -> String { bounded(text, to: maxSourceNameBytes) }
  let kept: Frame
  let names: [String?]
  // each method of a choice has keys and numbers of its own
  var entries = 1
  switch frame {
  case .java(var java):
    java.className = name(java.className)
    java.method = name(java.method)
    java.file = java.file.map(name)
    (kept, names) = (.java(java), [java.className, java.method, java.file])
  case .javaChoice(var choice):
    choice.methods = choice.methods.map { method in
      JavaChoice.Method(
        className: name(method.className), method: name(method.method), file: name(method.file),
        lines: method.lines, linesLeftOut: method.linesLeftOut)
    }
    kept = .javaChoice(choice)
    names = choice.methods.flatMap { [$0.className, $0.method, $0.file] }
    entries = choice.methods.count
  case .native(var native):
    native.binary = name(native.binary)
    native.function = native.function.map(name)
    native.file = native.file.map(name)
    (kept, names) = (.native(native), [native.binary, native.function, native.file])
  case .source(let source):
    let source = bounded(source)
    (kept, names) = (.source(source), [source.fileID, source.function])
  }
  return (kept, entries * bytesPerFrame + names.reduce(0) { $0 + ($1?.utf8.count ?? 0) })
}

func bounded(_ source: SourceFrame) -> SourceFrame {
  SourceFrame(
    fileID: bounded(source.fileID, to: maxSourceNameBytes),
    function: bounded(source.function, to: maxSourceNameBytes), line: source.line)
}

/// An attribute as it is kept.
func bounded(key: String, value: String) -> Attribute {
  Attribute(key: bounded(key, to: maxNameBytes), value: bounded(value, to: maxValueBytes))
}

/// A version, a build or a server's host: refused empty, as nothing is counted without it, and past its bound, as a cut
/// one would name another. A registration's too, or it would make a release that no call may name.
public func releaseText(_ text: String, parameter: String) throws(IngestRefusal) -> String {
  guard !text.isEmpty else { throw .empty(parameter: parameter) }
  let bytes = text.utf8.count
  guard bytes <= maxReleaseTextBytes else {
    throw .tooLong(parameter: parameter, bytes: bytes, most: maxReleaseTextBytes)
  }
  return text
}
