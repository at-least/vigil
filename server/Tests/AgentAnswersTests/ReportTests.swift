import Domain
import Foundation
import Testing

@testable import AgentAnswers

private let noon = Timestamp(rawValue: 1_797_940_800_000_000)
private let mapping = DebugID(kind: .r8Mapping, id: "7d1e")
private let library = DebugID(kind: .elf, id: "ebd9")

private func java(_ naming: Naming, file: String? = "Cart.kt") -> Frame {
  .java(JavaFrame(className: "app.shop.Cart", method: "load", file: file, line: 8, naming: naming))
}

private func answered(
  _ symbolication: Symbolication, body: String? = "a body\n", skipped: Int = 0,
  kind: ReportKind = .androidExit, of service: String = "android", at time: Timestamp? = nil,
  texts: String? = nil, textsHoldTheError: Bool = false
) -> String {
  ReportAnswer(
    report: StoredReport(
      id: ReportID(rawValue: 9), project: "shop", service: service, version: "2.0", build: "212",
      instance: "i-1", receivedAt: noon, loggedAt: nil, at: time, traceID: nil,
      group: GroupID(rawValue: 3),
      kind: kind, blobKey: "r9", texts: texts, textsHoldTheError: textsHoldTheError,
      symbolication: symbolication),
    body: body.map { Data($0.utf8) }, skipped: skipped
  ).text
}

private func crash(_ frames: [Frame], causes: Int = 0, message: String = "x") -> Symbolication {
  .done(
    Resolved(
      outcome: .crash, unreadTrace: nil,
      exceptions: Array(
        repeating: Thrown(type: "java.lang.Error", message: message, frames: frames),
        count: 1 + causes)))
}

@Test func aReportsFramesNameTheSymbolFileEachLacked() {
  let native = Frame.native(
    NativeFrame(
      binary: "libcart.so", offset: 0x1a2b, function: nil, file: nil, line: nil,
      naming: .noSymbolFile(library)))
  #expect(
    answered(
      crash([
        java(.named(by: mapping)), java(.unnamed(mapping), file: "r8-map-id-7d1e"),
        java(.unreadable(mapping, why: .malformed), file: nil), native, native,
        java(.unreadable(mapping, why: .noSliceOfItsID)),
        java(.unreadable(mapping, why: .pastItsBudget)),
      ])) == """
        report id=9 project=shop service=android release(untrusted)="2.0 (212)" kind=androidExit \
        arrived=2026-12-22T12:00:00Z instance=i-1 trace=-; read as crash; \
        vigil groups --project shop --service android --group 3 has its group
        exceptions: e type(untrusted) message(untrusted)
        1 "java.lang.Error" "x"
        symbol_files: f kind debug_id(untrusted) state
        1 r8Mapping "7d1e" names_nothing_here
        2 r8Mapping "7d1e" does_not_parse
        3 elf "ebd9" missing
        4 r8Mapping "7d1e" has_no_slice_of_its_id
        5 r8Mapping "7d1e" past_its_budget
        frames: e f frame(untrusted)
        1 - "app.shop.Cart.load (Cart.kt:8)"
        1 1 "app.shop.Cart.load (r8:8)"
        1 2 "app.shop.Cart.load"
        1 3 "libcart.so +0x1a2b"
        1 3 "libcart.so +0x1a2b"
        1 4 "app.shop.Cart.load (Cart.kt:8)"
        1 5 "app.shop.Cart.load (Cart.kt:8)"
        body: part text(untrusted)
        1 "a body\\n"
        """)
}

private func unreadable(_ id: String) -> Frame {
  java(.unreadable(DebugID(kind: .r8Mapping, id: id), why: .malformed))
}

