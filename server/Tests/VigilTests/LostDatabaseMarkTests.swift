import Dispatch
import Domain
import Foundation
import Testing
import VigilHarness

@testable import vigil

private let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)

/// What of the end of serve does not come back: a journal whose reader takes no more, or a disk that hangs.
enum Hanging: String, Codable, CaseIterable {
  case theJournal, theMark
}

/// Neither the mark nor the journal's line waits for the other, and the end waits for none of the two: the one that can be written is,
/// and serve ends by its status.
@Test(arguments: Hanging.allCases)
func whatHangsAtALossHoldsUpNeitherTheOtherNorTheEnd(_ hanging: Hanging) async throws {
  try await withFolder { folder in
    let mark = LostDatabaseMark(ofTheDatabaseAt: folder.appending(path: "vigil.db").path)
    let ended = await #expect(
      processExitsWith: .exitCode(noDatabaseExitStatus), observing: [\.standardOutputContent]
    ) { [database = mark.database as String, hanging = hanging as Hanging] in
      let mark = LostDatabaseMark(ofTheDatabaseAt: database)
      if hanging == .theJournal {
        // stdout is a pipe that nobody reads and that is full
        var ends: [Int32] = [0, 0]
        try #require(unsafe pipe(&ends) == 0)
        try #require(fcntl(ends[1], F_SETFL, O_NONBLOCK) == 0)
        let block = [UInt8](repeating: 0, count: 4_096)
        while unsafe write(ends[1], block, block.count) > 0 {}
        while unsafe write(ends[1], block, 1) > 0 {}
        try #require(fcntl(ends[1], F_SETFL, 0) == 0)
        try #require(dup2(ends[1], STDOUT_FILENO) >= 0)
      }
      // the finding thread hangs with the journal
      DispatchQueue(label: "finds the loss").async {
        endServe(for: lost, by: mark) {
          if hanging == .theMark { while true { sleep(60) } }
          return mark.remember("\(lost)")
        }
      }
      // longer than the end may take, and past it this ends by another status
      try await Task.sleep(for: .seconds(30))
    }
    let lines = String(decoding: ended?.standardOutputContent ?? [], as: UTF8.self)
    #expect(lines.contains(#""msg":"database: lost""#) == (hanging == .theMark), "\(lines)")
    // the disk that hangs is told of before the end
    #expect(lines.contains("was not written in time") == (hanging == .theMark), "\(lines)")
    #expect(FileManager.default.fileExists(atPath: mark.path) == (hanging == .theJournal))
  }
}

/// A command does not wait for a disk that hangs, and says what follows from a loss that is not remembered.
@Test func aCommandGoesOnWithoutAMarkThatIsNotWrittenInTime() {
  let free = DispatchSemaphore(value: 0)
  let failure = LostDatabaseMark(ofTheDatabaseAt: "/nowhere/vigil.db")
    .waitingAtMost(.milliseconds(10)) {
      free.wait()
      return nil
    }
  free.signal()
  #expect(
    failure?.words.hasPrefix(
      "/nowhere/vigil.db-lost, by which vigil remembers the loss, was not written in time: where it is not written yet, nothing keeps the next start"
    ) == true, "\(failure?.words ?? "none")")
}

/// The refusal of a command says beside the loss that no mark could be made, which it tries once and makes no folder for.
@Test func aCommandSaysThatItsLossIsNotRemembered() async throws {
  await #expect {
    _ = try await LostDatabaseMark(ofTheDatabaseAt: "/nowhere/vigil.db")
      .rememberingALoss { throw words(lost) }
  } throws: { error in
    (error as? Mistake)?.exitStatus == noDatabaseExitStatus
      && (error as? Mistake)?.words.hasPrefix(words(lost).words) == true
      && (error as? Mistake)?.words.contains("could not be made (No such file or directory") == true
  }
  #expect(!FileManager.default.fileExists(atPath: "/nowhere"))
}

/// The mark is a text that vigil's user and its group may read, one line of which has the loss in the journal's words.
@Test func theMarkSaysWhenAndWhatWasFoundAndWhatToRead() async throws {
  try await withFolder { folder in
    let mark = LostDatabaseMark(ofTheDatabaseAt: folder.appending(path: "vigil.db").path)
    #expect(mark.said() == nil)
    #expect(mark.remember("\(lost)") == nil)
    let text = try String(contentsOfFile: mark.path, encoding: .utf8)
    let found = try #require(text.firstMatch(of: /Found at ([0-9TZ:-]+): (.*)/))
    #expect(try Date(String(found.1), strategy: .iso8601).timeIntervalSinceNow > -60)
    #expect(found.2 == "\(lost)")
    #expect(text.contains("Read \"A log without its database\" in RUNBOOK.md"))
    let mode = try FileManager.default.attributesOfItem(atPath: mark.path)[.posixPermissions]
    #expect(mode as? Int == 0o640)
    #expect(mark.said()?.contains("\(lost)") == true)
  }
}

/// Whatever stands at the mark's path stops a start, also what vigil did not make there: it is not followed, and none of it is
/// waited for, or written to the terminal as it is.
@Test func whateverIsAtTheMarksPathIsAMark() async throws {
  try await withFolder { folder in
    let mark = LostDatabaseMark(ofTheDatabaseAt: folder.appending(path: "vigil.db").path)
    let place = URL(filePath: mark.path)
    let files = FileManager.default
    try files.createSymbolicLink(atPath: mark.path, withDestinationPath: "/nowhere")
    #expect(mark.said() == "It is no file, so not vigil's own")
    try files.removeItem(at: place)
    try #require(unsafe mkfifo(mark.path, 0o600) == 0)
    #expect(mark.said() == "It is no file, so not vigil's own")
    try files.removeItem(at: place)
    try Data().write(to: place)
    #expect(mark.said() == "It is empty")
    try Data(("a\u{1B}[31m\n b" + String(repeating: "x", count: 1 << 20)).utf8).write(to: place)
    let said = try #require(mark.said())
    #expect(said.hasPrefix("It says: a?[31m bx"))
    #expect(said.utf8.count < 5_000)
  }
}

/// The mark is beside the database's own file, as its log is: a link is followed whether or not it leads to a file.
@Test func theMarkIsBesideWhatALinkLeadsTo() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    #expect(LostDatabaseMark(ofTheDatabaseAt: path).path == path + "-lost")
    let files = FileManager.default
    try files.createSymbolicLink(atPath: path, withDestinationPath: "second.db")
    try files.createSymbolicLink(
      atPath: folder.appending(path: "second.db").path, withDestinationPath: "/nowhere/kept.db")
    #expect(LostDatabaseMark(ofTheDatabaseAt: path).path == "/nowhere/kept.db-lost")
    #expect(LostDatabaseMark(ofTheDatabaseAt: "vigil.db").path == "vigil.db-lost")
  }
}
