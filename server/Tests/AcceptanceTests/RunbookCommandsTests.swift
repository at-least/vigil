import Foundation
import Synchronization
import Testing
import VigilHarness
import VigilWire

/// A command of RUNBOOK.md, as it stands in its code block.
private struct PageCommand: Hashable {
  let section: String
  /// The text between the block before this one, or the section's heading, and this one.
  let prose: String
  let text: String
}

/// The commands that stop vigil, copy its data and put a copy back: Install's step 2b, and each from the heading of A stop
/// to the first chapter's after Backup.
private func pageCommands() throws -> [PageCommand] {
  let all = try runbookCommands()
  guard let first = all.firstIndex(where: { $0.section == "## A stop" }),
    let last = all.lastIndex(where: { $0.section == "## Backup" })
  else { throw HarnessError(description: "RUNBOOK.md has no commands of A stop or of Backup") }
  return all.filter { $0.section == "#### 2b. In its place" } + all[first...last]
}

/// The one of them that holds `part`.
private func pageCommand(_ part: String) throws -> PageCommand {
  let found = try pageCommands().filter { $0.text.contains(part) }
  return try #require(found.count == 1 ? found.first : nil, "\(part) is in \(found.count)")
}

/// Every code block of RUNBOOK.md that is of no language, in its order.
private func runbookCommands() throws -> [PageCommand] {
  let runbook = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
  var section = ""
  var prose: [Substring] = []
  var block: [Substring]?
  var commands: [PageCommand] = []
  for line in runbook.split(separator: "\n", omittingEmptySubsequences: false) {
    let isFence = line.drop { $0 == " " }.hasPrefix("```")
    if isFence, let lines = block {
      if lines.first?.hasPrefix("```") != true {
        // a sentence is read whole, wherever its lines end
        let words = prose.joined(separator: " ").split(whereSeparator: \.isWhitespace)
        commands.append(
          PageCommand(
            section: section, prose: words.joined(separator: " "),
            text: lines.joined(separator: "\n")))
      }
      (block, prose) = (nil, [])
    } else if isFence {
      // one of a language ends too, and is dropped by its first line
      block = line.hasSuffix("```") ? [] : [line]
    } else if block != nil {
      block?.append(line)
    } else if line.hasPrefix("#") {
      (section, prose) = (String(line), [])
    } else {
      prose.append(line)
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
    for one in old new; do
      printf '#!/bin/sh\n# the %s one\n[ "$1" != version ] || { echo "vigil %s"; exit; }\n[ "$1" != serve ] || echo %s > "%s/serves"\nexec "%s" "$@"\n' \
        $one $one $one "$1" "$2" > $one
    done
    mv old opt/vigil/bin/vigil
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
      'reset-failed vigil')
        # systemd has let go of a unit that nothing holds and that did not fail
        [ -e "$box/failed" ] || { echo 'Unit vigil.service not loaded.' >&2; exit 1; }
        rm "$box/failed"
        ;;
      'restart vigil') "$0" stop vigil && "$0" start vigil ;;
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
    cat > bin/mv << 'EOF'
    #!/bin/bash
    # where the box has the file `loss`, power is lost once the first file is moved
    box=$(dirname "$0")/..
    [ -e "$box/loss" ] || exec /usr/bin/mv "$@"
    rm "$box/loss"
    files=() to=
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) to=$2; shift ;;
        -*) ;;
        *) files+=("$1") ;;
      esac
      shift
    done
    /usr/bin/mv "${files[0]}" "${to:-${files[-1]}}"
    kill -9 "$PPID"
    EOF
    cat > bin/mount << 'EOF'
    #!/bin/bash
    # the disk is the folder `disk`, and is mounted over an empty one
    box=$(realpath "$(dirname "$0")/..")
    [ "$*" = "$box/var/lib/vigil" ] || { echo "mount: this stand-in knows no $*" >&2; exit 1; }
    rmdir "$1" && exec /usr/bin/mv -T "$box/disk" "$1"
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
    guard text.firstMatch(of: /<[a-z-]/) == nil else {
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

  /// The binary that a folder goes back with.
  enum Binary {
    case ofTheCopy, installed
    /// That of a /opt/vigil/bin/vigil-replaced-<time>, by its name.
    case replaced(String)
  }

  /// Restore from the look at the folder that was made ready, or at `folder` of /var/lib, to the last look, which has to
  /// print what the first one did. `inBetween` is done before the folder has its name.
  func putInPlace(_ folder: String? = nil, binary: Binary, inBetween: () throws -> Void = {}) throws
  {
    let name = folder.map { ["vigil-ready-<time>": $0] } ?? [:]
    let looked = try give("Restore", "integrity_check", name).split(separator: "\n").map(
      String.init)
    try hold(Array(looked.prefix(2)), ["ok", "1"], "the look at the copy")
    switch binary {
    case .ofTheCopy: try give("The way back", "vigil-replaced")
    case .replaced(let name):
      let ofTheCopy = onThisMachine("/root/vigil-copy-<time>/vigil")
      try give(
        "The way back", "vigil-replaced", [ofTheCopy: onThisMachine("/opt/vigil/bin/\(name)")])
    case .installed: break
    }
    try inBetween()
    try hold(try give("Restore", "sync && mv", name), "", "the last rename")
    try startAgain()
    let last = try give("Restore", "/vigil/vigil.db \"SELECT")
    try hold(
      last.split(separator: "\n").map(String.init), Array(looked.dropFirst(2)), "the last look")
  }

  /// Restore's start, and the look at what vigil runs on.
  func startAgain() throws {
    try give("Restore", "systemctl start")
    try requireTheWholeDatabaseOpen()
  }

  /// Ends vigil as a loss of power does, which leaves the last writes in the log alone.
  func kill() throws {
    try run("kill -9 $(cat main); tail --pid=$(cat main) -s 0.05 -f /dev/null")
    let looked = try attempt("A stop", "find -L /proc").text
    try hold(looked.contains("/proc/0/fd"), true, "the look where no vigil runs, \(looked)")
    try give("A stop", "systemctl stop")
    try hold(try run("test -s var/lib/vigil/vigil.db-wal").end, .exited(0), "a log that is left")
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

  /// Creates a project, and answers its app key.
  func createProject() throws -> String {
    let said = try run("env $(cat settings) opt/vigil/bin/vigil project create shop").text
    return String(try #require(said.firstMatch(of: /ingest key (\w+)/), "\(said)").output.1)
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
  func upgrade(afterAKill: Bool = false, startsInBetween: Bool = false) throws {
    try run("cp -p new opt/vigil/bin/vigil.new")
    if afterAKill {
      try kill()
    } else {
      try stop()
    }
    let before = try run("opt/vigil/bin/vigil version").text
    let said = try give("Upgrade", "copy=")
    if startsInBetween { try run("systemctl start vigil") }
    try hold(said, "copied: \(try made("copy").path) with \(before)", "the copy")
    try give("2b. In its place", "mv -T")
    try give("Upgrade", "systemctl restart")
    try hold(try installed(), "# the new one\n", "the binary after an upgrade")
    try hold(try run("cat serves").text, "new\n", "the vigil that runs after an upgrade")
  }

  /// The old binary on the present database.
  func goBack() throws -> (end: ChildEnd, text: String) {
    try stop()
    try give("The way back", "vigil-replaced")
    try hold(try installed(), "# the old one\n", "the binary after the way back")
    return try attempt("The way back", "systemctl restart")
  }
}

/// Runs `body` with a box on which vigil runs and has a project, and stops what runs there at the end.
private func withBox(_ body: (Box, _ key: String) async throws -> Void) async throws {
  try await withFolder { folder in
    // /tmp may be a link, and what vigil has open is named by its real path
    let box = try Box(at: folder.resolvingSymlinksInPath())
    try box.run("systemctl start vigil")
    let key = try box.createProject()
    do {
      try await body(box, key)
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

      // a loss of power after the copy starts the old binary again
      try box.upgrade(startsInBetween: true)
      // an upgrade that is given again after one that failed goes back to the failed one, and says so
      try box.upgrade()
      try box.upgrade()
      #expect(try box.run("\(try box.made("copy").path)/vigil version").text == "vigil new\n")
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
      try box.putInPlace(binary: .installed)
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
        "Restore", isOfAnUpgrade ? "vigil.tar" : "test ! -s", placeholders)
      #expect(ready == "ready: \(try box.made("ready").path)\n")
      switch copy {
      case .backupWithItsArchive:
        try box.give(
          "Restore", "-xzpf",
          ["<the archive of blobs/>": try box.made("backup").appending(path: "blobs.tar.gz").path])
      case .backupsFileAlone: try box.give("Restore", "cp -aT")
      case .ofAnUpgrade, .ofAnUpgradeAfterAKill, .backupsFileAndNoBlobs: break
      }
      try box.putInPlace(binary: isOfAnUpgrade ? .ofTheCopy : .installed)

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
      let replaced = try FileManager.default.contentsOfDirectory(
        atPath: box.machine.appending(path: "opt/vigil/bin").path
      ).filter { $0.hasPrefix("vigil-replaced-") }
      try box.stop()
      try box.give("Restore", "aside=")
      try box.putInPlace(
        aside.lastPathComponent, binary: .replaced(try #require(replaced.first, "none was kept")))
      #expect(try box.installed() == "# the new one\n")
      #expect(try box.batches(in: box.state) == 5)
      #expect(try box.batches(in: try box.made("aside")) == 3)
    }
  }

  /// systemd makes the folder and vigil refuses to start: neither hides the copy that comes, nor runs another binary on it.
  @Test func aStartBeforeTheCopyCameMakesNothingThatHidesIt() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.upgrade()
      try await box.store(3, key: key)
      try box.stop()
      try box.give("Restore", "aside=")
      func expectARefusedStart() throws {
        let started = try box.run("systemctl reset-failed vigil; systemctl start vigil")
        #expect(started.end == .exited(1))
        #expect(started.text.contains("where no database is"), "\(started.text)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.state.path) == [])
      }
      try expectARefusedStart()
      try box.give("Restore", "vigil.tar")
      try box.putInPlace(binary: .ofTheCopy, inBetween: expectARefusedStart)
      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.installed() == "# the old one\n")
      let rename = try pageCommand("sync && mv -T")
      #expect(
        rename.prose.contains("go back by Upgrade's way back"),
        "the page gives the copy its name before its binary is in place: \(rename.prose)")

      // a folder that holds anything is neither replaced nor taken for the copy's, and is put aside by the same steps
      try box.give("Restore", "vigil.tar")
      let refused = try box.attempt("Restore", "sync && mv")
      #expect(refused.end == .exited(1))
      #expect(refused.text.contains("Directory not empty"), "\(refused.text)")
      try await box.store(1, key: key)
      try box.stop()
      try box.give("Restore", "aside=")
      try box.putInPlace(binary: .installed)
      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.batches(in: try box.made("aside")) == 3)
    }
  }

  /// A file whose last writes are in the log beside it is not taken for the whole, and has them once both are given.
  @Test(arguments: ["-wal", "-journal"])
  func aBackupsFileGoesBackWithTheLogBesideIt(_ log: String) async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      let file = box.machine.appending(path: "found.sqlite").path
      if log == "-wal" {
        try box.kill()
        try box.run("cp var/lib/vigil/vigil.db \(file); cp var/lib/vigil/vigil.db-wal \(file)-wal")
        try box.run("systemctl start vigil")
      } else {
        try box.give("Backup", "VACUUM INTO")
        // a write that was cut short: its first pages are in the file, and what they were in the journal
        let made = try box.made("backup").appending(path: "vigil.db").path
        let cut = """
          PRAGMA journal_mode = delete;
          CREATE TABLE filler (text);
          INSERT INTO filler SELECT hex(randomblob(500)) FROM generate_series(1, 2000);
          PRAGMA cache_size = 5;
          BEGIN;
          UPDATE filler SET text = 'cut';
          DELETE FROM batches;
          .shell cp \(made) \(file); cp \(made)-journal \(file)-journal
          """
        let ran = try box.run("sqlite3 -init /dev/null \(made) << 'EOF'\n\(cut)\nEOF")
        #expect(ran.end == .exited(0), "\(ran.text)")
      }
      try await box.store(3, key: key)
      let ofTheFile = ["<the database's file>": file]
      let refused = try box.attempt("Restore", "test ! -s", ofTheFile)
      #expect(refused.end == .exited(1))
      #expect(refused.text.isEmpty, "\(refused.text)")
      let folders = try FileManager.default.contentsOfDirectory(atPath: box.state.path + "/..")
      #expect(folders == ["vigil"])

      try box.give(
        "Restore", "$file$log", ofTheFile.merging(["<-wal or -journal>": log]) { $1 })
      if log == "-journal" {
        let looked = try box.attempt("Restore", "integrity_check")
        #expect(looked.end == .exited(1))
        #expect(
          looked.text.contains("attempt to write a readonly database"), "\(looked.text)")
        let look = try pageCommand("integrity_check").text.replacing("-readonly ", with: "")
        let ready = try box.made("ready").path
        let taken = try box.run(look.replacing("/var/lib/vigil-ready-<time>", with: ready))
        #expect(taken.text.hasPrefix("ok\n1\n"), "\(taken.text)")
      }
      try box.stop()
      try box.give("Restore", "aside=")
      try box.putInPlace(binary: .installed)
      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.batches(in: try box.made("aside")) == 5)
    }
  }

  /// A look given earlier tells nothing of a vigil that was started since, nor of a program that is no unit's.
  @Test func nothingIsCopiedOrPutAsideWhileAProcessHasTheDatabaseOpen() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      let commands = [
        ("Upgrade", "copy="), ("Restore", "aside="), ("A folder that is a disk's own", "aside="),
      ]
      func expectNothingDone(_ opener: String) throws {
        let before = try box.run("find root var").text
        for (section, part) in commands {
          let ran = try box.attempt(section, part)
          #expect(ran.end == .exited(1), "\(opener), \(section): \(ran.text)")
          #expect(
            ran.text.contains(/^\/proc\/\d+\/fd\/\d+\n/), "\(opener), \(section): \(ran.text)")
        }
        #expect(try box.run("find root var").text == before, "\(opener)")
      }
      try expectNothingDone("a vigil that was started again")
      try box.stop()
      // a statement has it open the file, and its input, which it holds open itself, never ends
      try box.run(
        """
        mkfifo input
        (echo $BASHPID > reader; exec sqlite3 -init /dev/null var/lib/vigil/vigil.db <> input > /dev/null 2>&1) &
        echo 'SELECT count(*) FROM projects;' > input
        until readlink /proc/$(cat reader)/fd/* | grep -q /vigil.db; do sleep 0.02; done
        """)
      try expectNothingDone("a sqlite3 given by hand")
      try box.run("cp var/lib/vigil/vigil.db kept; rm var/lib/vigil/vigil.db")
      try expectNothingDone("one that has the deleted file")
      try box.run("kill $(cat reader); tail --pid=$(cat reader) -s 0.05 -f /dev/null")
      try box.run("mv kept var/lib/vigil/vigil.db")
      try box.give("Upgrade", "copy=")
      try box.give("Restore", "aside=")
      #expect(try box.batches(in: try box.made("aside")) == 2)
    }
  }

  /// Where the disk was not mounted, what vigil stored in the folder beneath stays, and the disk's rows are back.
  @Test func aDiskThatWasNotMountedComesBackBesideWhatWasStoredBeneath() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.stop()
      try box.run("mv var/lib/vigil disk; mkdir var/lib/vigil")
      try box.run("env $(cat settings) opt/vigil/bin/vigil init; systemctl start vigil")
      try await box.store(3, key: try box.createProject())

      try box.stop()
      try box.give("Restore", "aside=")
      try box.give("Restore", "&& mount")
      try box.startAgain()
      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.batches(in: try box.made("aside")) == 3)
    }
  }

  /// Moved one by one, the files are cut short at a place where vigil refuses to start and not where it runs on fewer rows.
  @Test func aDisksOwnFolderIsMovedSoThatNoStartRunsOnAPartOfIt() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.upgrade(afterAKill: true)
      try await box.store(3, key: key)
      try box.kill()
      func expectARefusedStart() throws {
        let before = try box.run("find var -type f -exec cksum {} +").text
        let started = try box.run("systemctl reset-failed vigil; systemctl start vigil")
        #expect(started.end == .exited(1))
        #expect(started.text.contains("no database is"), "\(started.text)")
        #expect(try box.run("find var -type f -exec cksum {} +").text == before)
      }
      let ofADisk = "A folder that is a disk's own"

      try box.run("touch loss")
      #expect(try box.attempt(ofADisk, "aside=").end != .exited(0))
      try expectARefusedStart()
      try box.run("cd var/lib/vigil && mv vigil.db-* blobs aside-*")
      let first = try box.run("echo var/lib/vigil/aside-*").text.trimmingCharacters(
        in: .whitespacesAndNewlines)
      #expect(try box.batches(in: box.machine.appending(path: first)) == 5)

      // the copy that is made ready has a log too
      let copy = try box.made("copy").appending(path: "vigil.tar").path
      try box.run(
        "mkdir -m 0750 var/lib/vigil/ready-1 && tar -C var/lib/vigil/ready-1 -xpf - < \(copy)")
      let looked = try box.give(
        "Restore", "integrity_check", ["vigil-ready-<time>": "vigil/ready-1"])
      #expect(looked.hasPrefix("ok\n1\n"), "\(looked)")
      try box.run("touch loss")
      let name = ["ready-<time>": "ready-1"]
      #expect(try box.attempt(ofADisk, "ready-<time>", name).end != .exited(0))
      try expectARefusedStart()
      try box.give(ofADisk, "ready-<time>", name)
      try box.startAgain()
      #expect(try box.batches(in: box.state) == 2)

      // and whole, with no loss between; a copy has nothing of what was put aside there
      try box.stop()
      try box.give("Upgrade", "copy=")
      let held = try box.run("tar -tf \(try box.made("copy").path)/vigil.tar").text
      #expect(held.contains("./vigil.db\n"), "\(held)")
      #expect(!held.contains("aside-"), "\(held)")
      let said = try box.give(ofADisk, "aside=")
      let aside = try #require(said.wholeMatch(of: /put aside: (\S+)\n/), "\(said)").output.1
      #expect(try box.batches(in: URL(filePath: String(aside))) == 2)
    }
  }

  /// A backup of a file that took the lost one's place says that it was made, and lacks what vigil stored since.
  @Test func theLookBeforeABackupTellsAReplacedDatabase() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.run("cd var/lib/vigil && sqlite3 -init /dev/null vigil.db 'VACUUM INTO \"new.db\"'")
      try box.run("cd var/lib/vigil && rm vigil.db-wal vigil.db-shm; mv new.db vigil.db")
      try await box.store(3, key: key)
      let backup = try pageCommand("VACUUM INTO")
      #expect(
        backup.prose.contains(
          "the first command of A stop: where vigil runs and it does not print the three"),
        "\(backup.prose)")
      let isLost = try box.look().map { $0.hasSuffix(" (deleted)") }
      #expect(isLost == [true, true, true])
      #expect(try box.give("Backup", "VACUUM INTO").hasPrefix("backed up: "))
      #expect(try box.batches(in: try box.made("backup")) == 2)
    }
  }

  /// The schema's version stays the same where its source is edited in place, and the source tells.
  @Test func anUpgradesChangeOfTheSchemaIsToldByItsSource() async throws {
    try await withBox { box, _ in
      let made = try box.run(
        """
        set -e
        mkdir -p server/Sources/Store
        git init --quiet
        for one in old new; do
          echo $one > server/Sources/Store/Schema.swift
          git add server
          git -c user.name=one -c user.email=one@example.com commit --quiet --message $one
          git tag $one
        done
        """)
      #expect(made.end == .exited(0), "\(made.text)")
      func change(to new: String) throws -> String {
        try box.give(
          "Upgrade", "Schema.swift", ["<the old commit>": "old", "<the new one>": new])
      }
      #expect(try change(to: "new").contains("server/Sources/Store/Schema.swift | "))
      #expect(try change(to: "old") == "")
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
    var givenByName = 0
    for one in try pageCommands() {
      // the words of root's own commands, without what is quoted for a shell of vigil's user; a name in <> may hold a
      // quote
      let ofRoot = one.text.replacing("<time>", with: "").replacing(
        /<[a-z-][^<>]*>/, with: "GIVEN"
      )
      .replacing(/'[^']*'/, with: "''")
      .replacing(/\$\(date [^)]*\)/, with: "").replacing("\\\n", with: " ")
      for command in ofRoot.split(separator: "&&").map(String.init) {
        let words = command.split(whereSeparator: \.isWhitespace)
        let isNamed = words.contains { word in
          ["/var/lib/", "$ready", "$aside"].contains { word.contains($0) }
        }
        let program = words.first { !$0.contains("=") }.map(String.init) ?? "="
        let mayName = [
          "=", "runuser", "mv", "install", "findmnt", "echo", "mkdir", "mount",
        ].contains(program)
        if isNamed, !mayName { opening.append(command) }
        // root's shell opens where it writes to and what it reads
        if command.contains(/[<>]\s*"?(?:\/var\/lib|\$ready|\$aside)/) { opening.append(command) }
        // and a file that the reader names, of which the page says that it lies in no folder of vigil's user
        if command.contains(/[<>]\s*(?:GIVEN|"?\$file)/) {
          givenByName += 1
          if !one.prose.contains(/not (?:lie )?under \/var\/lib either|but under \/var\/lib/) {
            opening.append(command)
          }
        }
      }
    }
    #expect(opening == [])
    #expect(givenByName == 4)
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
    #expect(page.contains { $0.section == "### The way back" })
    let missing = given.withLock { given in page.filter { !given.contains($0) }.map(\.text) }
    #expect(missing == [], "no test of this suite gave these")
  }
}
