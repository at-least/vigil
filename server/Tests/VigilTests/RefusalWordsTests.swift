import Domain
import Service
import Store
import Testing

@testable import vigil

/// An admin command that meets a lost database has nothing mended and is not given again at once, as its error's words would
/// have a storage's: the page says what is done first.
@Test(arguments: [
  (nil, "."), ("shop", ", as the copy that vigil saves may still hold shop."),
])
func anAdminCommandThatMeetsALossNamesThePage(_ deleting: String?, _ end: String) {
  let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)
  #expect(
    words(AdminRefusal.databaseLost(lost, deleting: deleting)).words + "."
      == "while vigil had its database open, vigil.db was deleted or moved. Move and open nothing: RUNBOOK.md's \"A log "
      + "without its database\" says what is done. Give this command again once the database is back\(end)"
  )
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
) throws {
  // no folder is there, so no copy that a vigil saved either
  let refusal = try Settings(environment: [:]).logLostInTheOpen(
    of: "/nowhere/vigil.db", log: "/nowhere/vigil.db-wal", writes)
  #expect(
    refusal.words
      == "DATABASE_PATH is /nowhere/vigil.db, and as vigil opened it something deleted its log, /nowhere/vigil.db-wal, or put "
      + "another in its place: \(became). The next start would open what is there as if nothing was lost, so none is made, no "
      + "vigil that runs on it (`pgrep -af 'vigil serve'`) is stopped, nothing is moved and nothing is given to sqlite3, before "
      + "RUNBOOK.md's \"A log without its database\" is read")
  #expect(refusal.exitStatus == noDatabaseExitStatus)
}

/// A start whose open saw its files change says so, and not that they may have: both end so that systemd makes no start after it.
@Test(arguments: [(true, "something moved"), (false, "something may have moved")])
func aStartWhoseOpenLostAFileSaysWhetherItSawThat(_ isSeen: Bool, _ said: String) throws {
  let refusal = try Settings(environment: [:]).fileLostInTheOpen(
    of: "/nowhere/vigil.db", isSeen: isSeen, found: "what SQLite said")
  #expect(
    refusal.words.hasPrefix(
      "DATABASE_PATH is /nowhere/vigil.db, and as vigil opened it \(said), deleted or replaced the file or what is beside it. "
        + "The next start would open what is there as if nothing was lost, so none is made"))
  #expect(refusal.words.hasSuffix("What was found: what SQLite said"))
  #expect(refusal.exitStatus == noDatabaseExitStatus)
}