/// `status` leads to a report by an unreadable file of any of its frames, so its answer names that file past the frames
/// it shows, after those of the frames shown.
@Test func aReportNamesTheFilesOfTheFramesItDoesNotShow() {
  let shown = Array(repeating: java(.noSymbolFile(library)), count: maxReportAnswerFrames)
  let past = answered(crash(shown + [unreadable("deep")]))
  #expect(
    past.contains(
      "state\n1 elf \"ebd9\" missing\n2 r8Mapping \"deep\" does_not_parse\nframes: "), "\(past)")
  #expect(past.contains("; cut: 40 of 41 frames shown"), "\(past)")
  // those that could not be read stand before the missing, of the frames not shown alone, as the list is cut at its end
  let many = answered(
    crash(
      shown + (1...1_000).map { java(.noSymbolFile(DebugID(kind: .elf, id: "gone\($0)"))) }
        + [java(.unnamed(mapping)), unreadable("deep")]))
  #expect(
    many.contains(
      "state\n1 elf \"ebd9\" missing\n2 r8Mapping \"deep\" does_not_parse\n3 elf \"gone1\" missing\n"
    ),
    "\(many)")
  #expect(!many.contains("\"gone1000\""), "\(many)")
  // the frames of an exception that is not shown
  let last = Thrown(type: "java.lang.Error", message: "x", frames: [unreadable("last")])
  let first = Thrown(type: "java.lang.Error", message: "x", frames: [java(.asSent)])
  let exceptions = Array(repeating: first, count: maxReportAnswerExceptions) + [last]
  let deep = answered(.done(Resolved(outcome: .crash, unreadTrace: nil, exceptions: exceptions)))
  #expect(deep.contains("state\n1 r8Mapping \"last\" does_not_parse\n"), "\(deep)")
}

/// The files of frames that are not shown take the room that is left: they are cut before a frame shown and the file it
/// lacked, and after the parts of the body that another call answers.
@Test func theFilesOfFramesNotShownGiveWayToTheFramesShown() {
  let shown = (1...maxReportAnswerFrames).map { unreadable("shown\($0)") }
  let past = (1...1_000).map { unreadable("past\($0)") }
  let body = String(repeating: "b", count: 8 * maxBodyPartBytes)
  let answer = answered(crash(shown + past), body: body)
  #expect(answer.utf8.count <= maxAnswerBytes)
  let rows = answer.split(separator: "\n")
  #expect(rows.count { $0.hasPrefix("1 ") && $0.contains("app.shop.Cart.load") } == 40)
  #expect(rows.count { $0.contains("\"shown") } == 40)
  let files = rows.count { $0.contains("\"past") }
  #expect(files > 100, "\(answer)")
  #expect(
    answer.contains(
      "; cut: \(40 + files) of 1040 symbol files that left a frame unnamed, those of the frames shown first; "
        + "no call lists the rest"), "\(answer.prefix(400))")
  #expect(answer.contains("; cut: 1 of the 8 parts of its body shown"), "\(answer)")
  #expect(answer.hasSuffix("\nnext: vigil report --id 9 --skip 1"), "\(answer.suffix(80))")
}

/// The last cause is the root: an answer that is full, and one of a longer chain than is shown, has its innermost frame.
@Test(arguments: [6, maxReportAnswerExceptions + 2])
func aReportShowsTheRootsInnermostFrameWhateverIsCut(count: Int) {
  let chain = (1...count).map { place in
    Thrown(
      type: "app.shop.E\(place)", message: String(repeating: "m", count: 500),
      frames: (1...maxReportAnswerFrames).map { depth in
        .java(
          JavaFrame(
            className: "app.shop.\(String(repeating: "p", count: 60)).Of\(place)",
            method: "at\(depth)",
            file: nil, line: nil, naming: .asSent))
      })
  }
  let answer = answered(.done(Resolved(outcome: .crash, unreadTrace: nil, exceptions: chain)))
  #expect(answer.utf8.count <= maxAnswerBytes)
  let rows = answer.split(separator: "\n")
  #expect(rows.contains { $0.hasPrefix("\(count) \"app.shop.E\(count)\" ") }, "\(answer)")
  #expect(
    rows.contains { $0.hasPrefix("\(count) - ") && $0.hasSuffix(".Of\(count).at1\"") },
    "\(answer)")
  #expect(
    answer.components(separatedBy: "the body has all as they were sent").count == 2, "\(answer)")
}

