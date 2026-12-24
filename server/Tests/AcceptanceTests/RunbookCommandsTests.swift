import Foundation
import Synchronization
import Testing
import VigilHarness
import VigilWire

/// The sections of RUNBOOK.md whose commands stop vigil, copy its data and put a copy back, each up to the next heading.
private let sections = [
  "#### 2b. In its place", "## A stop", "## Upgrade", "### The way back", "## Restore", "## Backup",
]

/// A command of those sections, as it stands in its code block.
private struct PageCommand: Hashable {
  let section: String
  let text: String
}

private func pageCommands() throws -> [PageCommand] {
  try runbookCommands().filter { sections.contains($0.section) }
}

/// Every code block of RUNBOOK.md that is of no language, in its order; in the sections above each is one command.
private func runbookCommands() throws -> [PageCommand] {
  let runbook = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
  var section = ""
  var block: [Substring]?
  var commands: [PageCommand] = []
  for line in runbook.split(separator: "\n", omittingEmptySubsequences: false) {
    let isFence = line.drop { $0 == " " }.hasPrefix("```")
    if isFence, let lines = block {
      if lines.first?.hasPrefix("```") != true {
        commands.append(PageCommand(section: section, text: lines.joined(separator: "\n")))
      }
      block = nil
    } else if isFence {
      // one of a language ends too, and is dropped by its first line
      block = line.hasSuffix("```") ? [] : [line]
    } else if block != nil {
      block?.append(line)
    } else if line.hasPrefix("#") {
      section = String(line)
    }
  }
  return commands
}

/// The commands that a test of this suite gave, which its last test holds to be every one of the page.
private let given = Mutex<Set<PageCommand>>([])

/// A machine for the page's commands: a folder that stands for `/`, and stand-ins for what needs root's rights or reaches
/// the machine's own vigil. The vigil that runs is the built one.
private struct Box {
  let machine: URL
  private var programs: [String: String] {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    return ["PATH": "\(machine.path)/bin:\(path)"]
  }
  var state: URL { machine.appending(path: "var/lib/vigil") }

  init(at machine: URL) throws {
    self.machine = machine
    try command([
      "bash", "-c", Self.making, "bash", machine.path,
      checkout.appending(path: "server/.build/debug/vigil").path,
    ])
  }

