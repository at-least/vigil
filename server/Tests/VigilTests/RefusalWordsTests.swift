import Domain
import Service
import Store
import Testing

@testable import vigil

/// An admin command that meets a loss of the database ends as serve does, by the same words and the same status, whether the loss
/// refused a call or the close, and names what had ended it before.
@Test func anAdminCommandThatMeetsALossSaysWhatServeDoesAndEndsWithItsStatus() {
  let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
  let said =
    "while vigil had its database open, vigil.db was deleted or moved: vigil ends, stores nothing more and leaves every "
    + "file as it is. RUNBOOK.md's \"A log without its database\" says what is done before anything starts vigil or opens the "
    + "database again"
  let ofACall = words(AdminRefusal.databaseLost(lost))
  let mayHave = Settings(environment: [:]).fileLostInTheOpen(of: "/x", isSeen: false, found: "x")
  #expect(mayHave.lost == nil)
  // what the mark says
  #expect(words(notClosed: lost, after: mayHave).lost == "\(lost)")
  #expect(words(notClosed: lost, after: Mistake(words: "x")).lost == "\(lost)")
  #expect(ofACall.lost == "\(lost)")
  let full = Mistake(words: "the disk is full")
  let notClosed = StoreError.notClosed(path: "/x/vigil.db", why: "disk I/O error (10)")
  for (refusal, words, status) in [
    (ofACall, said, noDatabaseExitStatus), (words(notClosed: lost), said, noDatabaseExitStatus),
    (words(notClosed: lost, after: ofACall), said, noDatabaseExitStatus),
    (
      words(notClosed: lost, after: full),
      "the disk is full. Nor was the database closed after it: \(said)", noDatabaseExitStatus
    ),
    (
      words(notClosed: notClosed, after: full),
      "the disk is full. Nor was the database closed after it: \(notClosed)", 2
    ),
  ] {
    #expect(refusal.words == words)
    #expect(refusal.exitStatus == status)
  }
}

/// A start whose open lost the log says what became of the log's writes, as the one after it finds nothing amiss, and has nothing
/// done before the page was read.
@Test(arguments: [
  (
    StoreError.LostLogsWrites.inTheFile,
    "the writes in it are in the database's file now, which is a mix of two where another was written over it before"
  ),
  (
    .inPart(pages: 5, copied: 2),
    "of its 5 pages 2 are in the database's file now, and a program that still has it open alone has the rest"
  ),
  (
    .notInTheFile(why: "attempt to write a readonly database (8)"),
    "the writes in it are not in the database's file (attempt to write a readonly database (8)): a program that still has it "
      + "open alone has them"
  ),
])
func aStartWhoseOpenLostTheLogSaysWhatBecameOfItsWrites(
  _ writes: StoreError.LostLogsWrites, _ became: String
) {
  let refusal = Settings(environment: [:]).logLostInTheOpen(
    of: "/nowhere/vigil.db", log: "/nowhere/vigil.db-wal", writes)
  #expect(
    refusal.words
      == "DATABASE_PATH is /nowhere/vigil.db, and as vigil opened it something deleted its log, /nowhere/vigil.db-wal, or put "
      + "another in its place: \(became). The next start would open what is there as if nothing was lost, so none is made, "
      + "nothing is moved and nothing is given to sqlite3, before RUNBOOK.md's \"A log without its database\" is read"
  )
  #expect(refusal.exitStatus == noDatabaseExitStatus)
}

/// A start whose open saw its files change says so, and not that they may have: both end so that systemd makes no start after it.
@Test(arguments: [(true, "something moved"), (false, "something may have moved")])
func aStartWhoseOpenLostAFileSaysWhetherItSawThat(_ isSeen: Bool, _ said: String) {
  let refusal = Settings(environment: [:]).fileLostInTheOpen(
    of: "/nowhere/vigil.db", isSeen: isSeen, found: "what SQLite said")
  #expect(
    refusal.words.hasPrefix(
      "DATABASE_PATH is /nowhere/vigil.db, and as vigil opened it \(said), deleted or replaced the file or what is beside it. "
        + "The next start would open what is there as if nothing was lost, so none is made"))
  #expect(refusal.words.hasSuffix("What was found: what SQLite said"))
  #expect(refusal.exitStatus == noDatabaseExitStatus)
}