/// Each row of the frames is one call: one that may be either of several methods is a row that says so.
@Test func aReportSaysThatAFrameIsOneOfSeveral() {
  func choice(_ names: [String], lines: [Int], leftOut: Int = 0, linesLeftOut: Int = 0) -> Frame {
    .javaChoice(
      JavaChoice(
        methods: names.map {
          JavaChoice.Method(
            className: "app.shop.Cart", method: $0, file: "Cart.kt", lines: lines,
            linesLeftOut: linesLeftOut)
        }, methodsLeftOut: leftOut, mayBeNone: false, naming: .named(by: mapping)))
  }
  let answer = answered(
    crash([
      choice(["add", "save"], lines: [7]),
      choice(["add", "clear", "load", "pay"], lines: [], leftOut: 596),
      choice(["add"], lines: [1, 2, 3, 4], linesLeftOut: 596), java(.named(by: mapping)),
    ]))
  #expect(
    answer.contains(
      """
      frames: e f frame(untrusted)
      1 - "one of 2 methods: app.shop.Cart.add (Cart.kt:7) or app.shop.Cart.save (Cart.kt:7)"
      1 - "one of 600 methods: app.shop.Cart.add (Cart.kt), app.shop.Cart.clear (Cart.kt), app.shop.Cart.load (Cart.kt), app.shop.Cart.pay (Cart.kt) or 596 others"
      1 - "app.shop.Cart.add (Cart.kt at one of 600 lines: 1, 2, 3, 4 or 596 others)"
      1 - "app.shop.Cart.load (Cart.kt:8)"

      """), "\(answer)")
}

/// The root has the number that it has in the chain as it was sent.
@Test func aReportCountsTheCausesThatAreNotRead() {
  func thrown(_ type: String) -> Thrown {
    Thrown(type: type, message: nil, frames: [java(.asSent)])
  }
  var root = thrown("Root")
  root.causesLeftOut = 7
  let answer = answered(
    .done(Resolved(outcome: .crash, unreadTrace: nil, exceptions: [thrown("Thrown"), root])))
  #expect(
    answer.contains(
      "; 7 of its 9 exceptions, those right before the last, are past what the app's SDK sends or vigil reads of a stack, and no count here "
        + "has their frames; cut: 2 of 9 exceptions shown, each cause after what it caused; exception 9 is the last, "
        + "the root; the body has all as they were sent\n"
    ), "\(answer)")
  #expect(answer.contains("\n9 \"Root\" -\n"), "\(answer)")
}

/// Those of the exceptions that are not shown are counted together, and once the body is gone nothing has them.
@Test func aReportCountsTheFramesThatAreNotKept() {
  var cut = Thrown(type: "java.lang.Error", message: "x", frames: [java(.asSent)])
  cut.framesLeftOut = 3
  let whole = Thrown(type: "java.lang.Error", message: "x", frames: [java(.asSent)])
  let read = Resolved(
    outcome: .crash, unreadTrace: nil,
    exceptions: [whole, cut] + Array(repeating: cut, count: maxReportAnswerExceptions))
  let answer = answered(.done(read), body: nil)
  #expect(
    answer.contains(
      "; 27 of its 37 frames, the outermost of an exception past what the app's SDK sends or vigil keeps, or ones whose line does not read as a frame, are not in "
        + "the read report that vigil keeps, and a symbol file that only they lacked is not named: 3 of exception 2, 3 of exception 3, 3 of exception 4, 3 of exception "
        + "5, 3 of exception 6, 3 of exception 7, 3 of exception 10, 6 of those not shown; "
    ),
    "\(answer)")
  #expect(
    answer.contains("; cut: 8 of 37 frames shown, the innermost first; no call answers the rest\n"),
    "\(answer)")
  #expect(answer.components(separatedBy: "no call answers the rest").count == 2, "\(answer)")
  #expect(
    !answered(crash([java(.asSent)])).contains("past what the app's SDK sends or vigil keeps"))
}