  private static let making = #"""
    set -euo pipefail
    cd "$1"
    mkdir -p bin root opt/vigil/bin var/lib
    printf '%s\n' "DATABASE_PATH=$1/var/lib/vigil/vigil.db" PUBLIC_URL=http://127.0.0.1 LISTEN_ADDR=127.0.0.1:0 > settings
    # each binary is a file of its own that has the built vigil run
    printf '#!/bin/sh\n# the old one\nexec "%s" "$@"\n' "$2" > opt/vigil/bin/vigil
    printf '#!/bin/sh\n# the new one\nexec "%s" "$@"\n' "$2" > new
    cat > bin/systemctl << 'EOF'
    #!/bin/bash
    # main holds the number of the unit's process while one runs
    box=$(realpath "$(dirname "$0")/..")
    main=$(cat "$box/main" 2> /dev/null || echo 0)
    kill -0 "$main" 2> /dev/null && [ "$main" != 0 ] || main=0
    case "$*" in
      'show --property=MainPID --value vigil') echo "$main" ;;
      'show --property=ActiveState,MainPID vigil')
        echo "MainPID=$main"
        if [ "$main" != 0 ]; then echo ActiveState=active; elif [ -e "$box/failed" ]; then echo ActiveState=failed; else echo ActiveState=inactive; fi
        ;;
      'stop vigil')
        [ "$main" = 0 ] || { kill "$main"; tail --pid="$main" -s 0.05 -f /dev/null; }
        rm -f "$box/main"
        ;;
      'reset-failed vigil') rm -f "$box/failed" ;;
      'start vigil')
        # after a start that failed systemd tries again until it gives up, and then refuses the next
        [ ! -e "$box/failed" ] || { echo 'start of the service was attempted too often' >&2; exit 1; }
        # systemd makes the unit's StateDirectory
        mkdir -p -m 0750 "$box/var/lib/vigil"
        mapfile -t settings < "$box/settings"
        cd /
        # or the line of the start before is read
        rm -f "$box/journal"
        env -i "${settings[@]}" "$box/opt/vigil/bin/vigil" serve > "$box/journal" 2>&1 < /dev/null &
        echo $! > "$box/main"
        until grep -qs 'serve: listening' "$box/journal"; do
          kill -0 $! 2> /dev/null || { rm "$box/main"; touch "$box/failed"; cat "$box/journal" >&2; exit 1; }
          sleep 0.02
        done
        ;;
      *) echo "systemctl: this stand-in knows no $*" >&2; exit 1 ;;
    esac
    EOF
    cat > bin/runuser << 'EOF'
    #!/bin/bash
    [ "$1 $2 $3" = '-u vigil --' ] || { echo "runuser: this stand-in knows no $*" >&2; exit 1; }
    exec "${@:4}"
    EOF
    cat > bin/install << 'EOF'
    #!/bin/bash
    [ "$1 $2 $3 $4 $5" = '-d -o vigil -g vigil' ] || { echo "install: this stand-in knows no $*" >&2; exit 1; }
    exec /usr/bin/install -d "${@:6}"
    EOF
    cat > bin/date << 'EOF'
    #!/bin/bash
    # a second later each time, as two of a person's steps are
    box=$(dirname "$0")/..
    echo x >> "$box/dates"
    exec /usr/bin/date -d "@$((1800000000 + $(wc -l < "$box/dates")))" "$@"
    EOF
    # only a loss of power would show what is not flushed
    printf '#!/bin/sh\n' > bin/sync
    chmod +x bin/* opt/vigil/bin/vigil new
    mkdir -m 0750 var/lib/vigil
    env -i $(cat settings) opt/vigil/bin/vigil init
    """#

  /// Gives the one command of `section` that holds `part`, as it stands there, with this machine's folders for the box's,
  /// `<time>` that of the last folder of each kind that a command said it made, and `placeholders` for the other names in <>.
  func attempt(_ section: String, _ part: String, _ placeholders: [String: String] = [:]) throws
    -> (end: ChildEnd, text: String)
  {
    let found = try pageCommands().filter {
      $0.section.hasSuffix(section) && $0.text.contains(part)
    }
    guard found.count == 1, let one = found.first else {
      throw HarnessError(
        description:
          "RUNBOOK.md's \(section) has \(found.count) commands that hold \(part), and one is given here: "
          + "correct RunbookCommandsTests where the page changed")
    }
    var text = one.text
    text = onThisMachine(text)
    for (name, value) in placeholders {
      guard text.contains(name) else {
        throw HarnessError(description: "the command names no \(name): \(text)")
      }
      text = text.replacing(name, with: value)
    }
    text = text.replacing("find / ", with: "find \(machine.path) ")
    text = try text.replacing(/vigil-(copy|aside|ready|backup)-<time>/) {
      "vigil-\($0.output.1)-\(try time(of: $0.output.1))"
    }
    guard text.firstMatch(of: /<[a-z]/) == nil else {
      throw HarnessError(description: "a name in <> is not given: \(text)")
    }
    // as an interactive shell of root's does, which goes on after a command that failed
    let ran = try run(text)
    given.withLock { _ = $0.insert(one) }
    let said = ran.text
    let kinds = said.matches(of: /vigil-(copy|aside|ready|backup)-(\S+)/)
    if ran.end == .exited(0), let made = kinds.last, said.contains(/^[a-z ]+: \//) {
      try Data(made.output.2.utf8).write(to: timeFile(of: made.output.1))
    }
    return ran
  }

  /// A command with this machine's folders for the box's.
  func onThisMachine(_ text: String) -> String {
    ["/var/lib", "/root", "/opt"].reduce(text) { $0.replacing($1, with: machine.path + $1) }
  }

  /// Gives a command that has to end well, and answers what it printed.
  @discardableResult
  func give(_ section: String, _ part: String, _ placeholders: [String: String] = [:]) throws
    -> String
  {
    let ran = try attempt(section, part, placeholders)
    guard ran.end == .exited(0) else {
      throw HarnessError(description: "\(section), \(part), ended with \(ran.end): \(ran.text)")
    }
    return ran.text
  }

  /// Runs a line of the shell with this machine's programs.
  @discardableResult
  func run(_ line: String) throws -> (end: ChildEnd, text: String) {
    try outcome(["bash", "-c", line], in: machine, environment: programs)
  }

  private func timeFile(of kind: Substring) -> URL { machine.appending(path: "time-\(kind)") }

  private func time(of kind: Substring) throws -> String {
    try String(contentsOf: timeFile(of: kind), encoding: .utf8)
  }

  /// The folder of a kind that a command made last.
  func made(_ kind: Substring) throws -> URL {
    let parent = kind == "copy" || kind == "backup" ? "root" : "var/lib"
    return machine.appending(path: "\(parent)/vigil-\(kind)-\(try time(of: kind))")
  }

  // MARK: What the page has in more than one place

  /// Refuses what a step printed or left that is not what the page says.
  private func hold<Value: Equatable>(_ got: Value, _ wanted: Value, _ step: String) throws {
    guard got == wanted else {
      throw HarnessError(description: "\(step): \(got), and \(wanted) was wanted")
    }
  }

  /// A stop's three commands.
  func stop() throws {
    try requireTheWholeDatabaseOpen()
    try give("A stop", "systemctl stop")
    try hold(
      try give("A stop", "ActiveState"), "MainPID=0\nActiveState=inactive\n",
      "the look after a stop")
  }

  func requireTheWholeDatabaseOpen() throws {
    try hold(try look(), ["vigil.db", "vigil.db-shm", "vigil.db-wal"], "the look before a stop")
  }

  /// The files that the look before a stop prints: the names of those in /var/lib/vigil, and the whole of any other line.
  func look() throws -> [String] {
    try give("A stop", "find -L /proc").split(separator: "\n").map { line in
      let parts = line.split(separator: " ", maxSplits: 1)
      let path = parts.last.map(String.init) ?? ""
      let isEmptied = parts.first == "0" && path.hasSuffix("/vigil.db")
      let isOwn = !isEmptied && path.hasPrefix(state.path + "/") && !path.contains(" ")
      return isOwn ? String(path.dropFirst(state.path.count + 1)) : String(line)
    }.filter { !$0.hasPrefix("blobs/") && !$0.hasSuffix(" \(machine.path)/journal") }.sorted()
  }

  /// Restore from the look at the folder that was made ready to the last look, which has to print what the first one did.
  func putReadyInPlace(binaryOfTheCopy: Bool) throws {
    let looked = try give("Restore", "integrity_check").split(separator: "\n").map(String.init)
    try hold(Array(looked.prefix(2)), ["ok", "1"], "the look at the copy")
    try hold(try give("Restore", "sync && mv"), "", "the last rename")
    if binaryOfTheCopy { try give("The way back", "vigil-replaced") }
    try give("Restore", "systemctl start")
    try requireTheWholeDatabaseOpen()
    let last = try give("Restore", "/vigil/vigil.db \"SELECT")
    try hold(
      last.split(separator: "\n").map(String.init), Array(looked.dropFirst(2)), "the last look")
  }

  // MARK: What is stored

  /// Has the vigil that runs store `count` batches, each of a report whose body is a file.
  func store(_ count: Int, key: String) async throws {
    let journal = try String(contentsOf: machine.appending(path: "journal"), encoding: .utf8)
    let port = try #require(journal.firstMatch(of: /"serve: listening","port":(\d+)/), "\(journal)")
    let url = try #require(URL(string: "http://127.0.0.1:\(port.output.1)"))
    for _ in 0..<count {
      let answer = try await request(
        .post, "/" + API.SendRecords.path, of: url,
        headers: [(name: "Authorization", value: "Bearer \(key)")], body: try makeBatch(start: true)
      )
      guard answer.status == 200 else {
        throw HarnessError(description: "a batch was answered \(answer.status)")
      }
    }
  }

  /// The batches that the database in `folder` holds, with those of its log.
  func batches(in folder: URL) throws -> Int {
    let text = try command([
      "sqlite3", "-init", "/dev/null", "-readonly", folder.appending(path: "vigil.db").path,
      "SELECT count(*) FROM batches",
    ])
    return try #require(Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), "\(text)")
  }

  /// Which binary is installed: its file's second line.
  func installed() throws -> String {
    try run("sed -n 2p opt/vigil/bin/vigil").text
  }

  /// An upgrade by the page, to the new binary; Install's step 2a is a build and a copy between machines.
  func upgrade(afterAKill: Bool = false) throws {
    try run("cp -p new opt/vigil/bin/vigil.new")
    if afterAKill {
      // which leaves the last writes in the log alone
      try run("kill -9 $(cat main); tail --pid=$(cat main) -s 0.05 -f /dev/null")
      let looked = try attempt("A stop", "find -L /proc").text
      try hold(looked.contains("/proc/0/fd"), true, "the look where no vigil runs, \(looked)")
      try give("A stop", "systemctl stop")
      try hold(try run("test -s var/lib/vigil/vigil.db-wal").end, .exited(0), "a log that is left")
    } else {
      try stop()
    }
    let said = try give("Upgrade", "copy=")
    try hold(said, "copied: \(try made("copy").path)\n", "the copy")
    try give("2b. In its place", "mv -T")
    try give("Upgrade", "systemctl start")
    try hold(try installed(), "# the new one\n", "the binary after an upgrade")
  }

  /// The old binary on the present database.
  func goBack() throws -> (end: ChildEnd, text: String) {
    try stop()
    try give("The way back", "vigil-replaced")
    try hold(try installed(), "# the old one\n", "the binary after the way back")
    return try attempt("The way back", "systemctl start")
  }
}

/// Runs `body` with a box on which vigil runs and has a project, and stops what runs there at the end.
private func withBox(_ body: (Box, _ key: String) async throws -> Void) async throws {
  try await withFolder { folder in
    // /tmp may be a link, and what vigil has open is named by its real path
    let box = try Box(at: folder.resolvingSymlinksInPath())
    try box.run("systemctl start vigil")
    let said = try box.run("env $(cat settings) opt/vigil/bin/vigil project create shop").text
    let key = try #require(said.firstMatch(of: /ingest key (\w+)/), "\(said)").output.1
    do {
      try await body(box, String(key))
      try box.run("systemctl stop vigil")
    } catch {
      try box.run("systemctl stop vigil")
      throw error
    }
  }
}

/// RUNBOOK.md's commands from "A stop" to "Backup" end as the page says they do, on a real database that the built vigil
/// runs on. One after another, as the last test asks what the others gave.
@Suite(
  .serialized,
  .enabled(if: isLinux, "the box is Linux: the commands read /proc and take GNU's options"))
private struct RunbookCommandsTests {
  @Test func anUpgradeAndItsWayBackKeepEveryRow() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.upgrade()
      try await box.store(3, key: key)
      let back = try box.goBack()
      #expect(back.end == .exited(0), "\(back.text)")
      try await box.store(1, key: key)
      #expect(try box.batches(in: box.state) == 6)
    }
  }

  /// The old binary refuses the database, and changes nothing in it; the copy goes back, and what is put aside has the rest.
  @Test func aWayBackOverAChangedSchemaIsTheCopysRestore() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.upgrade()
      try await box.store(3, key: key)
      // what a new binary's change of the schema leaves, as there is no such binary yet
      try command([
        "sqlite3", box.state.appending(path: "vigil.db").path, "PRAGMA user_version = 2",
      ])
      let back = try box.goBack()
      #expect(back.end == .exited(1), "\(back.text)")
      #expect(
        back.text.contains("a database of schema 2, and this vigil reads schema 1 alone"),
        "\(back.text)")
      #expect(try box.give("The way back", "user_version") == "2\n")

      try box.give("A stop", "systemctl stop")
      try box.give("Restore", "aside=")
      try box.give("Restore", "vigil.tar")
      try box.putReadyInPlace(binaryOfTheCopy: false)
      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.installed() == "# the old one\n")
      // one binary was kept, the one that the folder put aside ran on
      #expect(try box.run("sed -n 2p opt/vigil/bin/vigil-replaced-*").text == "# the new one\n")
      #expect(try box.batches(in: try box.made("aside")) == 5)
    }
  }

  enum Copy: CaseIterable {
    case ofAnUpgrade, ofAnUpgradeAfterAKill, backupWithItsArchive, backupsFileAlone,
      backupsFileAndNoBlobs
  }

  /// An older copy takes the place of a database that has more, whichever copy it is, and the one that had more goes back.
  @Test(arguments: Copy.allCases)
  func aRestoreRunsOnTheCopyAndPutsEveryRowAside(_ copy: Copy) async throws {
    let isOfAnUpgrade = copy == .ofAnUpgrade || copy == .ofAnUpgradeAfterAKill
    try await withBox { box, key in
      try await box.store(2, key: key)
      // what a disk's own folder has, and vigil's user may not read
      try box.run("mkdir -m 0 var/lib/vigil/lost+found")
      try box.run("mkdir var/lib/vigil/blobs/kept; echo body > var/lib/vigil/blobs/kept/one")
      var placeholders: [String: String] = [:]
      if isOfAnUpgrade {
        try box.upgrade(afterAKill: copy == .ofAnUpgradeAfterAKill)
      } else {
        #expect(
          try box.give("Backup", "VACUUM INTO") == "backed up: \(try box.made("backup").path)\n")
        try box.give("Backup", "blobs.tar.gz")
        let left = try FileManager.default.contentsOfDirectory(atPath: box.state.path)
          .filter { $0.hasPrefix("backup-") }
        #expect(left == [])
        // an operator's own job may keep it anywhere, by any name
        let elsewhere = box.machine.appending(path: "nightly.sqlite")
        try FileManager.default.moveItem(
          at: try box.made("backup").appending(path: "vigil.db"), to: elsewhere)
        placeholders = ["<the database's file>": elsewhere.path]
      }
      try await box.store(3, key: key)

      // root, who may read it, gives the next
      try box.run("chmod 700 var/lib/vigil/lost+found")
      #expect(try box.give("Restore", "findmnt").contains("TARGET"))
      #expect(try box.give("Restore", "find / ").contains("\(box.state.path)/vigil.db\n"))
      try box.stop()
      #expect(try box.give("Restore", "aside=") == "put aside: \(try box.made("aside").path)\n")
      let aside = try box.made("aside")
      if copy == .backupsFileAndNoBlobs {
        try FileManager.default.removeItem(at: aside.appending(path: "blobs"))
      }
      let ready = try box.give(
        "Restore", isOfAnUpgrade ? "vigil.tar" : "cat >", placeholders)
      #expect(ready == "ready: \(try box.made("ready").path)\n")
      switch copy {
      case .backupWithItsArchive:
        try box.give(
          "Restore", "-xzpf",
          ["<the archive of blobs/>": try box.made("backup").appending(path: "blobs.tar.gz").path])
      case .backupsFileAlone: try box.give("Restore", "cp -aT")
      case .ofAnUpgrade, .ofAnUpgradeAfterAKill, .backupsFileAndNoBlobs: break
      }
      try box.putReadyInPlace(binaryOfTheCopy: isOfAnUpgrade)

      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.batches(in: aside) == 5)
      let hasBodies = FileManager.default.fileExists(
        atPath: box.state.appending(path: "blobs/kept/one").path)
      #expect(hasBodies == (copy != .backupsFileAndNoBlobs))
      let modes = try box.run("stat -c %a var/lib/vigil var/lib/vigil/vigil.db var/lib/vigil/blobs")
        .text
      #expect(modes == "750\n640\n750\n")
      if isOfAnUpgrade { #expect(try box.installed() == "# the old one\n") }
      try await box.store(1, key: key)
      #expect(try box.batches(in: box.state) == 3)

      // the folder that was put aside goes back by the same steps, with its name for that of the one made ready
      guard copy == .ofAnUpgrade else { return }
      try box.stop()
      try box.run("mv '\(aside.path)' '\(try box.made("ready").path)'")
      try box.give("Restore", "aside=")
      try box.putReadyInPlace(binaryOfTheCopy: false)
      #expect(try box.batches(in: box.state) == 5)
      #expect(try box.batches(in: try box.made("aside")) == 3)
    }
  }

  /// systemd makes the folder and vigil refuses to start: neither hides the copy that comes.
  @Test func aStartBeforeTheCopyCameMakesNothingThatHidesIt() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.upgrade()
      try await box.store(3, key: key)
      try box.stop()
      try box.give("Restore", "aside=")
      let started = try box.run("systemctl start vigil")
      #expect(started.end == .exited(1))
      #expect(started.text.contains("where no database is"), "\(started.text)")
      #expect(try FileManager.default.contentsOfDirectory(atPath: box.state.path) == [])
      try box.give("Restore", "vigil.tar")
      try box.putReadyInPlace(binaryOfTheCopy: true)
      #expect(try box.batches(in: box.state) == 2)

      // and a folder that holds anything is neither replaced nor taken for the copy's
      try box.stop()
      try box.give("Restore", "vigil.tar")
      let refused = try box.attempt("Restore", "sync && mv")
      #expect(refused.end == .exited(1))
      #expect(refused.text.contains("Directory not empty"), "\(refused.text)")
      #expect(try box.batches(in: box.state) == 2)
    }
  }

  /// What becomes of a running vigil's database: a line of the shell, given in its folder, and what the look then prints
  /// in place of a name.
  struct Loss: CustomTestStringConvertible {
    let testDescription: String
    let line: String
    let printed: String
    /// How the database is whole again once vigil is stopped, as "A log without its database" says; nil where it is not.
    var mending: String?
  }

  @Test(arguments: [
    Loss(testDescription: "deleted", line: "rm vigil.db", printed: "vigil.db (deleted)"),
    Loss(testDescription: "emptied", line: "truncate -s 0 vigil.db", printed: "0 "),
    Loss(
      testDescription: "moved", line: "mv vigil.db ../lost.db", printed: "/lost.db",
      mending: "mv ../lost.db vigil.db"),
    Loss(
      testDescription: "replaced", line: "cp vigil.db new.db; mv new.db vigil.db",
      printed: "vigil.db (deleted)"),
    Loss(
      testDescription: "log deleted", line: "rm vigil.db-wal", printed: "vigil.db-wal (deleted)",
      mending: ":"),
    Loss(
      testDescription: "log replaced", line: "echo x > new; mv new vigil.db-wal",
      printed: "vigil.db-wal (deleted)",
      mending: ":"),
  ])
  func theLookBeforeAStopTellsALostDatabase(_ loss: Loss) async throws {
    try await withBox { box, key in
      try await box.store(4, key: key)
      try box.requireTheWholeDatabaseOpen()
      try box.run("cd var/lib/vigil && \(loss.line)")
      let looked = try box.look()
      let isTold = looked.contains { $0.contains(loss.printed) }
      let ofTheLost = loss.printed.hasPrefix("vigil.db-wal") ? "vigil.db-wal" : "vigil.db"
      #expect(isTold, "\(looked)")
      #expect(looked.count == 3)
      #expect(!looked.contains(ofTheLost), "\(looked)")
      if let mending = loss.mending {
        try box.give("A stop", "systemctl stop")
        try box.run("cd var/lib/vigil && \(mending)")
        #expect(try box.batches(in: box.state) == 4)
      }
    }
  }

  /// Without the look before it, `sqlite3` would delete the log beside an emptied file at the first statement. Each command
  /// of RUNBOOK.md that is given SQL, or has its own, is run on a whole database and then on that one.
  @Test func everyCommandThatOpensTheDatabaseKeepsALostOnesLog() async throws {
    try await withBox { box, _ in
      let commands = try runbookCommands().map(\.text).filter { $0.contains("sqlite3 ") }
      #expect(commands.count == 6)
      let given = commands.map { command in
        "echo 'SELECT count(*) FROM projects;' | { "
          + box.onThisMachine(command).replacing("vigil-ready-<time>", with: "vigil") + "\n}"
      }
      for command in given {
        let whole = try box.run(command)
        #expect(whole.end == .exited(0), "\(command): \(whole.text)")
      }
      try box.run("systemctl stop vigil")
      let log = box.state.appending(path: "vigil.db-wal")
      try Data("the last writes".utf8).write(to: log)
      try box.run("truncate -s 0 var/lib/vigil/vigil.db")
      for command in given {
        let lost = try box.run(command)
        #expect(lost.end == .exited(1), "\(command): \(lost.text)")
        let kept = try? Data(contentsOf: log)
        #expect(kept == Data("the last writes".utf8), "\(command)")
      }
    }
  }

  /// vigil's user may make a link of any path in its folder, or put a program there: root names the folder itself or one
  /// beside it, and what reads or writes in one runs as that user, `sqlite3` with no file of settings and to read alone.
  @Test func rootOpensNothingInAFolderOfVigilsUser() throws {
    var opening: [String] = []
    for one in try pageCommands() {
      // the words of root's own commands, without what is quoted for a shell of vigil's user
      let ofRoot = one.text.replacing(/'[^']*'/, with: "''").replacing("<time>", with: "")
        .replacing(/\$\(date [^)]*\)/, with: "").replacing("\\\n", with: " ")
      for command in ofRoot.split(separator: "&&").map(String.init) {
        let words = command.split(whereSeparator: \.isWhitespace)
        let isNamed = words.contains { word in
          ["/var/lib/", "$ready", "$aside"].contains { word.contains($0) }
        }
        let program = words.first { !$0.contains("=") }.map(String.init) ?? "="
        let mayName = ["=", "runuser", "mv", "install", "findmnt", "echo"].contains(program)
        if isNamed, !mayName { opening.append(command) }
        // root's shell opens where it writes to
        if command.contains(/>\s*"?(?:\/var\/lib|\$ready|\$aside)/) { opening.append(command) }
      }
    }
    #expect(opening == [])
    let ofSQL = try runbookCommands().map(\.text).filter { $0.contains("sqlite3 ") }
    let unguarded = ofSQL.filter { command in
      // the one that a key is put back by writes
      !command.contains("runuser -u vigil -- sh -c '")
        || !command.contains("sqlite3 -init /dev/null -")
        || !(command.contains("-readonly") || command.contains("-cmd \".timeout"))
    }
    #expect(unguarded == [])
  }

  /// Last in the suite, which has given them all by then: run alone it fails.
  @Test func everyCommandOfThePageIsGivenByATest() throws {
    let page = try pageCommands()
    #expect(Set(page.map(\.section)) == Set(sections))
    let missing = given.withLock { given in page.filter { !given.contains($0) }.map(\.text) }
    #expect(missing == [], "no test of this suite gave these")
  }
}
