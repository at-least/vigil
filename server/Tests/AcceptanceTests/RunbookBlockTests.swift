#if os(Linux)
  import Foundation
  import Testing
  import VigilHarness

  // What an operator pastes to copy, put back or save the database, run as RUNBOOK.md has it. Linux alone, as the blocks read
  // /proc and take GNU's options.

  /// The block of commands at `index` among those of RUNBOOK.md's `section`, those marked `sql` left out.
  private func runbookBlock(_ section: String, _ index: Int) throws -> String {
    let runbook = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
    let text = try #require(runbook.components(separatedBy: "\n## \(section)\n").dropFirst().first)
    let ofSection = try #require(text.components(separatedBy: "\n## ").first)
    var blocks: [String] = []
    // text and block by turns, each fence at the beginning of its line
    for (place, part) in "\n\(ofSection)".components(separatedBy: "\n```").enumerated()
    where place % 2 == 1 && part.hasPrefix("\n") {
      blocks.append(String(part.dropFirst()) + "\n")
    }
    guard blocks.indices.contains(index) else {
      throw HarnessError(
        description: "RUNBOOK.md's \(section) has \(blocks.count) blocks, and none at \(index)")
    }
    return blocks[index]
  }

  private let upgrade = ("Upgrade", 0)
  private let putAway = ("Restore (going back)", 0)
  private let putBack = ("Restore (going back)", 1)
  private let hold = ("A log without its database", 0)
  private let copyFiles = ("Backup", 0)
  private let unpackFiles = ("Backup", 1)

  /// A machine for the runbook's blocks: the server's folder is /var/lib/vigil, and `operator` in it holds /root, the
  /// binary, and stand-ins for the commands that only root may give or that reach the machine's own vigil.
  private struct Box {
    let state: URL
    private var own: URL { state.appending(path: "operator") }
    var root: URL { own.appending(path: "root") }
    var binary: URL { own.appending(path: "vigil") }

    /// The programs are written by the shell and not by this process, whose descriptor a program that another test starts
    /// meanwhile may hold, and Linux starts no file that is open for writing.
    init(at state: URL) throws {
      self.state = state
      try command(["bash", "-c", Self.making, "bash", own.path])
    }

    private static let making = #"""
      set -euo pipefail
      mkdir "$1" "$1/root" "$1/bin"
      cat > "$1/bin/systemctl" << 'EOF'
      #!/bin/bash
      # main holds the number of the unit's process, and asked what was asked of the unit
      box=$(dirname "$0")/..
      main=$(cat "$box/main" 2> /dev/null || echo 0)
      kill -0 "$main" 2> /dev/null || main=0
      echo "$*" >> "$box/asked"
      if [ "$1" = "$(cat "$box/failing" 2> /dev/null)" ]; then echo "systemctl: $1 failed" >&2; exit 1; fi
      case "$*" in
        'show --property=MainPID --value vigil') echo "$main" ;;
        'stop vigil')
          [ "$main" = 0 ] || kill "$main"
          while [ "$main" != 0 ] && kill -0 "$main" 2> /dev/null; do sleep 0.02; done
          ;;
        'start vigil') ;;
        *) echo "systemctl: this stand-in knows no $*" >&2; exit 1 ;;
      esac
      EOF
      cat > "$1/bin/runuser" << 'EOF'
      #!/bin/bash
      [ "$1 $2 $3" = '-u vigil --' ] || { echo "runuser: this stand-in knows no $*" >&2; exit 1; }
      shift 3
      exec "$@"
      EOF
      cat > "$1/bin/install" << 'EOF'
      #!/bin/bash
      box=$(dirname "$0")/..
      options=()
      while [ $# -gt 2 ]; do
        case $1 in -o | -g) shift 2 ;; -m) options+=("$1" "$2"); shift 2 ;; *) options+=("$1"); shift ;; esac
      done
      if [ "$(basename "$2")" = "$(cat "$box/failing" 2> /dev/null)" ]; then
        head -c 4096 "$1" > "$2"
        echo "install: error writing '$2': No space left on device" >&2
        exit 1
      fi
      exec install "${options[@]}" "$1" "$2"
      EOF
      printf '#!/bin/bash\necho ok, 0 reports waiting\n' > "$1/bin/curl"
      printf '#!/bin/bash\necho vigil 1234abcd\n' > "$1/vigil"
      chmod +x "$1"/bin/* "$1/vigil"
      """#

    /// `block` with the machine's own folders and commands changed for this box's. One that still names any is refused.
    func changed(_ block: String) throws -> String {
      var text = block
      for (named, kept) in [
        ("/var/lib/vigil", "@state@"), ("/root/", "@root@/"), ("/opt/vigil/bin/vigil", "@binary@"),
      ] {
        text = text.replacing(named, with: kept)
      }
      text = text.replacing(/\b(systemctl|runuser|curl|install(?= -))\b/) { "@bin@/\($0.1)" }
      let folders = /\/(bin|boot|etc|home|mnt|opt|root|run|srv|sys|tmp|usr|var)\b/
      let commands =
        /\b(chown|curl|journalctl|killall|pkill|reboot|runuser|service|shutdown|su|sudo|systemctl|systemd-run|useradd|vigil-admin)\b/
      let left = text.replacing(/@bin@\/\w+/, with: "")
      if let found = left.firstMatch(of: folders)?.0 ?? left.firstMatch(of: commands)?.0 {
        throw HarnessError(
          description:
            "a block of RUNBOOK.md names the machine's own \(found), and is not run: change it for the box's in Box.changed"
        )
      }
      return
        text
        .replacing("@state@", with: state.path).replacing("@root@", with: root.path)
        .replacing("@binary@", with: binary.path)
        .replacing("@bin@", with: own.appending(path: "bin").path)
    }

    /// Gives a block in a shell of its own, its first line changed for `firstLine` where there is one.
    func give(_ block: (section: String, index: Int), firstLine: String? = nil) throws -> (
      end: ChildEnd, text: String
    ) {
      var text = try changed(try runbookBlock(block.section, block.index))
      if let firstLine {
        text = firstLine + "\n" + text.split(separator: "\n", maxSplits: 1)[1]
      }
      return try run(text)
    }

    /// Runs commands that a block printed, which name the box's own already.
    func run(_ text: String) throws -> (end: ChildEnd, text: String) {
      try outcome(["bash", "-c", text])
    }

    /// The process that the stand-in for systemctl calls the unit's.
    func setUnit(_ processID: Int32) throws {
      try Data("\(processID)".utf8).write(to: own.appending(path: "main"))
    }

    /// What fails from now on: `stop` or `start` of systemctl, or `install` to a file of this name, which it leaves cut.
    func setFailing(_ name: String) throws {
      try Data(name.utf8).write(to: own.appending(path: "failing"))
    }

    func asked() throws -> [String] {
      try String(contentsOf: own.appending(path: "asked"), encoding: .utf8)
        .split(separator: "\n").map(String.init).filter { !$0.hasPrefix("show") }
    }

    func copies() throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    }

    /// The databases that were put away, the first one first.
    func replaced() throws -> [URL] {
      try FileManager.default.contentsOfDirectory(atPath: state.path)
        .filter { $0.hasPrefix("replaced-") }.sorted().map {
          state.appending(path: $0).appending(path: "vigil.db")
        }
    }

    /// The processes, `except` left out, that have the database's files or a holder's own open.
    func holders() throws -> [Int32] {
      let found = try run(
        "find /proc/[0-9]*/fd \\( -lname '\(state.path)/*vigil.db*' -o -lname '\(root.path)/*/holder' \\) "
          + "2> /dev/null | cut -d/ -f3 | sort -un")
      return found.text.split(separator: "\n").compactMap { Int32($0) }
    }

    /// Ends what a block or a test left running on this box's files.
    func endWhatHolds() throws {
      for each in try holders() {
        kill(each, SIGKILL)
      }
    }
  }

  /// The batches the database at `file` holds.
  private func batches(in file: URL) throws -> Int {
    let text = try command(["sqlite3", "-bail", file.path, "SELECT count(*) FROM batches"])
    guard let count = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      throw HarnessError(description: "\(file.path) told no count of its batches: \(text)")
    }
    return count
  }

  /// Runs `body` with a server that is the unit's of a box, and ends every process that is left on the box's files.
  private func withBox(_ body: (Server, Box, _ key: String) async throws -> Void) async throws {
    try await withServer { server in
      let box = try Box(at: server.folder)
      try box.setUnit(try server.processID)
      let key = try await createProject(server, "shop")
      do {
        try await body(server, box, key)
        try box.endWhatHolds()
      } catch {
        try box.endWhatHolds()
        throw error
      }
    }
  }

  /// Sends `count` batches, each of which has to be answered 200.
  private func send(_ count: Int, to server: Server, key: String) async throws {
    for _ in 0..<count {
      let answer = try await sendRecords(server, key: key, try makeBatch(start: true))
      guard answer.status == 200 else {
        throw HarnessError(description: "a batch was answered \(answer.status)")
      }
    }
  }

  /// Sends batches until one is not answered 200, as when the server is stopped, and answers how many were.
  private func sendUntilTheEnd(to server: Server, key: String) async -> Int {
    var answered = 0
    while let body = try? makeBatch(start: true),
      let answer = try? await sendRecords(server, key: key, body), answer.status == 200
    {
      answered += 1
    }
    return answered
  }

  /// `<version>-<time>` of the copy that Upgrade's block said it made.
  private func version(ofTheCopyIn text: String) throws -> String {
    let match = try #require(
      text.firstMatch(of: /copied: \S*vigil-predeploy-(\S+)\.db and/), "\(text)")
    return String(match.1)
  }

  @Test(arguments: [
    "cat /etc/vigil/vigil.env", "rm /root", "journalctl -u vigil", "echo; sudo true",
    "vigil-admin init",
  ])
  func aBlockThatNamesTheMachinesOwnIsNotRun(_ block: String) async throws {
    try await withFolder { folder in
      let box = try Box(at: folder)
      #expect(throws: HarnessError.self) { try box.changed(block) }
    }
  }

  // MARK: - Upgrade

  @Test func theRunbooksCopyHoldsTheDatabase() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let ran = try box.give(upgrade)
      #expect(ran.end == .exited(0), "\(ran.text)")
      let version = try version(ofTheCopyIn: ran.text)
      #expect(try box.copies() == ["vigil-\(version).bin", "vigil-predeploy-\(version).db"])
      #expect(try batches(in: box.root.appending(path: "vigil-predeploy-\(version).db")) == 3)
      let state = try FileManager.default.contentsOfDirectory(atPath: box.state.path)
      let folders = state.filter { $0.hasPrefix("copy-") }
      #expect(folders.isEmpty, "\(state)")
    }
  }

  /// Beside a file that is missing or empty, `sqlite3` would delete the log, which may hold the only rows there are: the
  /// block stops before it, says where to go on, and copies nothing.
  @Test(arguments: [false, true])
  func theRunbooksCopyOfALostDatabaseKeepsItsLog(isEmptied: Bool) async throws {
    try await withFolder { folder in
      let box = try Box(at: folder)
      if isEmptied {
        try Data().write(to: folder.appending(path: "vigil.db"))
      }
      let log = folder.appending(path: "vigil.db-wal")
      try Data("the last writes".utf8).write(to: log)
      let ran = try box.give(upgrade)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("go to \"A log without its database\""), "\(ran.text)")
      let left = try box.copies()
      let unchecked = left.filter { $0.hasSuffix(".db.unchecked") }
      #expect(left == unchecked)
      #expect(try Data(contentsOf: log) == Data("the last writes".utf8))
    }
  }

  @Test func theRunbooksCopyOfADamagedDatabaseSaysThatItIs() async throws {
    try await withFolder { folder in
      try await withServer(in: folder) { _ in }
      let box = try Box(at: folder)
      // every page but the first
      try command([
        "dd", "if=/dev/zero", "of=\(folder.path)/vigil.db", "bs=4096", "seek=1", "count=20",
        "conv=notrunc",
      ])
      let ran = try box.give(upgrade)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(
        ran.text.contains("the file itself is\ndamaged: Restore puts an earlier copy"),
        "\(ran.text)")
    }
  }

  /// A copy goes back with the binary that reads it, so neither has its name while the other is not whole.
  @Test func theRunbooksCopyHasItsNameOnceTheBinaryIsCopiedToo() async throws {
    try await withFolder { folder in
      try await withServer(in: folder) { server in _ = try await createProject(server, "shop") }
      let box = try Box(at: folder)
      // a program that starts and cannot be read
      try command(["install", "-m", "0111", "/bin/echo", box.binary.path])
      let ran = try box.give(upgrade)
      #expect(ran.end == .exited(1), "\(ran.text)")
      let left = try box.copies()
      let named = left.filter { !$0.hasSuffix(".unchecked") }
      #expect(named.isEmpty, "\(left)")
    }
  }

  // MARK: - Restore

  enum RestoreFault: CaseIterable {
    /// The version mistyped, so that no such file is there.
    case noSuchCopy
    /// The disk full at the binary, at the copy, or systemd refusing the start.
    case binaryNotInstalled, copyNotInstalled, notStarted
    /// Nothing fails, and both blocks are given again at once.
    case givenTwice
  }

  /// Whatever fails, and what is typed next as the blocks print it, the database that was replaced keeps every row.
  @Test(arguments: RestoreFault.allCases)
  func theRunbooksRestoreKeepsWhatItReplaces(_ fault: RestoreFault) async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let version = try version(ofTheCopyIn: try box.give(upgrade).text)
      try await send(5, to: server, key: key)

      let first = try box.give(putAway)
      #expect(first.end == .exited(0), "\(first.text)")
      switch fault {
      case .noSuchCopy, .givenTwice: break
      case .binaryNotInstalled: try box.setFailing("vigil")
      case .copyNotInstalled: try box.setFailing("restored")
      case .notStarted: try box.setFailing("start")
      }
      let line = "v=\(version)"
      let faulty = try box.give(putBack, firstLine: fault == .noSuchCopy ? "v=1234abce" : line)
      let isRefused = faulty.end != .exited(0)
      #expect(isRefused == (fault != .givenTwice), "\(faulty.text)")
      let saysAgain = faulty.text.lowercased().contains("give this block again")
      #expect(saysAgain == isRefused, "\(faulty.text)")
      try box.setFailing("")

      // the first block again whatever happened, and then what is printed
      let again = try box.give(putAway)
      #expect(again.end == .exited(0), "\(again.text)")
      let last = try box.give(putBack, firstLine: line)
      #expect(last.text.contains("restored: "), "\(last.text)")
      let onceMore = try box.give(putBack, firstLine: line)
      #expect(onceMore.text.contains("nothing was done"), "\(onceMore.text)")

      #expect(try batches(in: box.state.appending(path: "vigil.db")) == 3)
      let replaced = try box.replaced()
      let counts = try replaced.map { try batches(in: $0) }.sorted()
      #expect(counts == (fault == .givenTwice || fault == .notStarted ? [3, 8] : [8]))
      #expect(try box.asked().last == "start vigil")
    }
  }

  /// A vigil whose file went from under it holds the only one, so Restore does not stop it.
  @Test(arguments: [false, true])
  func theRunbooksRestoreStopsNoVigilThatHoldsTheOnlyFile(isEmptied: Bool) async throws {
    try await withBox { server, box, key in
      let file = box.state.appending(path: "vigil.db")
      if isEmptied {
        try command(["truncate", "-s", "0", file.path])
      } else {
        try FileManager.default.removeItem(at: file)
      }
      let ran = try box.give(putAway)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("go to \"A log without its database\""), "\(ran.text)")
      #expect(try box.asked() == [])
      #expect(kill(try server.processID, 0) == 0)
    }
  }

  // MARK: - Backup

  @Test func theRunbooksBackupGoesBackWithItsFiles() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let blob = box.state.appending(path: "blobs/a-body")
      try Data("a body".utf8).write(to: blob)
      let version = try version(ofTheCopyIn: try box.give(upgrade).text)
      let ran = try box.give(copyFiles)
      #expect(ran.end == .exited(0), "\(ran.text)")
      let archive = try #require(ran.text.firstMatch(of: /copied: \S*vigil-blobs-(\S+)\.tar\.gz/))

      _ = try box.give(putAway)
      try FileManager.default.removeItem(at: box.state.appending(path: "blobs"))
      let text = try box.changed(try runbookBlock(unpackFiles.0, unpackFiles.1))
      let unpacked = try box.run(text.replacing("<time>", with: archive.1))
      #expect(unpacked.end == .exited(0), "\(unpacked.text)")
      let last = try box.give(putBack, firstLine: "v=\(version)")
      #expect(last.text.contains("restored: "), "\(last.text)")
      #expect(try Data(contentsOf: blob) == Data("a body".utf8))
      #expect(try batches(in: box.state.appending(path: "vigil.db")) == 3)
    }
  }

  // MARK: - A log without its database

  enum Loss: CaseIterable {
    case fileDeleted, fileAndLogDeleted
    /// The file and the log moved to one folder, which is then there or deleted.
    case bothMoved, bothMovedAndDeleted
    /// The log put aside by the command that vigil's refusal prints, once the file was deleted.
    case fileDeletedAndLogPutAside

    /// The commands that lose the file, given in vigil's folder.
    var commands: String {
      switch self {
      case .fileDeleted: "rm vigil.db"
      case .fileAndLogDeleted: "rm vigil.db vigil.db-wal"
      case .bothMoved: "mkdir away; mv vigil.db vigil.db-wal away"
      case .bothMovedAndDeleted: "mkdir away; mv vigil.db vigil.db-wal away; rm -r away"
      case .fileDeletedAndLogPutAside: "rm vigil.db; mkdir left; mv vigil.db-wal left"
      }
    }
  }

  /// Gives the block of the lost database while batches go on to be sent, and answers what it did and how many were
  /// answered 200 meanwhile.
  private func holdWhileSending(to server: Server, key: String, box: Box) async throws -> (
    held: (end: ChildEnd, text: String), answered: Int
  ) {
    let sending = Task { await sendUntilTheEnd(to: server, key: key) }
    // the client asks a server that has ended again until its time is up, so the last one is not waited for
    defer { sending.cancel() }
    let held = try box.give(hold)
    sending.cancel()
    return (held, await sending.value)
  }

  /// Makes one file of what is held, by what the block printed, and puts it back; answers how many batches it holds.
  private func putBackWhatIsHeld(_ held: String, box: Box) throws -> Int {
    let lines = held.split(separator: "\n").filter { $0.hasPrefix("from=") }
    let line = try #require(lines.last, "\(held)")
    let copied = try box.give(upgrade, firstLine: String(line))
    let version = try version(ofTheCopyIn: copied.text)
    let away = try box.give(putAway)
    let back = try box.give(putBack, firstLine: "v=\(version)")
    guard back.text.contains("restored: ") else {
      throw HarnessError(description: "not restored:\n\(away.text)\n\(back.text)")
    }
    return try batches(in: box.state.appending(path: "vigil.db"))
  }

  /// Every batch that vigil answered 200 until its end is in what goes back, and what was held is let go once vigil runs
  /// on that.
  @Test(arguments: Loss.allCases)
  func whatVigilAnsweredOutlivesItsLostFile(_ loss: Loss) async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try command(["bash", "-c", loss.commands], in: box.state)
      try await send(5, to: server, key: key)
      let (held, answered) = try await holdWhileSending(to: server, key: key, box: box)
      #expect(held.end == .exited(0), "\(held.text)")
      let kept = try putBackWhatIsHeld(held.text, box: box)
      #expect(kept >= 10 + answered)

      try await withServer(in: box.state) { restored in
        try box.setUnit(try restored.processID)
        let later = try box.give(hold)
        #expect(later.end == .exited(1), "\(later.text)")
        let letGo = try #require(later.text.firstMatch(of: /let go by: (.+)/), "\(later.text)")
        #expect(try box.run(String(letGo.1)).end == .exited(0))
        #expect(try box.holders() == [try restored.processID])
        try await send(1, to: restored, key: key)
      }
    }
  }

  /// The section is begun again from its first line, in a new shell each time: where the stop failed, and once all is
  /// copied.
  @Test func theBlockOfALostDatabaseGoesOnWithWhatItHolds() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.state.appending(path: "vigil.db"))
      try box.setFailing("stop")
      let failed = try box.give(hold)
      #expect(failed.end == .exited(1), "\(failed.text)")
      #expect(failed.text.contains("give this block again"), "\(failed.text)")
      try box.setFailing("")
      try await send(5, to: server, key: key)
      let (held, answered) = try await holdWhileSending(to: server, key: key, box: box)
      #expect(held.end == .exited(0), "\(held.text)")
      let again = try box.give(hold)
      #expect(again.text == held.text)
      #expect(try box.holders().count == 1)
      #expect(try putBackWhatIsHeld(again.text, box: box) >= 10 + answered)
    }
  }

  /// A vigil that was just started has a log with nothing in it, by which nothing tells that it is one: what vigil writes
  /// there after it was taken hold of is kept too.
  @Test func aLogThatIsStillEmptyIsHeld() async throws {
    try await withBox { first, box, key in
      try await send(5, to: first, key: key)
      _ = try box.run(try box.changed("systemctl stop vigil"))
      try await withServer(in: box.state) { server in
        try box.setUnit(try server.processID)
        try FileManager.default.removeItem(at: box.state.appending(path: "vigil.db"))
        try box.setFailing("stop")
        let failed = try box.give(hold)
        #expect(failed.end == .exited(1), "\(failed.text)")
        try box.setFailing("")
        try await send(5, to: server, key: key)
        let held = try box.give(hold)
        #expect(try putBackWhatIsHeld(held.text, box: box) == 10)
      }
    }
  }

  /// A second vigil that was started by hand on the same file is named, and what it answered until its own end is held.
  @Test func aSecondVigilOnTheLostDatabaseIsNamed() async throws {
    try await withBox { server, box, key in
      let other = box.state.appending(path: "second")
      try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
      let same = "DATABASE_PATH=\(box.state.path)/vigil.db"
      try await withServer(in: other, environment: [same]) { second in
        let number = try second.processID
        try await send(5, to: server, key: key)
        try FileManager.default.removeItem(at: box.state.appending(path: "vigil.db"))
        try await send(5, to: second, key: key)
        let first = try box.give(hold)
        #expect(first.end == .exited(1), "\(first.text)")
        #expect(first.text.contains("\n\(number) "), "\(first.text)")
        try await send(5, to: second, key: key)
        try command(["bash", "-c", "kill \(number); tail --pid=\(number) -f /dev/null"])
        let held = try box.give(hold)
        #expect(held.end == .exited(0), "\(held.text)")
        #expect(try putBackWhatIsHeld(held.text, box: box) == 15)
      }
    }
  }

  /// Where the unit does not run, the block says so, and holds the vigil whose number its first line has.
  @Test func aVigilThatIsNotTheUnitsIsHeldByItsNumber() async throws {
    try await withBox { server, box, key in
      let number = try server.processID
      try box.setUnit(0)
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.state.appending(path: "vigil.db"))
      let first = try box.give(hold)
      #expect(first.end == .exited(1), "\(first.text)")
      #expect(first.text.contains("\n\(number) "), "\(first.text)")
      let second = try box.give(hold, firstLine: "pid=\(number)")
      #expect(second.text.contains("\n\(number) "), "\(second.text)")
      try command(["bash", "-c", "kill \(number); tail --pid=\(number) -f /dev/null"])
      let held = try box.give(hold)
      #expect(try putBackWhatIsHeld(held.text, box: box) == 5)
    }
  }

  enum Emptying: CaseIterable {
    case emptied, emptiedAndDeleted
    /// Emptied, and written again from the log by a vigil that ran on, so that it begins as a database does.
    case emptiedAndWrittenAgain
  }

  /// What was in an emptied file is gone, and vigil may write its log into the file, at its end too: no copy is made of
  /// either, the next step that is printed is an earlier copy, and the log is kept.
  @Test(arguments: Emptying.allCases)
  func anEmptiedDatabaseIsNoCopyAndItsLogIsKept(_ emptying: Emptying) async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      let file = box.state.appending(path: "vigil.db")
      try command([
        "dd", "if=\(file.path)", "of=\(box.state.path)/first-page", "bs=4096", "count=1",
      ])
      try command(["truncate", "-s", "0", file.path])
      switch emptying {
      case .emptied: break
      case .emptiedAndDeleted: try FileManager.default.removeItem(at: file)
      case .emptiedAndWrittenAgain:
        // the first page as it was, which is what makes the rest pass for a database
        try command([
          "dd", "if=\(box.state.path)/first-page", "of=\(file.path)", "conv=notrunc",
        ])
      }
      let held = try box.give(hold)
      var last = held
      if let line = held.text.split(separator: "\n").last(where: { $0.hasPrefix("from=") }) {
        last = try box.give(upgrade, firstLine: String(line))
      }
      #expect(last.end == .exited(1), "\(last.text)")
      #expect(last.text.contains("Restore puts an earlier copy"), "\(last.text)")
      let left = try box.copies()
      let copies = left.filter { $0.hasSuffix(".db") }
      #expect(copies.isEmpty, "\(left)")
      let folders = left.filter { $0.hasPrefix("vigil-held-") }
      let folder = try #require(folders.first)
      let log = try Data(contentsOf: box.root.appending(path: "\(folder)/log-before-the-stop"))
      #expect(log.starts(with: [0x37, 0x7F, 0x06]))
    }
  }

  // MARK: - The commands that are given SQL

  /// Without the look before it, `sqlite3` would delete the log beside an emptied file at the first statement.
  @Test(arguments: ["Install", "Diagnosis: the database"])
  func theRunbooksSQLiteCommandsKeepTheLogOfAnEmptiedDatabase(_ section: String) async throws {
    try await withFolder { folder in
      try await withServer(in: folder) { _ in }
      let box = try Box(at: folder)
      let runbook = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
      let text = try #require(runbook.components(separatedBy: "\n## \(section)").dropFirst().first)
      let commands = text.split(separator: "\n").filter {
        $0.contains("sqlite3 ") && $0.hasPrefix("runuser")
      }
      let line = try #require(commands.first)
      let asking = "echo 'SELECT count(*) FROM projects;' | " + (try box.changed(String(line)))
      let whole = try box.run(asking)
      #expect(whole.end == .exited(0))
      #expect(whole.text == "0\n")

      let log = folder.appending(path: "vigil.db-wal")
      try Data("the last writes".utf8).write(to: log)
      try command(["truncate", "-s", "0", folder.appending(path: "vigil.db").path])
      let ran = try box.run(asking)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(try Data(contentsOf: log) == Data("the last writes".utf8))
    }
  }
#endif