/// A brief says a state in a sentence.
@Test func aFilesStateIsSaidInWords() {
  #expect(LackedFile.State.pastItsBudget.words == "past its budget")
  #expect(LackedFile.State.hasNoSliceOfItsID.words == "has no slice of its id")
}

@Test func aReportNotReadSaysWhy() {
  let failed = FailedRead(file: .symbolFile(library), earlierAttempts: 1, now: noon)
  for (symbolication, words) in [
    (Symbolication.waiting, "not read yet: ask again in a minute"),
    (.raw(.bodyMissing), "not read, and never will be: bodyMissing"),
    (
      .failed(failed),
      "not read: an unstripped ELF library of its release could not be read 2 times"
    ),
  ] {
    let answer = answered(symbolication)
    #expect(answer.contains("; \(words)"), "\(answer)")
    #expect(!answer.contains("exceptions: "), "\(answer)")
  }
  #expect(answered(.waiting, body: nil).contains("; its body is no longer kept"))
}

/// The parts, end to end, are the body: a line longer than a part is cut at a character.
@Test func aBodysPartsHoldEveryCharacterOfIt() {
  for body in [
    "", "one line", String(repeating: "a line\n", count: 1_000),
    String(repeating: "é", count: 3_000),
    String(repeating: "b", count: 1_023) + "\n" + String(repeating: "c", count: 1_025) + "\r\n\n",
  ] {
    let parts = bodyParts(body)
    #expect(parts.joined() == body)
    #expect(parts.allSatisfy { !$0.isEmpty && $0.utf8.count <= maxBodyPartBytes })
  }
  // a part ends at a line's end where it holds one
  #expect(bodyParts(String(repeating: "a line\n", count: 1_000)).allSatisfy { $0.hasSuffix("\n") })
}

/// What is cut of a report whose body is gone no other call answers, though its frames are kept.
@Test func aReportWithNoBodyNamesNoneForWhatItCut() {
  let gone = answered(crash([java(.asSent)], causes: 9), body: nil)
  #expect(gone.contains("; its body is no longer kept"), "\(gone)")
  #expect(
    gone.contains("; cut: 8 of 10 exceptions shown, each cause after what it caused; "), "\(gone)")
  #expect(gone.contains("8 of 10 frames shown, the innermost first; no call answers the rest"))
  #expect(!gone.contains("the body has"), "\(gone)")
}

@Test func aReportIsCutInItsExceptionsFramesAndBody() {
  let body = (0..<200).map { "line \($0) of the body, long enough to fill a part or more\n" }
    .joined()
  let answer = answered(crash([java(.asSent)], causes: 9), body: body)
  let parts = bodyParts(body).count
  for words in [
    "cut: 8 of 10 exceptions shown", "cut: 8 of 10 frames shown",
    "cut: 4 of the \(parts) parts of its body shown",
  ] {
    #expect(answer.contains("; \(words)"), "\(words): \(answer)")
  }
  #expect(answer.hasSuffix("\nnext: vigil report --id 9 --skip 4"), "\(answer.suffix(80))")
  let second = answered(crash([java(.asSent)]), body: body, skipped: 4)
  #expect(!second.contains("frames: "))
  #expect(second.contains(" skip=4"))
  #expect(second.contains("\n5 \"line "), "\(second)")
  #expect(answered(crash([]), body: body, skipped: parts).contains("; no data past the parts"))
  // texts as long as a client may send them
  let long = String(repeating: "a", count: 9_000)
  let crafted = answered(crash([java(.asSent, file: long)], causes: 9, message: long), body: body)
  #expect(crafted.utf8.count <= maxAnswerBytes)
  // they leave out frames before the body's first part, whose next call would be this one again
  #expect(crafted.contains("\n1 \"line 0 of "), "\(crafted.suffix(300))")
  let quotes = String(repeating: "\"", count: 9_000)
  let quoting = answered(
    crash([java(.asSent, file: quotes)], causes: 9, message: quotes), body: body)
  #expect(quoting.utf8.count <= maxAnswerBytes)
  #expect(quoting.hasSuffix("\nnext: vigil report --id 9 --skip 1"), "\(quoting.suffix(80))")
}

