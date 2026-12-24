import Foundation
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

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

/// A document's words, by which a sentence is found whole wherever its lines end.
private func words(of document: String) throws -> String {
  let text = try String(contentsOf: checkout.appending(path: document), encoding: .utf8)
  return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// The three ways of RUNBOOK.md's "A log without its database", in its order.
private enum WayBack {
  case movingBack, theFileAlone, restore
}

/// The commands that a test of this suite gave, which its last test holds to be every one of the page.
private let given = Mutex<Set<PageCommand>>([])

/// A machine for the page's commands: a folder that stands for `/`, and stand-ins for what needs root's rights or reaches
/// the machine's own vigil. The vigil that runs is the built one.
private struct Box {
  let machine: URL
  /// Whether the shell ends at a command that fails, an unset variable and a pipeline any of which fails, as an agent's
  /// often does.
  var isStrict = false
  private var programs: [String: String] {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    // a box's clock may be of any zone
    return ["PATH": "\(machine.path)/bin:\(path)", "TZ": "UTC-8"]
  }
  /// The day and the hour of the clock of `date`'s stand-in in UTC, as step 4's look prints the newest batch's time.
  private static let hour = "20270115T08"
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
    # the file `changes` has the new one make a schema of its own, as it stands in a partial index's condition
    for one in old new; do
      cat > $one << EOF
    #!/bin/sh
    # the $one one
    [ "\$1" != version ] || { echo "vigil $one"; exit; }
    [ "\$1" != serve ] || echo $one > "$1/serves"
    if [ "\$1" = init ] && [ $one = new ] && [ -e "$1/changes" ]; then
      "$2" init && exec sqlite3 -init /dev/null "\$DATABASE_PATH" "\$(cat "$1/changes")"
    fi
    exec "$2" "\$@"
    EOF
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
        "$box/bin/date" -u +%Y%m%dT%H%M%S > "$box/started"
        # `reading` names a file that vigil has open, as it has one of blobs/ while it reads it
        exec 9< "$(cat "$box/reading" 2> /dev/null || echo /dev/null)"
        env -i "${settings[@]}" "$box/opt/vigil/bin/vigil" serve > "$box/journal" 2>&1 < /dev/null &
        exec 9<&-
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
    cat > bin/find << 'EOF'
    #!/bin/bash
    # among the processes that the shell named one has ended since
    case "$1" in /proc/*) set -- /proc/0/fd "$@" ;; esac
    exec /usr/bin/find "$@"
    EOF
    cat > bin/sync << 'EOF'
    #!/bin/bash
    # only a loss of power would show what is not flushed: here `synced` names what was there to flush
    box=$(realpath "$(dirname "$0")/..")
    /usr/bin/find "$box/var/lib" "$box/root" "$box/opt" -type f -size +0 > "$box/synced"
    EOF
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
    text = try text.replacing(/vigil-(copy|aside|ready|backup)-<time>/) {
      "vigil-\($0.output.1)-\(try time(of: $0.output.1))"
    }
    guard text.firstMatch(of: /<[a-z]/) == nil else {
      throw HarnessError(description: "a name in <> is not given: \(text)")
    }
    let ran = try run((isStrict ? "set -euo pipefail\n" : "") + text)
    given.withLock { _ = $0.insert(one) }
    let said = ran.text
    let kinds = said.matches(of: /vigil-(copy|aside|ready|backup)-(\S+)/)
    if ran.end == .exited(0), let made = kinds.last, said.contains(/^[a-z ]+: \//) {
      try hold(String(made.output.2.prefix(Self.hour.count)), Self.hour, "a name's time in UTC")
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

  /// A stop's two commands.
  func stop() throws {
    try requireTheWholeDatabaseOpen()
    try hold(
      try give("A stop", "systemctl stop"), "MainPID=0\nActiveState=inactive\n", "a stop")
  }

  /// The lines that Upgrade's look prints of a binary of /opt/vigil or /root and a database of /var/lib, once it ended
  /// well.
  func schemaLook(binary: String, database: String = "vigil") throws -> [Substring]? {
    let ran = try attempt(
      "Upgrade", "same schema",
      [
        onThisMachine("/opt/vigil/bin/vigil.new;"): onThisMachine("\(binary);"),
        onThisMachine("/var/lib/vigil/vigil.db;"): onThisMachine("/var/lib/\(database)/vigil.db;"),
      ])
    return ran.end == .exited(0) ? ran.text.split(separator: "\n") : nil
  }

  /// Refuses a binary that has not the schema of a database.
  private func requireSameSchema(binary: String, database: String = "vigil") throws {
    try hold(
      try schemaLook(binary: binary, database: database), ["same schema"],
      "the look at \(binary) and \(database)")
  }

  /// Refuses a file that was not there as the command before last flushed the disk's.
  private func requireFlushed(_ path: String) throws {
    let flushed = try run("cat synced").text
    try hold(flushed.contains(path + "\n"), true, "that \(path) was flushed")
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

  /// The lines of the look that "A log without its database" goes by: of the last file that is not empty since vigil was
  /// started, and nil where there is none.
  func keptLook() throws -> [Substring]? {
    let text = try run(
      """
      for look in root/vigil-look-*; do
        [ ! -s "$look" ] || [[ "${look#root/vigil-look-}" < "$(cat started)" ]] || last=$look
      done
      [ -z "$last" ] || cat "$last"
      """
    ).text
    return text.isEmpty ? nil : text.split(separator: "\n")
  }

  /// The way of "A log without its database" that what the look kept in /root leads to, and what lies in /var/lib/vigil.
  func wayBack() throws -> WayBack {
    guard let printed = try keptLook() else {
      throw HarnessError(description: "no look is kept since vigil was started")
    }
    // the three, by their names or by the one that a test moved the first to; the others are of blobs/
    let lines = printed.filter {
      $0.contains(/\/(?:vigil\.db|vigil\.db-shm|vigil\.db-wal|lost\.db)(?: \(deleted\))?$/)
    }
    try hold(lines.count, 3, "the files that the look kept")
    // what lies at a name of the three and is none that the look printed was put there
    let isAlone = try ["vigil.db", "vigil.db-shm", "vigil.db-wal", "vigil.db-journal"].allSatisfy {
      name in
      let isPrinted = lines.contains { $0.hasSuffix(" \(state.path)/\(name)") }
      return try isPrinted || run("test -e var/lib/vigil/\(name)").end != .exited(0)
    }
    let isEmptied = lines.contains { $0.hasPrefix("0 ") && $0.hasSuffix(".db") }
    let isAnyLost = isEmptied || lines.contains { $0.hasSuffix(" (deleted)") }
    let isAnyMoved = !lines.allSatisfy { $0.contains(" \(state.path)/vigil.db") }
    if isAnyMoved, isAlone, !isAnyLost { return .movingBack }
    let file = lines.first { $0.hasSuffix(" \(state.path)/vigil.db") }
    return file?.hasPrefix("0 ") == false ? .theFileAlone : .restore
  }

  /// The page's renaming of a log, and of a journal, where one lies in /var/lib/vigil.
  func renameTheLogs() throws {
    let command =
      "runuser -u vigil -- mv /var/lib/vigil/vigil.db-wal /var/lib/vigil/lost-wal-$(date -u +%Y%m%dT%H%M%S)"
    try hold(
      try words(of: "RUNBOOK.md").contains("(`\(command)`)"), true, "the page's `\(command)`")
    for log in ["-wal", "-journal"]
    where try run("test -e var/lib/vigil/vigil.db\(log)").end == .exited(0) {
      let given = command.replacing("-wal", with: log)
      try hold(try run(onThisMachine(given)).end, .exited(0), given)
    }
  }

  /// The sums of the files in `folder`, and of those that were moved beside it, by the names that they have once the logs
  /// are renamed.
  func lostFiles(in folder: URL) throws -> [String] {
    try run(
      "find '\(folder.path)' var/lib -maxdepth 1 -type f -printf '%f ' -exec sha256sum {} \\;"
    ).text
      .split(separator: "\n").map { line in
        line.split(separator: " ").prefix(2).joined(separator: " ")
          .replacing(/^(?:vigil\.db|lost)-(wal|journal)\S*\s/) { "lost-\($0.output.1) " }
      }.sorted()
  }

  /// Restore from the look at the folder that was made ready, or at `folder` of /var/lib, to the last look, which has to
  /// print what the first one did. `binary` is what goes back in place of an upgrade's copy's, by its path, and nil where
  /// the installed one stays; `inBetween` is done before the folder has its name.
  func putInPlace(_ folder: String? = nil, binary: String?, inBetween: () throws -> Void = {})
    throws
  {
    let folder = try folder ?? made("ready").lastPathComponent
    let name = ["vigil-ready-<time>": folder]
    let looked = try give("Restore", "integrity_check", name)
    try hold(looked.hasPrefix("ok\n1\n"), true, "the look at the copy, \(looked)")
    if let binary {
      try give(
        "The way back", "vigil-replaced",
        [onThisMachine("/root/vigil-copy-<time>/vigil"): onThisMachine(binary)])
    }
    try requireSameSchema(binary: "/opt/vigil/bin/vigil", database: folder)
    try inBetween()
    try hold(try give("Restore", "sync && mv", name), "", "the last rename")
    try give("The way back", "reset-failed")
    try requireTheWholeDatabaseOpen()
    let last = try give("Restore", "integrity_check", ["vigil-ready-<time>": "vigil"])
    try hold(last, looked, "the last look")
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
    try requireSameSchema(binary: "/opt/vigil/bin/vigil.new")
    if afterAKill {
      try kill()
    } else {
      try stop()
    }
    let before = try run("opt/vigil/bin/vigil version").text
    let said = try give("Upgrade", "copy=")
    if startsInBetween { try run("systemctl start vigil") }
    try hold(said, "copied: \(try made("copy").path) with \(before)", "the copy")
    try requireFlushed("\(try made("copy").path)/vigil.tar")
    try give("2b. In its place", "mv -T")
    try give("Upgrade", "systemctl restart")
    try hold(try installed(), "# the new one\n", "the binary after an upgrade")
    try hold(try run("cat serves").text, "new\n", "the vigil that runs after an upgrade")
  }

  /// The old binary on the present database.
  func goBack() throws {
    let copy = try made("copy").lastPathComponent
    try requireSameSchema(binary: "/root/\(copy)/vigil")
    try stop()
    // an upgrade's flush had a file of this name too
    try run("rm synced")
    try give("The way back", "vigil-replaced")
    try requireFlushed("\(machine.path)/opt/vigil/bin/vigil.new")
    let kept = try run("ls opt/vigil/bin/vigil-replaced-\(Self.hour)*")
    try hold(kept.end, .exited(0), "the replaced binary under a time in UTC, \(kept.text)")
    try hold(try installed(), "# the old one\n", "the binary after the way back")
    try give("The way back", "reset-failed")
  }

  /// The names in /var/lib and /root, by which a command that was refused is seen to have done nothing.
  func folders() throws -> String { try run("ls var/lib root").text }
}

/// Runs `body` with a box on which vigil runs and has a project, and stops what runs there at the end.
private func withBox(
  isStrict: Bool = false, _ body: (Box, _ key: String) async throws -> Void
) async throws {
  try await withFolder { folder in
    // /tmp may be a link, and what vigil has open is named by its real path
    var box = try Box(at: folder.resolvingSymlinksInPath())
    box.isStrict = isStrict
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
/// runs on. One after another, as the last test asks what the others gave. Stand-ins take the place of `systemctl`,
/// `runuser`, `sync` and the owners of `install`: none has a systemd, a root or a user `vigil` of its own.
@Suite(
  .serialized,
  .enabled(if: isLinux, "the box is Linux: the commands read /proc and take GNU's options"))
private struct RunbookCommandsTests {
  @Test func anUpgradeAndItsWayBackKeepEveryRow() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.upgrade()
      try await box.store(3, key: key)
      try box.goBack()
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

  /// An upgrade that changes the schema starts on a new database, on which the old binary would start too: the look says
  /// so before both, and the folder that was put aside goes back with the copy's binary.
  @Test func aWayBackOverAChangedSchemaIsTheFolderThatWasPutAside() async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.run("cp -p new opt/vigil/bin/vigil.new")
      try box.run(
        """
        echo 'DROP INDEX findings_open;
        CREATE INDEX findings_open ON findings(project_id) WHERE state IS NOT NULL;' > changes
        """)
      #expect(try box.schemaLook(binary: "/opt/vigil/bin/vigil.new")?.last == "another schema")
      try box.stop()
      try box.give("Upgrade", "copy=")
      try box.give("Restore", "aside=")
      let aside = try box.made("aside").lastPathComponent
      // after a loss of power the upgrade begins again, where systemd made an empty folder
      try box.run("mkdir -m 0750 var/lib/vigil")
      let before = try box.folders()
      let again = try box.attempt("Upgrade", "copy=")
      #expect(again.end == .exited(1))
      #expect(again.text == "nothing to copy\n")
      #expect(try box.folders() == before)
      try box.give("2b. In its place", "mv -T")
      try box.run("env $(cat settings) opt/vigil/bin/vigil init")
      try box.give("Upgrade", "systemctl restart")
      try await box.store(3, key: try box.createProject())

      let copy = try box.made("copy").lastPathComponent
      #expect(try box.schemaLook(binary: "/root/\(copy)/vigil")?.last == "another schema")
      let first = try pageCommand("vigil-replaced")
      #expect(
        first.prose.hasPrefix("Where this upgrade put a folder aside, nothing below is done:"),
        "\(first.prose)")
      try box.stop()
      try box.give("Restore", "aside=")
      try box.putInPlace(aside, binary: "/root/\(copy)/vigil")
      #expect(try box.installed() == "# the old one\n")
      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.batches(in: try box.made("aside")) == 3)
    }
  }

  /// What was not compared is neither the same nor another, and what differs is printed: an index that somebody made by
  /// hand is told by it from a schema that a binary cannot use. White space of another length, or a line's end
  /// in its place, makes none.
  @Test(arguments: [
    ("sqlite3 var/lib/vigil/vigil.db 'PRAGMA user_version = 2'", ["< 2", "> 1"]),
    (
      "sqlite3 var/lib/vigil/vigil.db 'DROP INDEX findings_fixed'",
      ["> CREATE INDEX \"findings_fixed\""]
    ),
    (
      "sqlite3 var/lib/vigil/vigil.db 'CREATE INDEX by_hand ON lines(at)'",
      ["< CREATE INDEX by_hand ON lines(at)"]
    ),
    (
      "sqlite3 var/lib/vigil/vigil.db 'ALTER TABLE lines ADD COLUMN by_hand TEXT'",
      ["< CREATE TABLE \"lines\"", "> CREATE TABLE \"lines\""]
    ),
    (
      """
      cd var/lib/vigil && one=$(sqlite3 vigil.db "SELECT sql FROM sqlite_schema WHERE name = 'findings_fixed'") &&
        sqlite3 vigil.db "DROP INDEX findings_fixed; $(echo "$one" | sed 's/ ON /  ON\\n\\n /')"
      """, []
    ),
    ("rm opt/vigil/bin/vigil", nil),
    ("printf '#!/bin/sh\nexit 2\n' > bin/diff; chmod +x bin/diff", nil),
    ("systemctl stop vigil; rm var/lib/vigil/vigil.db", nil),
  ])
  func aLookTellsAnotherSchemaFromAFailure(_ change: String, _ differing: [String]?) async throws {
    // a shell that ends at a command that fails does not end at the difference
    try await withBox(isStrict: true) { box, _ in
      #expect(try box.schemaLook(binary: "/opt/vigil/bin/vigil") == ["same schema"])
      let changed = try box.run(change)
      #expect(changed.end == .exited(0), "\(changed.text)")
      let said = try box.schemaLook(binary: "/opt/vigil/bin/vigil")
      let answer = differing.map { $0.isEmpty ? "same schema" : "another schema" }
      #expect(said?.last.map(String.init) == answer)
      for line in differing ?? [] {
        let isPrinted = said?.contains { $0.hasPrefix(line) }
        #expect(isPrinted == true, "\(line) is not in \(said ?? [])")
      }
    }
  }

  enum Copy: CaseIterable {
    case ofAnUpgrade, ofAnUpgradeAfterAKill, backup, madeElsewhere, madeElsewhereAndNoBlobs
  }

  /// An older copy takes the place of a database that has more, whichever copy it is, and the one that had more goes back.
  @Test(arguments: Copy.allCases)
  func aRestoreRunsOnTheCopyAndPutsEveryRowAside(_ copy: Copy) async throws {
    let isOfAnUpgrade = copy == .ofAnUpgrade || copy == .ofAnUpgradeAfterAKill
    // each command is given in both kinds of a shell
    let isStrict = [.ofAnUpgrade, .backup, .madeElsewhere].contains(copy)
    try await withBox(isStrict: isStrict) { box, key in
      try await box.store(2, key: key)
      try box.run("mkdir var/lib/vigil/blobs/kept; echo body > var/lib/vigil/blobs/kept/one")
      var file = ""
      var binary: String?
      if isOfAnUpgrade {
        try box.upgrade(afterAKill: copy == .ofAnUpgradeAfterAKill)
        binary = "/root/\(try box.made("copy").lastPathComponent)/vigil"
      } else {
        let made = try box.give("Backup", "VACUUM INTO")
        let backup = try box.made("backup")
        let flushed = try box.run("cat synced").text
        #expect(flushed.contains("\(backup.path)/blobs.tar.gz\n"), "\(flushed)")
        #expect(made == "backed up: \(backup.path) with vigil old\n")
        let left = try FileManager.default.contentsOfDirectory(atPath: box.state.path)
          .filter { $0.hasPrefix("backup-") }
        #expect(left == [])
        file = "\(backup.lastPathComponent)/vigil.db"
        if copy == .backup {
          binary = "/root/\(backup.lastPathComponent)/vigil"
        } else {
          // an operator's own job may name it anything, and keeps no binary
          file = "nightly/a day's.sqlite"
          try box.run("mkdir root/nightly && mv \(backup.path)/vigil.db \"root/\(file)\"")
        }
      }
      try await box.store(3, key: key)

      let listed = try box.give("Restore", "ls -ld")
      #expect(listed.contains("\(box.state.path)/vigil.db\n"), "\(listed)")
      try box.stop()
      #expect(try box.give("Restore", "aside=") == "put aside: \(try box.made("aside").path)\n")
      let aside = try box.made("aside")
      let ready =
        isOfAnUpgrade
        ? try box.give("Restore", "vigil.tar")
        : try box.give(
          "Restore", "file=", ["<the database's file>": file])
      let made = try box.made("ready").path
      #expect(ready == "ready: \(made)\n")
      let synced = try box.run("cat synced").text
      #expect(synced.contains("\(made)/vigil.db\n"), "\(synced)")
      switch copy {
      case .backup:
        let backup = try box.made("backup").lastPathComponent
        try box.give(
          "Restore", "archive=", ["<the archive of blobs/>": "\(backup)/blobs.tar.gz"])
      case .madeElsewhere: try box.give("Restore", "cp -aT")
      case .ofAnUpgrade, .ofAnUpgradeAfterAKill, .madeElsewhereAndNoBlobs: break
      }
      try box.putInPlace(binary: binary)

      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.batches(in: aside) == 5)
      let hasBodies = FileManager.default.fileExists(
        atPath: box.state.appending(path: "blobs/kept/one").path)
      #expect(hasBodies == (copy != .madeElsewhereAndNoBlobs))
      let modes = try box.run("stat -c %a var/lib/vigil var/lib/vigil/vigil.db var/lib/vigil/blobs")
        .text
      #expect(modes == "750\n640\n750\n")
      #expect(try box.installed() == "# the old one\n")
      try await box.store(1, key: key)
      #expect(try box.batches(in: box.state) == 3)

      // the folder that was put aside goes back by the same steps, with its name for that of the one made ready
      guard copy == .ofAnUpgrade else { return }
      let replaced = try FileManager.default.contentsOfDirectory(
        atPath: box.machine.appending(path: "opt/vigil/bin").path
      ).filter { $0.hasPrefix("vigil-replaced-") }
      let ranOnIt = try #require(replaced.first, "none was kept")
      try box.stop()
      try box.give("Restore", "aside=")
      let second = try box.made("aside")
      // a restore that was given up here leaves no folder to put aside
      let again = try box.attempt("Restore", "aside=")
      #expect(again.end == .exited(1))
      #expect(again.text.contains("cannot stat"), "\(again.text)")
      try box.putInPlace(aside.lastPathComponent, binary: "/opt/vigil/bin/\(ranOnIt)")
      #expect(try box.installed() == "# the new one\n")
      #expect(try box.batches(in: box.state) == 5)
      #expect(try box.batches(in: second) == 3)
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
      let copy = try box.made("copy").lastPathComponent
      try box.putInPlace(binary: "/root/\(copy)/vigil", inBetween: expectARefusedStart)
      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.installed() == "# the old one\n")
      let rename = try pageCommand("--no-copy /var/lib/vigil-ready")
      #expect(
        rename.prose.contains("goes back by The way back's `ln` command"),
        "the page gives the copy its name before its binary is in place: \(rename.prose)")

      // a folder that holds anything is neither replaced nor taken for the copy's, and is put aside by the same steps
      try box.give("Restore", "vigil.tar")
      let refused = try box.attempt("Restore", "sync && mv")
      #expect(refused.end == .exited(1))
      #expect(refused.text.contains("Directory not empty"), "\(refused.text)")
      try await box.store(1, key: key)
      try box.stop()
      try box.give("Restore", "aside=")
      try box.putInPlace(binary: nil)
      #expect(try box.batches(in: box.state) == 2)
      #expect(try box.batches(in: try box.made("aside")) == 3)
    }
  }

  /// What is no whole file of root's own is not made ready: root's shell would open what a link names, and a file with its
  /// log beside it lacks the last writes.
  @Test(arguments: [
    "ln -s ../secret root/given",
    "cp secret outside; ln -s .. root/up; ln -s up/outside root/given",
    "mkdir var/lib/theirs; cp secret var/lib/theirs/given; ln -s ../var/lib/theirs root/theirs",
    "cp secret root/given; echo x > root/given-wal",
    "cp secret root/given; echo x > root/given-journal",
    ":",
  ])
  func whatIsNoWholeFileOfRootsOwnIsNotMadeReady(_ making: String) async throws {
    try await withBox { box, _ in
      try box.run("echo text > secret; \(making)")
      let before = try box.folders()
      let name = making.contains("theirs") ? "theirs/given" : "given"
      for given in [name, "../secret"] {
        let refused = try box.attempt("Restore", "file=", ["<the database's file>": given])
        #expect(refused.end == .exited(1), "\(given): \(refused.text)")
        #expect(try box.folders() == before, "\(given)")
      }
    }
  }

  @Test func anArchiveThatIsALinkOrHoldsNoBlobsIsNotTaken() async throws {
    try await withBox { box, _ in
      try box.run(
        """
        mkdir -p var/lib/vigil-ready-1 theirs/blobs; echo body > theirs/blobs/one; printf 1 > time-ready
        tar -C theirs -czf theirs.tar.gz blobs; ln -s ../theirs.tar.gz root/a; tar -czf root/other theirs
        """)
      for given in ["a", "../theirs.tar.gz", "other"] {
        let refused = try box.attempt("Restore", "archive=", ["<the archive of blobs/>": given])
        #expect(refused.end != .exited(0), "\(given): \(refused.text)")
        #expect(try box.run("ls var/lib/vigil-ready-1").text == "", "\(given)")
      }
      try box.run("mv theirs.tar.gz 'root/a day'")
      let filled = try box.give("Restore", "archive=", ["<the archive of blobs/>": "a day"])
      #expect(filled == "filled\n")
      #expect(try box.run("ls var/lib/vigil-ready-1/blobs").text == "one\n")
    }
  }

  /// A backup whose archive could not be written is none.
  @Test func aBackupWithoutItsArchiveIsNotSaidToBeMade() async throws {
    try await withBox { box, _ in
      // the archive's program fails as it does where the disk is full
      try box.run("printf '#!/bin/sh\nexit 2\n' > bin/tar; chmod +x bin/tar")
      let ran = try box.attempt("Backup", "VACUUM INTO")
      #expect(ran.end == .exited(1))
      #expect(!ran.text.contains("backed up"), "\(ran.text)")
      // a file that changed as it was read is no fault
      try box.run("printf '#!/bin/sh\necho archive; exit 1\n' > bin/tar")
      #expect(try box.give("Backup", "VACUUM INTO").contains("backed up: "))
      // the shell ends with tar's own 1 where the archive's file cannot be made: here its name, as soon as the binary is
      // copied, is a link into a folder that is not there
      try box.run(
        """
        printf '#!/bin/sh\n/usr/bin/cp "$@" && ln -s /nowhere/archive "${3%%/*}/blobs.tar.gz"\n' > bin/cp
        chmod +x bin/cp
        """)
      let unmade = try box.attempt("Backup", "VACUUM INTO")
      #expect(unmade.text.contains("blobs.tar.gz: No such file"), "\(unmade.text)")
      #expect(unmade.end == .exited(1))
      #expect(!unmade.text.contains("backed up"), "\(unmade.text)")
    }
  }

  /// A log with no database beside it, or an emptied one, has the last writes of a file that was moved or lost: Restore
  /// puts nothing aside until it is renamed, and then keeps it.
  @Test(arguments: ["mv vigil.db ../lost", "truncate -s 0 vigil.db"], ["-wal", "-journal"])
  func aLogWithoutItsDatabaseIsNotPutAside(_ loss: String, _ log: String) async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      try box.kill()
      try box.run("cd var/lib/vigil && \(loss)")
      if log == "-journal" { try box.run("cd var/lib/vigil && mv vigil.db-wal vigil.db-journal") }
      let listed = try box.attempt("Restore", "ls -ld").text
      #expect(listed.contains("\(box.state.path)/vigil.db\(log)\n"), "\(listed)")
      let before = try box.folders()
      let refused = try box.attempt("Restore", "aside=")
      #expect(refused.end == .exited(1))
      #expect(refused.text == "held by \(box.state.path)/vigil.db\(log)\n")
      #expect(try box.folders() == before)
      try box.renameTheLogs()
      try box.give("Restore", "aside=")
      #expect(try box.run("test -s \(try box.made("aside").path)/lost\(log)-*").end == .exited(0))
    }
  }

  /// A look given earlier tells nothing of a vigil that was started since, nor of a program that is no unit's.
  @Test(arguments: [false, true])
  func nothingIsCopiedOrPutAsideWhileAProcessHasTheDatabaseOpen(_ isStrict: Bool) async throws {
    try await withBox(isStrict: isStrict) { box, key in
      try await box.store(2, key: key)
      func expectNothingDone(_ opener: String) throws {
        let before = try box.folders()
        for (section, part) in [("Upgrade", "copy="), ("Restore", "aside=")] {
          let ran = try box.attempt(section, part)
          #expect(ran.end == .exited(1), "\(opener), \(section): \(ran.text)")
          #expect(ran.text.contains(/^held by \/proc\/\d+\/fd\/\d+\n/), "\(opener): \(ran.text)")
        }
        #expect(try box.folders() == before, "\(opener)")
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

  /// A Ctrl-C ends the look for such a process before it has said anything, which is no word that there is none.
  @Test func nothingIsCopiedOrPutAsideWhereTheLookForAProcessWasEnded() async throws {
    try await withBox { box, _ in
      try box.stop()
      try box.run("printf '#!/bin/sh\nkill $PPID\n' > bin/find")
      let before = try box.folders()
      for (section, part) in [("Upgrade", "copy="), ("Restore", "aside=")] {
        let ran = try box.attempt(section, part)
        #expect(ran.end != .exited(0), "\(section): \(ran.text)")
        #expect(try box.folders() == before, "\(section)")
      }
    }
  }

  /// A connection that breaks before a command's answer leaves its reader with no word that it was done, and the folder
  /// that it renamed holds the only database.
  @Test(arguments: [
    "a vigil-copy-, vigil-ready- or vigil-backup-<time> that it began is deleted, and it is given again",
    "A vigil-aside-<time> is never deleted for this, as it is the database itself",
    "where the vigil-ready-<time> is gone, it was done",
  ])
  func thePageNamesWhatIsDeletedOnceACommandGaveNoAnswer(_ rule: String) throws {
    #expect(try words(of: "RUNBOOK.md").contains(rule))
  }

  /// The look at a schema compares no JSON: the page finds a change of it by the words that server/SPEC.md has its commit say.
  @Test(arguments: [
    ("RUNBOOK.md", "`git log --grep='former JSON is not read' <commit>...<commit>`"),
    // git's --grep reads a message line by line
    ("server/SPEC.md", "its commit says, on one line, `former JSON is not read`"),
  ])
  func aChangeOfStoredJSONIsFoundByItsCommitsWords(_ document: String, _ said: String) throws {
    #expect(try words(of: document).contains(said))
  }

  /// A folder that an earlier upgrade put aside is an ordinary thing to find, and tells nothing of a database that was moved
  /// since: a restore that takes it for the reason goes on with fewer rows.
  @Test(arguments: [
    "On a box where vigil ran, no vigil.db means, but where this upgrade or restore put it aside, that it was moved",
    "where the one that this step began is there and /var/lib/vigil is not, Restore's step 3 was done",
  ])
  func anOlderFolderPutAsideExplainsNoMissingDatabase(_ rule: String) throws {
    #expect(try words(of: "RUNBOOK.md").contains(rule))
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

  /// What becomes of a running vigil's database: a line of the shell, given in its folder, and what the look then prints
  /// in place of a name.
  struct Loss: CustomTestStringConvertible {
    let testDescription: String
    let line: String
    let printed: String
    let way: WayBack
    /// The line that puts every file that was moved back where it was.
    var movingBack = ":"
    /// The batches that vigil stores after the look, beside the 4 before it, which stand in the log until vigil stops.
    var storedAfter = 0
    /// Whether vigil was started anew before that and has stored nothing since: its log is then of 0 bytes.
    var isJustStarted = false
    /// Whether the look is given once more after the stop, which prints nothing.
    var isLookedAgain = false
    /// Whether vigil had a file of blobs/ open that was deleted since.
    var hasADeletedBlob = false
  }

  /// "A log without its database" by what the look printed: each way back is done as the page
  /// says and has the batches that it says; what no way names is kept byte for byte. `theThreeWaysStandInTheirOrder` holds
  /// the page to what `wayBack` reads of a look.
  @Test(arguments: [
    Loss(
      testDescription: "deleted", line: "rm vigil.db", printed: "vigil.db (deleted)", way: .restore),
    Loss(
      testDescription: "emptied", line: "truncate -s 0 vigil.db", printed: "0 ", way: .restore),
    Loss(
      testDescription: "moved", line: "mv vigil.db ../lost.db", printed: "/lost.db",
      way: .movingBack, movingBack: "mv ../lost.db vigil.db", storedAfter: 1),
    Loss(
      testDescription: "moved with its log", line: "mv vigil.db* ..", printed: "/lib/vigil.db",
      way: .movingBack, movingBack: "mv ../vigil.db* .", storedAfter: 1),
    Loss(
      testDescription: "moved with its log, and put back alone",
      line: "mv vigil.db* ..; mv ../vigil.db .", printed: "/lib/vigil.db-wal", way: .movingBack,
      movingBack: "mv ../vigil.db-* .", storedAfter: 1, isLookedAgain: true),
    Loss(
      testDescription: "moved with its log of 0 bytes", line: "mv vigil.db* ..",
      printed: "/lib/vigil.db", way: .movingBack, movingBack: "mv ../vigil.db* .",
      isJustStarted: true),
    Loss(
      testDescription: "moved with its log while a file of blobs was read",
      line: "mv vigil.db* ..; rm blobs/read", printed: "/lib/vigil.db", way: .movingBack,
      movingBack: "mv ../vigil.db* .", hasADeletedBlob: true),
    // what is wrong here the look does not print
    Loss(
      testDescription: "moved, and another in its place",
      line: "mv vigil.db ../lost.db; cp ../lost.db vigil.db", printed: "/lost.db", way: .restore),
    Loss(
      testDescription: "moved, and its log deleted", line: "mv vigil.db ../lost.db; rm vigil.db-*",
      printed: "/lost.db", way: .restore),
    Loss(
      testDescription: "replaced", line: "cp vigil.db new.db; mv new.db vigil.db",
      printed: "vigil.db (deleted)", way: .restore),
    Loss(
      testDescription: "replaced by a backup",
      line: "sqlite3 -init /dev/null vigil.db 'VACUUM INTO \"new.db\"'; mv new.db vigil.db",
      printed: "vigil.db (deleted)", way: .restore, storedAfter: 3),
    Loss(
      testDescription: "log deleted", line: "rm vigil.db-wal", printed: "vigil.db-wal (deleted)",
      way: .theFileAlone, storedAfter: 1),
    Loss(
      testDescription: "log replaced", line: "echo x > new; mv new vigil.db-wal",
      printed: "vigil.db-wal (deleted)", way: .theFileAlone, storedAfter: 1),
    Loss(
      testDescription: "log deleted, and a journal in its place",
      line: "rm vigil.db-wal; echo x > vigil.db-journal", printed: "vigil.db-wal (deleted)",
      way: .theFileAlone, storedAfter: 1),
  ])
  func aLostDatabaseComesBackByWhatTheLookPrinted(_ loss: Loss) async throws {
    try await withBox { box, key in
      if loss.hasADeletedBlob {
        try box.run(
          "echo body > var/lib/vigil/blobs/read; realpath var/lib/vigil/blobs/read > reading")
        try box.run("systemctl restart vigil")
      }
      try await box.store(2, key: key)
      try box.give("Backup", "VACUUM INTO")
      try await box.store(2, key: key)
      if loss.isJustStarted { try box.run("systemctl restart vigil") }
      try box.requireTheWholeDatabaseOpen()
      let isEmpty = try box.run("test -s var/lib/vigil/vigil.db-wal").end != .exited(0)
      #expect(isEmpty == loss.isJustStarted)
      try box.run("cd var/lib/vigil && \(loss.line)")
      let looked = try box.look()
      let isTold = looked.contains { $0.contains(loss.printed) }
      #expect(isTold, "\(looked)")
      let isBlobTold = looked.contains { $0.hasSuffix("/blobs/read (deleted)") }
      #expect(isBlobTold == loss.hasADeletedBlob, "\(looked)")
      #expect(looked.count == (loss.hasADeletedBlob ? 4 : 3))
      #expect(try box.wayBack() == loss.way, "\(looked)")
      try await box.store(loss.storedAfter, key: key)
      try box.give("A stop", "systemctl stop")
      if loss.isLookedAgain {
        let again = try box.attempt("A stop", "find -L /proc").text
        #expect(again.contains("/proc/0/fd"), "\(again)")
        #expect(try box.wayBack() == loss.way)
      }

      switch loss.way {
      case .movingBack: try box.run("cd var/lib/vigil && \(loss.movingBack)")
      case .theFileAlone: try box.renameTheLogs()
      case .restore:
        let atTheStop = try box.lostFiles(in: box.state)
        try box.renameTheLogs()
        // where the file was moved nothing may be left for it to name
        _ = try box.attempt("Restore", "ls -ld")
        try box.give("Restore", "aside=")
        let backup = try box.made("backup").lastPathComponent
        try box.give("Restore", "file=", ["<the database's file>": "\(backup)/vigil.db"])
        try box.putInPlace(binary: nil)
        #expect(try box.batches(in: box.state) == 2)
        #expect(!atTheStop.isEmpty)
        #expect(try box.lostFiles(in: try box.made("aside")) == atTheStop)
        return
      }
      #expect(try box.batches(in: box.state) == 4 + loss.storedAfter)
      let sound = try box.give("Restore", "integrity_check", ["vigil-ready-<time>": "vigil"])
      #expect(sound.hasPrefix("ok\n"), "\(sound)")
      try box.give("The way back", "reset-failed")
      try box.requireTheWholeDatabaseOpen()
    }
  }

  /// A look of a vigil that ran before says nothing of the one that runs now, nor of none.
  @Test func aLookFromBeforeTheStartOfVigilIsNoneOfItsOwn() async throws {
    try await withBox { box, _ in
      try box.requireTheWholeDatabaseOpen()
      #expect(try box.keptLook() != nil)
      try box.run("systemctl restart vigil")
      #expect(try box.keptLook() == nil)
      let page = try words(of: "RUNBOOK.md")
      #expect(
        page.contains(
          "that is not empty since the vigil that was stopped here was started (`systemctl show "
            + "--property=ExecMainStartTimestamp --timestamp=utc vigil` prints when, in UTC as those names are); where no "
            + "vigil ran there is none, and an older one says nothing"))
    }
  }

  /// A log that is emptied under the running vigil has a hole where its first frames were, and a stop writes that into the
  /// file as zeros, as vigil does by itself once its log has grown. The look before a stop shows nothing of it.
  @Test(arguments: [false, true])
  func aCopyOfTheFileMadeAtOnceIsWholeWhereTheLogWasEmptied(_ runsOn: Bool) async throws {
    try await withBox { box, key in
      try await box.store(2, key: key)
      // the end of vigil writes the log into the file
      try box.run("systemctl restart vigil")
      // the file breaks at a page of the lost log that is not written again, and no batch writes a token's, or reads it, as
      // it does a project's
      let made = try box.run("env $(cat settings) opt/vigil/bin/vigil token create claude")
      #expect(made.end == .exited(0), "\(made.text)")
      try await box.store(1, key: key)
      try box.run("truncate -s 0 var/lib/vigil/vigil.db-wal")
      try await box.store(1, key: key)
      try box.requireTheWholeDatabaseOpen()

      let command =
        "runuser -u vigil -- cat /var/lib/vigil/vigil.db > /root/vigil-emptied-log-$(date -u +%Y%m%dT%H%M%S).db"
      #expect(try words(of: "RUNBOOK.md").contains("`\(command)` is given at once"))
      #expect(try box.run(box.onThisMachine(command)).end == .exited(0))
      let copy = try box.run("cd root && echo vigil-emptied-log-*.db").text
      try box.give(
        "Restore", "file=",
        ["<the database's file>": copy.trimmingCharacters(in: .whitespacesAndNewlines)])
      let ofTheCopy = try box.give("Restore", "integrity_check")
      #expect(ofTheCopy.hasPrefix("ok\n1\n"), "\(ofTheCopy)")
      #expect(try box.batches(in: try box.made("ready")) == 2)

      if runsOn {
        // SQLite writes a log of 1,000 pages into the file, some 200 batches; looked at after each, as vigil fails on a file
        // that it broke
        var isBroken = false
        for _ in 0..<500 where !isBroken {
          try await box.store(1, key: key)
          let look =
            "cat var/lib/vigil/vigil.db > later.db; sqlite3 -init /dev/null later.db 'PRAGMA integrity_check'"
          isBroken = try box.run(look).text.split(separator: "\n").first != "ok"
        }
        #expect(isBroken)
        return
      }
      try box.give("A stop", "systemctl stop")
      let ofTheFile = try box.attempt(
        "Restore", "integrity_check", ["vigil-ready-<time>": "vigil"]
      ).text
      #expect(ofTheFile.split(separator: "\n").first != "ok", "\(ofTheFile)")
    }
  }

  /// The words by which the page decides, and by which `wayBack` does.
  @Test func theThreeWaysStandInTheirOrder() throws {
    let page = try words(of: "RUNBOOK.md")
    var rest = page[...]
    for part in [
      "The first that fits is taken: 1. Files were only moved: none of the three is printed as `(deleted)`, vigil.db is not of 0 bytes, and nothing was put in their place",
      "Every one that was moved goes back where it was, all of them together",
      "2. The look printed /var/lib/vigil/vigil.db, not `(deleted)` and not of 0 bytes",
      "3. All else: whatever lies at the path and whatever was moved is kept as it is, unopened",
      "Where it says that this is no copy to go back to, or where the copy or the backup has a later batch, the third is done",
    ] {
      let found = try #require(
        rest.range(of: part), "not there, or before what goes before it: \(part)")
      rest = rest[found.upperBound...]
    }
  }

  /// Without the look before it, `sqlite3` would delete the log beside an emptied file at the first statement. Each command
  /// of RUNBOOK.md that is given SQL, or has its own, is run on a whole database and then on that one.
  @Test func everyCommandThatOpensTheDatabaseKeepsALostOnesLog() async throws {
    try await withBox { box, _ in
      let commands = try runbookCommands().map(\.text).filter { $0.contains("sqlite3 ") }
      #expect(commands.count == 5)
      let given = commands.map { command in
        "echo 'SELECT count(*) FROM projects;' | { "
          + box.onThisMachine(command).replacing("vigil-ready-<time>", with: "vigil")
          .replacing("vigil.new", with: "vigil") + "\n}"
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

  /// vigil's user may make a link of any path in a folder that it writes, /tmp too, or put a program there: root names the
  /// folder itself or one beside it, and what reads or writes in one runs as that user, `sqlite3` with no file of settings
  /// and to read alone. Root's shell opens what lies in root's own folders alone, and a file that the reader names once it
  /// was seen to lie there and to be no link.
  @Test func rootOpensNothingInAFolderOfVigilsUser() throws {
    var opening: [String] = []
    var givenByName = 0
    for one in try pageCommands() {
      // the words of root's own commands, without what is quoted for a shell of vigil's user; a name in <> may hold a
      // quote
      let ofRoot = one.text.replacing(/<[a-z][^<>]*>/, with: "GIVEN").replacing(
        /'[^']*'/, with: "''"
      )
      .replacing("\\\n", with: " ")
      for command in ofRoot.split(separator: /&&|\|\||[;\n{}]|\$\(|<\(/).map(String.init) {
        let words = command.split(whereSeparator: \.isWhitespace)
        let isNamed = words.contains { word in
          ["/var/lib/", "$ready", "$aside", "$database"].contains { word.contains($0) }
        }
        let program = words.first { !$0.contains("=") }.map(String.init) ?? "="
        let mayName = ["=", "runuser", "mv", "install", "echo", "test", "ls", "find"]
        if isNamed, !mayName.contains(program) { opening.append(command) }
      }
      for redirect in ofRoot.matches(of: /(?:^|[^<>&])[<>]\s*"?([^\s"&);]+)/) {
        let target = redirect.output.1
        // `<(` names no file: what it runs was looked at above. What `>(` runs was not
        if redirect.output.0.hasSuffix("<" + target), target.hasPrefix("(") { continue }
        let ofRootsOwn = ["/root/", "$copy/", "$backup/", "$made/"]
        if target == "/dev/null" || ofRootsOwn.contains(where: { target.hasPrefix($0) }) {
          continue
        }
        givenByName += 1
        let name = target.dropFirst()
        let isHeld = ofRoot.contains(
          "\(name)=\"/root/GIVEN\"; test \"$(realpath -e \"$\(name)\")\" = \"$\(name)\" &&")
        if !target.hasPrefix("$") || !isHeld { opening.append("\(redirect.output.0)") }
      }
    }
    #expect(opening == [])
    #expect(givenByName == 2)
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
