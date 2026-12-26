public import Domain
public import Foundation

/// What a `report` answer holds at most, each a guess, measured on no app.
public let maxReportAnswerExceptions = 8
public let maxReportAnswerFrames = 40
public let maxReportAnswerMessageBytes = 1 << 10
/// The parts of a body its report's answer begins it with: the frames and the messages were read from it.
public let maxReportAnswerBodyParts = 4
/// The most bytes of one frame: a tombstone names its binary by its whole path.
let maxFrameBytes = 300
/// The most bytes of one part.
let maxBodyPartBytes = 1 << 10

/// What `report` answers: a report's frames as its symbol files named them, then the body its client sent, in parts: its file,
/// and then what its row holds as it was sent. A later page, past `skipped` parts, holds parts alone.
public struct ReportAnswer: Sendable {
  public var report: StoredReport
  /// The file's bytes, nil of one that has none, or none any more.
  public var body: Data?
  public var skipped: Int

  public init(report: StoredReport, body: Data?, skipped: Int) {
    self.report = report
    self.body = body
    self.skipped = skipped
  }

  public var text: String {
    let id = report.id.rawValue
    let holdsAll = body != nil || report.textsHoldTheError
    let rest = holdsAll ? "the body has all as they were sent" : "no call answers the rest"
    var answer = Answer(
      "report",
      [
        .own("id", String(id)), .own("project", report.project), .own("service", report.service),
        .untrusted("release", releaseText(version: report.version, build: report.build)),
        .own("kind", report.kind.rawValue), .own("arrived", shown(report.receivedAt)),
      ] + (report.at.map { [.own("happened", shown($0))] } ?? [])
        + (report.loggedAt.map { [.own("logged", shown($0))] } ?? [])
        + [.own("instance", report.instance), .own("trace", report.traceID)]
        + (skipped > 0 ? [.own("skip", String(skipped))] : []))
    if skipped == 0 {
      addReading(to: &answer, rest: rest)
    }
    let ofTheFile = body.map { bodyParts(String(decoding: $0, as: UTF8.self)) } ?? []
    let parts = ofTheFile + (report.texts.map(bodyParts) ?? [])
    if let words = wordsOfTheTexts(after: ofTheFile.count) { answer.remark(words) }
    if body == nil, report.texts == nil {
      answer.remark(
        hadNoBody
          ? "it was sent with no more than this, so it has no body" : "its body is no longer kept")
    } else if parts.isEmpty {
      answer.remark("its kept body is empty")
    } else if skipped >= parts.count {
      answer.remark("no data past the parts of its body skipped")
    }
    let page = Array(
      parts.enumerated().dropFirst(skipped).prefix(
        skipped == 0 ? maxReportAnswerBodyParts : parts.count))
    let skipped = skipped
    answer.add(
      "body", page,
      [
        .own("part") { String($0.offset + 1) },
        .untrusted("text", atMost: maxBodyPartBytes) { $0.element },
      ], isCut: skipped + page.count < parts.count, keeping: 1, spare: max(0, page.count - 1)
    ) {
      "\($0) of the \(parts.count) parts of its body shown"
        + (skipped > 0 ? " past those skipped" : "")
    } next: {
      "vigil report --id \(id) --skip \(skipped + $0)"
    }
    return answer.text(atMost: maxAnswerBytes)
  }

  /// Whether it is a server's logged error of a timed batch, whose site and message are read into its row, and that brought
  /// neither a request's id nor attributes nor lines.
  private var hadNoBody: Bool {
    guard ServiceKind(named: report.service) == .server, report.at != nil,
      report.kind == .loggedError, case .done = report.symbolication
    else { return false }
    return true
  }

  /// What the parts of the body past those of its file are, nil where there are none.
  private func wordsOfTheTexts(after file: Int) -> String? {
    guard report.texts != nil else { return nil }
    return (file > 0 ? "the parts of its body past \(file) are" : "its body is")
      + " what its row holds as it was sent, as JSON, each `at` in microseconds since 1970"
  }