/// A client may send a diagnostic of no text, which is kept as it came until the worker has read it.
@Test func aKeptBodyOfNoBytesIsSaidToBeEmpty() {
  for skipped in [0, 4] {
    let answer = answered(.waiting, body: "", skipped: skipped)
    #expect(answer.contains("; its kept body is empty"), "\(answer)")
    #expect(!answer.contains("no data past"), "\(answer)")
  }
}

/// A server's logged error is read into its row, so one that brought nothing beside its message has no body, and none was
/// lost. An app's was sent with a site and a message that its row held until its body went.
@Test func aLoggedErrorSentWithNothingMoreHasNoBody() {
  let read = crash([java(.asSent)])
  let ofAServer = answered(read, body: nil, kind: .loggedError, of: "shop-api", at: noon)
  #expect(
    ofAServer.contains("; it was sent with no more than this, so it has no body"), "\(ofAServer)")
  #expect(!ofAServer.contains("no longer kept"), "\(ofAServer)")
  for other in [
    answered(read, body: nil, kind: .loggedError, at: noon),
    answered(read, body: nil, kind: .androidExit, at: noon),
    answered(read, body: nil, kind: .loggedError, of: "shop-api"),
  ] {
    #expect(other.contains("; its body is no longer kept"), "\(other)")
    #expect(!other.contains("it was sent with no more"), "\(other)")
  }
}

/// A phone's kept lines have nothing to be read, and are their file.
@Test func aPhonesLinesAreInItsBody() {
  let answer = answered(.nothingToRead, body: "[1]", kind: .lines, at: noon)
  #expect(
    answer.contains(
      "; lines that a phone kept, sent as its person wrote to support: the body has them\nbody: "),
    "\(answer)")
  #expect(answer.hasSuffix("\n1 \"[1]\""), "\(answer)")
}

/// What a row holds of a report follows its file, and the answer says from which part on; alone it is the whole body. What is
/// cut of the frames is in it only where it holds the error.
@Test func aReportsBodyIsItsFileAndThenTheTextsOfItsRow() {
  let inJSON = "what its row holds as it was sent, as JSON, each `at` in microseconds since 1970"
  let texts = #"{"before":[{"at":1}]}"#
  let exit = answered(crash([java(.asSent)]), body: "a file\n", at: noon, texts: texts)
  #expect(exit.contains("; the parts of its body past 1 are \(inJSON)\n"), "\(exit)")
  #expect(
    exit.hasSuffix(
      """
      body: part text(untrusted)
      1 "a file\\n"
      2 "{\\"before\\":[{\\"at\\":1}]}"
      """), "\(exit)")
  let deep = crash([java(.asSent)], causes: 9)
  for (holdsTheError, rest) in [
    (true, "the body has all as they were sent"), (false, "no call answers the rest"),
  ] {
    let logged = answered(
      deep, body: nil, kind: .loggedError, at: noon, texts: texts, textsHoldTheError: holdsTheError)
    #expect(logged.contains("; its body is \(inJSON); "), "\(logged)")
    #expect(logged.contains("the innermost first; \(rest)\n"), "\(logged)")
    #expect(!logged.contains("no longer kept"), "\(logged)")
  }
}
