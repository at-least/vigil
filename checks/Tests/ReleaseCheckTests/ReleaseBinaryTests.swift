import Foundation
import ProcessRunner
import ReleaseCheck
import Testing

@Test func aBinaryThatNeedsANewerGlibcThanTheBoxsIsRefused() throws {
  try refuseNewerGlibc(
    inObjdump: "0 DF *UND* (GLIBC_2.9) a\n0 DF *UND* (GLIBC_2.41) b\n(GLIBC_2.2.5) c")
  for newer in ["2.42", "2.41.1", "3.0"] {
    #expect(throws: Refused.self) {
      try refuseNewerGlibc(inObjdump: "(GLIBC_2.9) a\n(GLIBC_\(newer)) b")
    }
  }
  #expect(throws: Refused.self) { try refuseNewerGlibc(inObjdump: "") }
}

@Test func aLibraryThisMachineLacksIsRefused() throws {
  let text =
    "\tlinux-vdso.so.1 (0x1)\n\tlibz.so.1 => /lib/x86_64-linux-gnu/libz.so.1 (0x2)\n\t/lib64/ld.so (0x3)"
  // the loader, and a library linked by its path, are named by that alone
  #expect(
    try libraries(inLdd: text + "\n\t/opt/lib/libf.so (0x4)")
      == ["/lib/x86_64-linux-gnu/libz.so.1", "/lib64/ld.so", "/opt/lib/libf.so"])
  // a path with a space in it is one library's
  #expect(
    try libraries(inLdd: "\tlibz.so.1 => /opt/my lib/libz.so.1 (0x2)") == ["/opt/my lib/libz.so.1"])
  #expect(throws: Refused.self) { try libraries(inLdd: "\tlibcurl.so.4 => not found") }
}

/// A binary linked statically, a library found by a path that is not from the root, and an `ldd` that says what it found
/// in other words: none says that every library is a package's, also beside a line that is read.
@Test func aLineOfLddsThatGivesNoPathIsRefused() throws {
  let read = "\t/lib64/ld.so (0x3)\n"
  for (text, line) in [
    ("\tstatically linked", "statically linked"),
    (read + "\tlibq.so => ./libq.so (0x3)", "libq.so => ./libq.so (0x3)"),
    (read + "\tlibz.so.1 at /lib/libz.so.1", "libz.so.1 at /lib/libz.so.1"),
  ] {
    let said = try #require(#expect(throws: Refused.self) { try libraries(inLdd: text) })
      .description
    #expect(
      said.hasPrefix("ldd says a line that gives no path from the root, `\(line)`, "), "\(said)")
    #expect(said.hasSuffix("ldd said:\n\(text)"), "\(said)")
  }
}

@Test func anLddThatNamesNoLibraryIsRefused() throws {
  for text in ["", "\tlinux-vdso.so.1 (0x1)"] {
    let said = try #require(#expect(throws: Refused.self) { try libraries(inLdd: text) })
      .description
    #expect(said.hasPrefix("ldd names no library of the binary, "), "\(said)")
  }
}

private let sweep = #"{"level":"info","msg":"sweep"}"# + "\n"

/// What the journal `text`, with `byte` in the place of each `?`, is refused with, or that it is not.
private func refusal(ofJournal text: String, byte: UInt8 = UInt8(ascii: "?")) -> String {
  let journal = Data(text.utf8.map { $0 == UInt8(ascii: "?") ? byte : $0 })
  do {
    try refuseErrors(inJournal: journal)
    return "not refused"
  } catch {
    return "\(error)"
  }
}

/// The server's own lines go no higher than `error`; swift-log, by which a library writes, has `critical` above it.
@Test func aJournalsLineOfALevelThatTellsOfAFailureIsRefused() throws {
  try refuseErrors(inJournal: Data((#"{"level":"warning","msg":"x"}"# + "\n" + sweep).utf8))
  for level in ["error", "critical"] {
    let said = refusal(ofJournal: sweep + #"{"level":"\#(level)","msg":"worker: failed"}"# + "\n")
    #expect(
      said.hasPrefix(
        "the journal has a line of the level error or critical, [\"\(level): worker: failed\"]:\n"),
      "\(said)")
  }
  #expect(
    refusal(ofJournal: "Fatal error: x\n")
      == "the journal holds a line that is no JSON line of the server's: Fatal error: x")
}

/// The refusal names that line alone, also where the byte stands in a field that no check reads.
@Test func aJournalsLineWithAByteThatIsNoUTF8IsRefused() {
  #expect(
    refusal(ofJournal: sweep + #"{"level":"info","msg":"x","file":"?"}"# + "\n" + sweep, byte: 0xFF)
      == "the journal holds a line with a byte that is no UTF-8, so it is no JSON line of the server's, which "
      + "writes UTF-8 alone: look for what else writes to its standard output: "
      + "{\"level\":\"info\",\"msg\":\"x\",\"file\":\"\u{FFFD}\"}")
}

/// Of a server that has ended nothing more comes: what holds no whole line, or a part of one, is not all read.
@Test func anEndedServersJournalThatIsNotAllLinesIsRefused() {
  for text in ["", sweep + #"{"level":"error","msg":"worker: fai"#] {
    #expect(
      refusal(ofJournal: text).hasPrefix(
        "the journal of the server, which has ended, is empty or ends inside a line"))
  }
}

@Test func aHalfWrittenLastLineIsNotReadYet() throws {
  let text = #"{"level":"info","msg":"serve: listening","port":80}"# + "\n" + #"{"level":"é"#
  // its last character half written too
  #expect(try journalLines(Data(text.utf8.dropLast())).map(\.port) == [80])
}
