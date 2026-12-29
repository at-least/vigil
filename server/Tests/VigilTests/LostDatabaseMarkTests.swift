import Dispatch
import Domain
import Foundation
import Testing
import VigilHarness

@testable import vigil

private let lost = DatabaseLost(files: [.init(name: "vigil.db", loss: .missing)], error: nil)

/// Runs a line of the shell in `folder`, as somebody does beside vigil.
private func shell(_ line: String, in folder: URL) throws {
  let ran = try run(
    "/bin/bash", ["-euc", line], environment: ["PATH=/usr/bin:/bin"], in: folder)
  guard ran.end == .exited(0) else {
    throw HarnessError(description: "\(line): \(ran.end)\n\(ran.text)")
  }
}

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

/// What a refusal gives to take the mark away does so, also where somebody made a folder there: that is moved and not deleted, as nobody
/// knows what is in it.
@Test(arguments: [false, true])
func theStepOfTheRefusalTakesAwayWhatIsAtTheMarksPath(_ isAFolder: Bool) async throws {
  try await withFolder { folder in
    let settings = Settings(environment: [
      "DATABASE_PATH": folder.appending(path: "vigil.db").path
    ])
    try shell(isAFolder ? "mkdir -p vigil.db-lost/kept" : "echo lost > vigil.db-lost", in: folder)
    let refused = await #expect(throws: Mistake.self) { try await settings.install() }
    #expect(refused?.exitStatus == noDatabaseExitStatus)
    let said = try #require(refused?.words)
    let step = try #require(
      said.firstMatch(of: /`runuser -u <user> -- ([^`]*)`/), "\(said)")
    try shell(
      "mkdir away; \(step.output.1.replacing("<another folder>", with: "away"))", in: folder)
    let isKept = FileManager.default.fileExists(
      atPath: folder.appending(path: "away/vigil.db-lost/kept").path)
    #expect(isKept == isAFolder)
    _ = try await settings.install()
  }
}

/// The mark is beside the database's own file, as its log is: a link is followed whether or not it leads to a file, at the end of the
/// path as on the way there, and `..` is out of the folder that a link led to. What does not exist stays as it is written, and a path
/// that is no absolute one is in the working directory.
@Test func theMarkIsBesideWhatALinkLeadsTo() async throws {
  try await withFolder { folder in
    let real = try realPath(of: folder)
    func mark(of path: String) -> String {
      LostDatabaseMark(ofTheDatabaseAt: folder.path + "/" + path).path
    }
    #expect(mark(of: "vigil.db") == real + "/vigil.db-lost")
    try shell(
      """
      mkdir -p deep/disk; ln -s deep/disk link
      ln -s second.db vigil.db; ln -s /nowhere/kept.db second.db
      ln -s ../kept.db deep/disk/out.db
      ln -s /nowhere/disk gone
      """, in: folder)
    for (path, wanted) in [
      ("vigil.db", "/nowhere/kept.db-lost"),
      ("link/vigil.db", real + "/deep/disk/vigil.db-lost"),
      ("link/out.db", real + "/deep/kept.db-lost"),
      ("link/../vigil.db", real + "/deep/vigil.db-lost"),
      ("gone/vigil.db", "/nowhere/disk/vigil.db-lost"),
      ("not/made/vigil.db", real + "/not/made/vigil.db-lost"),
    ] {
      #expect(mark(of: path) == wanted, "\(path)")
    }
    let working = try realPath(of: URL(filePath: FileManager.default.currentDirectoryPath))
    #expect(LostDatabaseMark(ofTheDatabaseAt: "vigil.db").path == working + "/vigil.db-lost")
  }
}

/// A circle of links has an end, and so have links that each name two more: as many are followed as Linux follows, and the
/// next stays as it is written. The answers alone say so, however long the walk takes.
@Test func linksWithoutAnEndAreNotFollowedWithoutAnEnd() async throws {
  let linksFollowed = 40
  try await withFolder { folder in
    // no link is on the way to it, so those below are all that the walk follows
    let real = try realPath(of: folder)
    func link(_ name: String, to target: String) throws {
      try FileManager.default.createSymbolicLink(
        atPath: real + "/" + name, withDestinationPath: target)
    }
    func mark(of path: String) -> String {
      LostDatabaseMark(ofTheDatabaseAt: real + "/" + path).path
    }
    let last = linksFollowed + 1
    for number in 1..<last { try link("\(number)", to: "\(number + 1)") }
    try link("\(last)", to: "kept.db")
    #expect(mark(of: "2") == real + "/kept.db-lost")
    #expect(mark(of: "1") == real + "/\(last)-lost")

    // 8,191 links to follow to the folder itself, few enough that a walk with no bound ends by itself
    try link("l0", to: ".")
    for level in 1...12 { try link("l\(level)", to: "l\(level - 1)/l\(level - 1)") }
    #expect(mark(of: "l12/vigil.db") == real + "/l3/l3/l5/l6/l7/l8/l9/l10/l11/vigil.db-lost")

    // last, as a walk with no bound ends the process here
    try link("one", to: "two")
    try link("two", to: "one")
    for path in ["one", "one/vigil.db"] {
      #expect(mark(of: path).hasPrefix(real + "/"), "\(path): \(mark(of: path))")
    }
  }
}

#if os(Linux)
  /// A link that is there and cannot be read is none that leads nowhere: the path is refused by words that say so, and nothing is made.
  @Test func aPathWhoseLinkCannotBeReadIsRefusedForThat() async throws {
    try await withEndedProgram { pid in
      let path = "/proc/\(pid)/exe"
      #expect(LostDatabaseMark(ofTheDatabaseAt: path).path == path + "-lost")
      let refused = await #expect(throws: Mistake.self) {
        try await Settings(environment: ["DATABASE_PATH": path]).install()
      }
      #expect(
        refused?.words.contains("at \(path) stands a link that cannot be read") == true,
        "\(refused?.words ?? "")")
    }
  }
#endif