  /// What the server read of the report, or why it read nothing; `rest` says where what is cut of it is.
  private func addReading(to answer: inout Answer, rest: String) {
    switch report.symbolication {
    case .waiting:
      answer.remark("not read yet: ask again in a minute for its frames")
    case .nothingToRead:
      answer.remark(
        "lines that a phone kept, sent as its person wrote to support: the body has them")
    case .raw(let reason):
      answer.remark("not read, and never will be: \(reason.rawValue)")
    case .failed(let failed):
      let file =
        switch failed.file {
        case .body: "its body"
        case .symbolFile(let id): "\(id.kind.words) of its release"
        }
      answer.remark(
        "not read: \(file) could not be read \(failed.attempts) times, and is tried again at "
          + "\(shown(failed.nextTryAt)); the server's journal has why")
    case .done(let resolved):
      answer.remark("read as \(resolved.outcome.rawValue)")
      if let group = report.group {
        answer.remark(
          "vigil groups --project \(report.project) --service \(report.service) --group \(group.rawValue) has its group"
        )
      }
      if let unread = resolved.unreadTrace {
        answer.remark("its trace gave no frame: \(unread.rawValue)")
      }
      if let notKept = notKept(of: resolved) {
        answer.remark(notKept)
      }
      let exceptions = shownExceptions(of: resolved, atMost: maxReportAnswerExceptions)
      let count = resolved.exceptionCount
      answer.add(
        "exceptions", exceptions,
        [
          .own("e") { String($0.number) }, .untrusted("type") { $0.thrown.type },
          .untrusted("message", atMost: maxReportAnswerMessageBytes) { $0.thrown.message },
        ], isCut: exceptions.count < count,
        cut: {
          "\($0) of \(count) exceptions shown, each cause after what it caused; exception \(count) is the last, the root"
        }, rest: rest)
      // as a stored report keeps them: the innermost of each, then the next of each, as the last rows are cut first and the
      // root is the last exception
      let frames = (0..<maxReportAnswerFrames).flatMap { depth in
        exceptions.filter { depth < $0.thrown.frames.count }.map {
          (exception: $0.number, frame: $0.thrown.frames[depth])
        }
      }
      let all = resolved.frameCount
      let framesShown = frames.map(\.frame)
      // the other frames' files follow, as one of them may be why the report is in no group: they give way to the frames
      // shown, and the body's later parts, which another call answers, to them. The last of them are cut first, so those
      // that could not be read stand before the rest: `status` sends its reader here for them
      let ofShown = lackedFiles(of: framesShown)
      // lookup: the files that a frame shown left
      let isOfShown = Set(ofShown)
      let ofOthers = lackedFiles(of: resolved.exceptions.flatMap(\.frames)).filter {
        !isOfShown.contains($0)
      }
      let lacked =
        ofShown + ofOthers.filter(\.state.couldNotBeRead)
        + ofOthers.filter { !$0.state.couldNotBeRead }
      answer.add(
        "symbol_files", Array(lacked.enumerated()),
        [
          .own("f") { String($0.offset + 1) }, .own("kind") { $0.element.id.kind.rawValue },
          .untrusted("debug_id") { $0.element.id.id }, .own("state") { $0.element.state.rawValue },
        ], spare: ofOthers.count
      ) {
        "\($0) of \(lacked.count) symbol files that left a frame unnamed, those of the frames shown first; "
          + "no call lists the rest"
      }
      answer.add(
        "frames", frames,
        [
          .own("e") { String($0.exception) },
          .own("f") {
            lackedFile(of: $0.frame).flatMap { lacked.firstIndex(of: $0) }.map { String($0 + 1) }
          },
          .untrusted("frame", atMost: maxFrameBytes) { frameText($0.frame) },
        ], isCut: frames.count < all,
        cut: { "\($0) of \(all) frames shown, the innermost first" }, rest: rest)
    }
  }
}

/// The first exceptions of a report and the last, the root of their chain, `limit` at the most, each with its number in the
/// chain as it was sent.
public func shownExceptions(of resolved: Resolved, atMost limit: Int) -> [(
  number: Int, thrown: Thrown
)] {
  var number = 0
  let numbered = resolved.exceptions.map { thrown in
    number += thrown.causesLeftOut + 1
    return (number: number, thrown: thrown)
  }
  return numbered.count > limit ? numbered.prefix(limit - 1) + numbered.suffix(1) : numbered
}

/// How many causes and frames of the report are not kept, and of which exceptions, those its answer shows; nil where all are.
func notKept(of resolved: Resolved) -> String? {
  let causes =
    resolved.causesLeftOut > 0
    ? [
      "\(resolved.causesLeftOut) of its \(resolved.exceptionCount) exceptions, those right before the last, are past what "
        + "the app's SDK sends or vigil reads of a stack, and no count here has their frames"
    ] : []
  let words = causes + (framesNotKept(of: resolved).map { [$0] } ?? [])
  return words.isEmpty ? nil : words.joined(separator: "; ")
}

/// Which frames `framesLeftOut` counts, after their number.
public let framesNotInAReadReport =
  "the outermost of an exception past what the app's SDK sends or vigil keeps, or ones whose line does not read as a frame, are not in the read report that vigil "
  + "keeps"

private func framesNotKept(of resolved: Resolved) -> String? {
  guard resolved.framesLeftOut > 0 else { return nil }
  let shown = shownExceptions(of: resolved, atMost: maxReportAnswerExceptions).filter {
    $0.thrown.framesLeftOut > 0
  }
  let others = resolved.framesLeftOut - shown.reduce(0) { $0 + $1.thrown.framesLeftOut }
  let ofEach =
    shown.map { "\($0.thrown.framesLeftOut) of exception \($0.number)" }
    + (others > 0 ? ["\(others) of those not shown"] : [])
  return
    "\(resolved.framesLeftOut) of its \(resolved.frameCount) frames, \(framesNotInAReadReport), and a symbol file that only they lacked is not named: \(ofEach.joined(separator: ", "))"
}

/// A body in parts of at most `maxBodyPartBytes`, each ended at a line's end where it holds one.
func bodyParts(_ body: String) -> [String] {
  var parts: [String] = []
  var part = String.UnicodeScalarView()
  var bytes = 0
  // the part's scalars and bytes up to its last line's end
  var ended = (scalars: 0, bytes: 0)
  var count = 0
  for scalar in body.unicodeScalars {
    let width = scalar.utf8.count
    if bytes + width > maxBodyPartBytes {
      let whole = ended.scalars > 0 ? ended : (scalars: count, bytes: bytes)
      parts.append(String(String.UnicodeScalarView(part.prefix(whole.scalars))))
      part = String.UnicodeScalarView(part.dropFirst(whole.scalars))
      (count, bytes, ended) = (count - whole.scalars, bytes - whole.bytes, (0, 0))
    }
    part.append(scalar)
    count += 1
    bytes += width
    if scalar == "\n" {
      ended = (count, bytes)
    }
  }
  if !part.isEmpty {
    parts.append(String(part))
  }
  return parts
}

/// A symbol file that did not name a frame it should have.
public struct LackedFile: Hashable, Sendable {
  public enum State: String, Sendable, CaseIterable {
    case missing
    case doesNotParse = "does_not_parse"
    case hasNoSliceOfItsID = "has_no_slice_of_its_id"
    /// Uploading it again changes nothing: it is right where the build wrote it, and the journal says which bound it
    /// passed.
    case pastItsBudget = "past_its_budget"
    /// It is there, and is the wrong one or has nothing at the frame.
    case namesNothingHere = "names_nothing_here"

    /// The file is there, and the server could not read it, or not to its end.
    var couldNotBeRead: Bool {
      switch self {
      case .doesNotParse, .hasNoSliceOfItsID, .pastItsBudget: true
      case .missing, .namesNothingHere: false
      }
    }

    /// "a, b or c" of the states in which the server could not read a file that is there, as `report` writes each.
    static var wordsOfThoseNotRead: String {
      let words = allCases.filter(\.couldNotBeRead).map(\.rawValue)
      return words.dropLast().joined(separator: ", ") + " or " + words.suffix(1).joined()
    }

    /// The same in a sentence.
    public var words: String { rawValue.replacing("_", with: " ") }
  }
  public var id: DebugID
  public var state: State
}

/// The symbol files that left `frames` as their client sent them, each once, in the frames' order.
func lackedFiles(of frames: [Frame]) -> [LackedFile] {
  // lookup: the files that a frame before left
  var seen: Set<LackedFile> = []
  return frames.compactMap(lackedFile).filter { seen.insert($0).inserted }
}

/// The symbol file that left the frame as its client sent it; nil where one named it or it needs none.
public func lackedFile(of frame: Frame) -> LackedFile? {
  switch frame.naming {
  case .asSent, .named: nil
  case .unnamed(let id): LackedFile(id: id, state: .namesNothingHere)
  case .unreadable(let id, .malformed): LackedFile(id: id, state: .doesNotParse)
  case .unreadable(let id, .noSliceOfItsID): LackedFile(id: id, state: .hasNoSliceOfItsID)
  case .unreadable(let id, .pastItsBudget): LackedFile(id: id, state: .pastItsBudget)
  case .noSymbolFile(let id): LackedFile(id: id, state: .missing)
  }
}

/// A frame as every answer writes it, by the names its symbol file gave it where one did.
public func frameText(_ frame: Frame) -> String {
  func place(_ file: String?, _ line: Int64?) -> String {
    guard let file else { return "" }
    return " (\(file)" + (line.map { ":\($0)" } ?? "") + ")"
  }
  switch frame {
  case .java(let java):
    // R8 names every file by its mapping's whole id, which the frame's symbol file is named by already
    let file = java.file.map { $0.hasPrefix("r8-map-id-") ? "r8" : $0 }
    return "\(java.className).\(java.method)" + place(file, java.line.map(Int64.init))
  case .javaChoice(let choice):
    return choice.words
  case .native(let native):
    return "\(native.binary) +0x\(String(native.offset, radix: 16))"
      + (native.function.map { " " + $0 } ?? "") + place(native.file, native.line.map(Int64.init))
  case .source(let source):
    return "\(source.function)" + place(source.fileID, Int64(source.line))
  }
}
