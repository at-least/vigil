#if os(Linux)
  import Foundation
  import Testing
  import VigilHarness

  // deploy/vigil-database, which copies the database on the box and puts a copy back, run as the file stands. Linux alone, as
  // it reads /proc and takes GNU's options.

  /// A machine for the script: the database's folder is the server's, and `operator` in it holds root's home, the binary,
  /// the settings file, and stand-ins for the programs that only root may give or that reach the machine's own vigil.
  private struct Box {
    let state: URL
    private var own: URL { state.appending(path: "operator") }
    var root: URL { own.appending(path: "root") }
    var binary: URL { own.appending(path: "vigil") }
    var file: URL { state.appending(path: "vigil.db") }
    private var programs: [String: String] {
      let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
      // whoever gives a command may have kept a home of their own
      return ["PATH": "\(own.path)/bin:\(path)", "HOME": "/nonexistent"]
    }

    /// The programs are written by the shell and not by this process, whose descriptor a program that another test starts
    /// meanwhile may hold, and Linux starts no file that is open for writing.
    init(at state: URL) throws {
      self.state = state
      let built = checkout.appending(path: "server/.build/debug/vigil").path
      try command(["bash", "-c", Self.making, "bash", own.path, built, "\(state.path)/vigil.db"])
    }

    private static let making = #"""
      set -euo pipefail
      mkdir "$1" "$1/root" "$1/bin"
      echo "DATABASE_PATH=$3" > "$1/settings"
      cp "$2" "$1/vigil"
      cat > "$1/bin/systemctl" << 'EOF'
      #!/bin/bash
      # main holds the number of the unit's process, and asked what was asked of the unit
      box=$(realpath "$(dirname "$0")/..")
      main=$(cat "$box/main" 2> /dev/null || echo 0)
      # one that ended is none, and its number may be another process's by now
      grep -qaF "$(dirname "$box")" "/proc/$main/environ" 2> /dev/null || main=0
      [ "$1" = show ] || echo "$*" >> "$box/asked"
      if [ "$1" = "$(cat "$box/failing" 2> /dev/null)" ]; then echo "systemctl: $1 failed" >&2; exit 1; fi
      case "$*" in
        'show --property=MainPID --value vigil.service') echo "$main" ;;
        'show --property=ActiveState --value vigil.service')
          if [ -e "$box/activating" ]; then echo activating; elif [ "$main" = 0 ]; then echo inactive; else echo active; fi
          ;;
        'reset-failed vigil.service') echo "Unit vigil.service not loaded." >&2; exit 1 ;;
        'show --property=User --value vigil.service') echo vigil ;;
        'show --property=EnvironmentFiles --value vigil.service') echo "$box/settings (ignore_errors=no)" ;;
        'show --property=ExecStart --value vigil.service')
          echo "{ path=$box/vigil ; argv[]=$box/vigil serve ; ignore_errors=no ; pid=0 }"
          ;;
        'stop vigil.service')
          rm -f "$box/activating"
          touch "$box/stopping"
          # for 20 s at most, so that a test whose command is not refused ends
          for _ in {1..1000}; do [ ! -e "$box/waiting" ] || sleep 0.02; done
          if [ "$main" != 0 ]; then
            kill "$main"
            tail --pid="$main" -s 0.05 -f /dev/null
          fi
          echo 0 > "$box/main"
          # a program that opens the database while vigil ends
          if [ -e "$box/opening" ]; then
            sleep infinity 3< "$(dirname "$box")/vigil.db" > /dev/null 2>&1 < /dev/null &
            echo $! > "$box/opening"
          fi
          ;;
        'start vigil.service')
          [ "$main" = 0 ] || exit 0
          cd /
          mapfile -t settings < "$box/settings"
          # or the line of the start before is read
          rm -f "$box/journal"
          env -i "${settings[@]}" "$box/vigil" serve > "$box/journal" 2>&1 < /dev/null &
          echo $! > "$box/main"
          until grep -qs 'serve: listening' "$box/journal"; do
            kill -0 $! || { cat "$box/journal" >&2; exit 1; }
            sleep 0.02
          done
          if [ "$(cat "$box/failing" 2> /dev/null)" = staying ]; then
            kill -9 $!
            tail --pid=$! -s 0.05 -f /dev/null
          fi
          ;;
        *) echo "systemctl: this stand-in knows no $*" >&2; exit 1 ;;
      esac
      "$box/bin/interrupt" "systemctl $1" $PPID
      EOF
      cat > "$1/bin/interrupt" << 'EOF'
      #!/bin/bash
      # sends the script, $2, the signal that signal says, once the program $1 has done its work
      read -r signal at < <(cat "$(dirname "$0")/../signal" 2> /dev/null) || exit 0
      [ "$at" != "$1" ] || kill -s "$signal" "$2"
      EOF
      cat > "$1/bin/systemd-run" << 'EOF'
      #!/bin/bash
      [[ "$1 $2 $3 $4 $5" = '--pipe --wait --quiet -p EnvironmentFile='* ]] ||
        { echo "systemd-run: this stand-in knows no $*" >&2; exit 1; }
      mapfile -t settings < "${5#EnvironmentFile=}"
      exec env -i "${settings[@]}" "${@:6}"
      EOF
      cat > "$1/bin/runuser" << 'EOF'
      #!/bin/bash
      [ "$1 $2 $3" = '-u vigil --' ] || { echo "runuser: this stand-in knows no $*" >&2; exit 1; }
      exec "${@:4}"
      EOF
      cat > "$1/bin/install" << 'EOF'
      #!/bin/bash
      [ "$1 $2 $3 $4" = '-o root -g root' ] || { echo "install: this stand-in knows no $*" >&2; exit 1; }
      if [ "$(cat "$(dirname "$0")/../failing" 2> /dev/null)" = install ]; then
        head -c 20 "$7" > "$8"
        echo "install: error writing '$8': No space left on device" >&2
        exit 1
      fi
      exec /usr/bin/install "${@:5}"
      EOF
      cat > "$1/bin/rmdir" << 'EOF'
      #!/bin/bash
      if [ "$(cat "$(dirname "$0")/../failing" 2> /dev/null)" = rmdir ]; then echo 'rmdir: failed' >&2; exit 1; fi
      exec /usr/bin/rmdir "$@"
      EOF
      cat > "$1/bin/mv" << 'EOF'
      #!/bin/bash
      # told apart by what is moved, or by whether several files go into a folder
      if [ "$1" = -T ]; then what="mv ${2##*/}"; else what="mv $2"; fi
      if [ "$(cat "$(dirname "$0")/../failing" 2> /dev/null)" = "$what" ]; then
        # the move of several breaks after the first
        [ "$2" != -t ] || /usr/bin/mv -t "$3" "$5"
        echo 'mv: failed' >&2
        exit 1
      fi
      /usr/bin/mv "$@" || exit
      "$(dirname "$0")/interrupt" "$what" $PPID
      EOF
      cat > "$1/bin/tar" << 'EOF'
      #!/bin/bash
      /usr/bin/tar "$@" || exit
      "$(dirname "$0")/interrupt" tar $PPID
      EOF
      cat > "$1/bin/sync" << 'EOF'
      #!/bin/bash
      # nothing is written to the disk: only a loss of power would show it, and a debug binary is large
      # or vigil ends meanwhile
      if [ -e "$(dirname "$0")/../ending" ]; then "$(dirname "$0")/systemctl" stop vigil.service; fi
      "$(dirname "$0")/interrupt" sync $PPID
      EOF
      cat > "$1/bin/sqlite3" << 'EOF'
      #!/bin/bash
      case "$(cat "$(dirname "$0")/../failing" 2> /dev/null) $*" in
        'no sqlite3 '*) echo 'runuser: failed to execute sqlite3: No such file or directory' >&2; exit 127 ;;
        'sqlite3 '*) echo 'Error: disk I/O error' >&2; exit 1 ;;
        waiting*VACUUM*) touch "$(dirname "$0")/../stopping"; exec sleep 20 ;;
        'the log'*journal_mode*) echo wal; exit ;;
      esac
      PATH=${PATH#*:} exec sqlite3 "$@"
      EOF
      cat > "$1/bin/getent" << 'EOF'
      #!/bin/bash
      [ "$*" = 'passwd 0' ] || { echo "getent: this stand-in knows no $*" >&2; exit 1; }
      echo "root:x:0:0:root:$(realpath "$(dirname "$0")/../root"):/bin/bash"
      EOF
      chmod +x "$1"/bin/* "$1/vigil"
      """#

    /// Has the server be the unit's: its process, and the settings that it was started with, at the address it took.
    func setUnit(_ server: Server) throws {
      try command([
        "bash", "-c",
        #"""
        set -euo pipefail
        echo "$2" > "$1/main"
        tr '\0' '\n' < "/proc/$2/environ" | grep -E '^(DATABASE_PATH|BLOB_DIR|PUBLIC_URL|CLOCK_FILE)=' > "$1/settings"
        echo "LISTEN_ADDR=$3" >> "$1/settings"
        """#, "bash", own.path, "\(try server.processID)",
        server.url.absoluteString.replacing("http://", with: ""),
      ])
    }

    /// Gives a command of the script, whose last line is always the next step, whatever became of it.
    func give(_ words: String...) throws -> (end: ChildEnd, text: String, next: String) {
      try give(words)
    }

    /// Gives a command that has to end well.
    @discardableResult
    func done(_ words: String...) throws -> (text: String, next: String) {
      let ran = try give(words)
      guard ran.end == .exited(0) else {
        throw HarnessError(description: "\(words) was refused: \(ran.text)")
      }
      return (ran.text, ran.next)
    }

    func give(_ words: [String]) throws -> (end: ChildEnd, text: String, next: String) {
      let script = checkout.appending(path: "deploy/vigil-database").path
      let ran = try outcome([script] + words, environment: programs)
      guard let last = ran.text.split(separator: "\n").last, last.hasPrefix("next: ") else {
        throw HarnessError(description: "\(words) ended without its next step: \(ran.text)")
      }
      return (ran.end, ran.text, String(last.dropFirst("next: ".count)))
    }

    /// Runs a line of the shell with this box's programs.
    @discardableResult
    func run(_ line: String) throws -> (end: ChildEnd, text: String) {
      try outcome(["bash", "-c", line], in: state, environment: programs)
    }

    /// Installs another binary, which serves as the built one does, by a new name and a rename as the runbook does.
    func installNewer() throws {
      try run("cp operator/vigil new; echo 'a newer one' >> new; mv new operator/vigil")
    }

    func installOneThatDoesNotStart() throws {
      try run("printf '#!/bin/sh\\nexit 1\\n' > new; chmod 755 new; mv new operator/vigil")
    }

    /// Whether the binary at `path` is the one that this box began with.
    func isTheBuiltBinary(_ path: String) throws -> Bool {
      try run("cmp -s '\(path)' '\(checkout.path)/server/.build/debug/vigil'").end == .exited(0)
    }

    /// Ends the unit's vigil so that its log is left.
    func killVigil() throws {
      try run("kill -9 $(cat operator/main); tail --pid=$(cat operator/main) -s 0.05 -f /dev/null")
    }

    /// Writes over every page of a database but the first.
    func damage(_ file: URL) throws {
      try command([
        "dd", "if=/dev/zero", "of=\(file.path)", "bs=4096", "seek=1", "count=20", "conv=notrunc",
      ])
    }

    /// `text` in one of the files that the stand-ins read, or no such file.
    func set(_ name: String, _ text: String?) throws {
      let file = own.appending(path: name)
      if let text {
        try Data(text.utf8).write(to: file)
      } else {
        try FileManager.default.removeItem(at: file)
      }
    }

    /// What was asked of the unit, but for its properties.
    func asked() -> [String] {
      let text = (try? String(contentsOf: own.appending(path: "asked"), encoding: .utf8)) ?? ""
      return text.split(separator: "\n").map(String.init)
    }

    /// The folders of root's home, with what each holds.
    func kept() throws -> [String: [String]] {
      let files = FileManager.default
      var kept: [String: [String]] = [:]
      for name in try files.contentsOfDirectory(atPath: root.path)
      where name.hasPrefix("vigil-copy-") {
        kept[name] = try files.contentsOfDirectory(atPath: root.appending(path: name).path).sorted()
      }
      return kept
    }

    /// The names in the database's folder that begin with `prefix`.
    func names(_ prefix: String) throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: state.path)
        .filter { $0.hasPrefix(prefix) }.sorted()
    }

    /// Ends every process that names this box's folder in its words or its environment.
    func endAll() throws {
      let own = try command([
        "bash", "-c",
        "grep -lsaF -- \"$1\" /proc/[0-9]*/{cmdline,environ} | cut -d/ -f3 | sort -un", "bash",
        state.path,
      ])
      for each in own.split(separator: "\n").compactMap({ Int32($0) }) { kill(each, SIGKILL) }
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

  /// Runs `body` with a server that is the unit's of a box, and ends every process that is left of the box.
  private func withBox(_ body: (Server, Box, _ key: String) async throws -> Void) async throws {
    try await withServer { server in
      let box = try Box(at: server.folder)
      try box.setUnit(server)
      let key = try await createProject(server, "shop")
      do {
        try await body(server, box, key)
        try box.endAll()
      } catch {
        try box.endAll()
        // of every vigil of the box, whoever started it
        let failures = try box.run("grep -rhsa '\"level\":\"error\"' . | tail -n 5").text
        throw HarnessError(description: "\(error)\nThe journals' errors: \(failures)")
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

  /// The folder that a command said it made.
  private func folder(saidIn text: String) throws -> String {
    let match = try #require(
      text.firstMatch(of: /(?:copied|put away): (\/[^\s,]+)/), "\(text)")
    return String(match.1)
  }

  /// The commands of the script that a last line names, in its order.
  private func commands(of next: String) -> [[String]] {
    next.matches(of: /vigil-database ([a-z-]+)(?: (\/\S+))?/).map {
      [String($0.1)] + ($0.2.map { [String($0)] } ?? [])
    }
  }

  /// The folder of a copy or of a replaced database that holds the most batches.
  private func newestCopy(of box: Box) throws -> String {
    let folders =
      try box.kept().keys.map { box.root.appending(path: $0) }
      + box.names("replaced-").map { box.state.appending(path: $0) }
    let held = folders.map { folder in
      // a damaged one tells none
      (folder.path, (try? batches(in: folder.appending(path: "vigil.db"))) ?? -1)
    }
    return try #require(held.max { $0.1 < $1.1 }).0
  }

  /// Does what a last line names, as its reader would: its first command, and then what the last line of that names, or what
  /// comes after a command of the shell; a copy that is asked for is the newest. Answers how many batches vigil then runs on.
  private func follow(_ next: String, box: Box) throws -> Int {
    let named =
      /vigil-database (?<command>[a-z-]+)(?: (?<copy><[^>]+>|\/\S+))?|systemctl start vigil\.service|(?:install|runuser) -.*?(?=, then: )/
    var next = next
    var given: [String] = []
    while let first = next.firstMatch(of: named) {
      given.append(String(first.0))
      guard given.count < 8 else {
        throw HarnessError(description: "the last lines lead round: \(given)")
      }
      if let command = first.command {
        var words = [String(command)]
        if let copy = first.copy {
          words.append(copy.hasPrefix("<") ? try newestCopy(of: box) : String(copy))
        }
        next = try box.give(words).next
      } else {
        let ran = try box.run(String(first.0))
        guard ran.end == .exited(0) else {
          throw HarnessError(description: "\(given) ended with \(ran.end): \(ran.text)")
        }
        next = String(next[first.range.upperBound...])
      }
    }
    let main = try box.run("systemctl show --property=MainPID --value vigil.service").text
    guard main != "0\n" else {
      throw HarnessError(description: "vigil does not run after \(given), which end with: \(next)")
    }
    return try batches(in: box.file)
  }

  // MARK: - The next step

  enum State: CaseIterable {
    case running, stopped, upgradeFailed, anotherBinaryInstalled
    case fileMissing, fileEmptied, fileDamaged
    case putAwayCutOff, putAwayCutOffAndNewDatabase, anotherProgramHasItOpen
    case nothingPutBack, putBackMistyped, startFailed, putBackGivenAgain, anotherCopyPutBack
    case fileAtThePath, aboutToStart
    case sqliteFails
  }

  /// From each state, what the last line names, followed to its end, has vigil run on the database that has the most rows.
  @Test(arguments: State.allCases)
  func theLastLineLeadsToTheDatabaseWithTheMostRows(_ state: State) async throws {
    try await withBox { server, box, key in
      try await send(2, to: server, key: key)
      let older = try folder(saidIn: try box.done("copy").text)
      try await send(3, to: server, key: key)
      let last: (end: ChildEnd, text: String, next: String)
      switch state {
      case .running: last = try box.give("copy")
      case .stopped: last = try box.give("stop")
      case .upgradeFailed:
        try box.done("stop")
        try box.done("copy")
        try box.installOneThatDoesNotStart()
        #expect(try box.run("systemctl start vigil.service").end == .exited(1))
        last = try box.give("put-away")
      case .anotherBinaryInstalled:
        try box.installNewer()
        last = try box.give("stop")
      case .fileMissing, .fileEmptied, .fileDamaged:
        try box.done("copy")
        try box.done("stop")
        switch state {
        case .fileMissing: try box.run("rm vigil.db*; echo 'the last writes' > vigil.db-wal")
        case .fileEmptied:
          try box.run("truncate -s 0 vigil.db; echo 'the last writes' > vigil.db-wal")
        default: try box.damage(box.file)
        }
        last = try box.give("copy")
      case .putAwayCutOff, .putAwayCutOffAndNewDatabase:
        try box.set("failing", "mv -t")
        let cut = try box.give("put-away")
        try box.set("failing", "")
        if state == .putAwayCutOff {
          last = cut
        } else {
          try box.run("rm -f vigil.db*; set -a; . operator/settings; operator/vigil init")
          try box.run("systemctl start vigil.service")
          last = try box.give("put-away")
          #expect(last.end == .exited(1), "\(last.text)")
        }
      case .anotherProgramHasItOpen:
        try box.set("opening", "")
        last = try box.give("put-away")
        try box.run("kill $(cat operator/opening); rm operator/opening")
      case .nothingPutBack: last = try box.give("put-away")
      case .putBackMistyped:
        try box.done("put-away")
        last = try box.give("put-back", older + "x")
      case .startFailed, .putBackGivenAgain:
        let newest = try folder(saidIn: try box.done("copy").text)
        try box.done("put-away")
        if state == .startFailed {
          try box.set("failing", "start")
          last = try box.give("put-back", newest)
          try box.set("failing", "")
        } else {
          try box.done("put-back", newest)
          last = try box.give("put-back", newest)
        }
      case .anotherCopyPutBack:
        try box.done("put-away")
        try box.done("put-back", older)
        last = try box.give("put-back", try newestCopy(of: box))
      case .fileAtThePath:
        let newest = try folder(saidIn: try box.done("copy").text)
        last = try box.give("put-back", newest)
      case .aboutToStart:
        try box.done("put-away")
        try box.set("activating", "")
        last = try box.give("put-back", try newestCopy(of: box))
      case .sqliteFails:
        try box.set("failing", "sqlite3")
        last = try box.give("copy")
        try box.set("failing", "")
      }
      #expect(try follow(last.next, box: box) == 5, "\(last.text)")
    }
  }

  /// A command, and the step of it that ends as the signal comes.
  enum Step: String, CaseIterable {
    case copyWritten = "copy sync"
    case stopped = "stop systemctl stop"
    case stoppedToPutAway = "put-away systemctl stop"
    case binaryKept = "put-away mv vigil-stopped.new"
    case moved = "put-away mv -t"
    case named = "put-away mv putting-away"
    case binaryInstalled = "put-back mv vigil.put-back"
    case filesUnpacked = "put-back tar"
    case placed = "put-back mv -T"
    case started = "put-back systemctl start"

    /// What is said of the machine then: what is done, and what may be.
    var state: String {
      switch self {
      case .copyWritten, .binaryKept: "nothing was changed"
      case .stopped, .stoppedToPutAway: "vigil was told to stop"
      case .moved: "or in"
      case .named: "/replaced-"
      case .binaryInstalled: "/vigil may be installed"
      case .filesUnpacked: "may be cut short until this ends well"
      case .placed: "vigil is stopped, and /"
      case .started: "vigil.db"
      }
    }
  }

  /// Ctrl-C, a closed terminal and a kill end no command without its last line, which leads on from what was done until then.
  @Test(arguments: Step.allCases, ["INT", "HUP", "TERM"])
  func anInterruptedCommandSaysWhatIsNext(_ step: Step, _ signal: String) async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      let words = step.rawValue.split(separator: " ", maxSplits: 1).map(String.init)
      var given = [words[0]]
      if words[0] == "put-back" {
        let kind = step == .filesUnpacked ? "backup" : "copy"
        given.append(try folder(saidIn: try box.done(kind).text))
        try box.done("put-away")
        // or the binary is not installed again
        try box.installNewer()
      }
      try box.set("signal", "\(signal) \(words[1])\n")
      let ran = try box.give(given)
      #expect(ran.end == .exited(1), "\(ran.text)")
      let said = try #require(
        ran.text.firstMatch(of: /vigil-database: (.*): this was interrupted/), "\(ran.text)"
      ).1
      #expect(said.contains(step.state), "\(said)")
      if step == .placed {
        // a second name in another folder would have two databases be one file
        #expect(try command(["stat", "-c", "%h", box.file.path]) == "1\n")
      }
      try box.set("signal", "")
      #expect(try follow(ran.next, box: box) == 5, "\(ran.text)")
    }
  }

  /// A copy that was killed has a `sqlite3` that runs on for as long as the database is large.
  @Test func aKilledCopyLeavesTheLockFree() async throws {
    try await withBox { server, box, key in
      try box.set("failing", "waiting")
      let script = checkout.appending(path: "deploy/vigil-database").path
      try box.run(
        """
        '\(script)' copy > first 2>&1 &
        until [ -e operator/stopping ]; do sleep 0.02; done
        kill -9 $!
        wait $!
        """)
      let next = try box.give("stop")
      #expect(next.end == .exited(0), "\(next.text)")
    }
  }

  /// Two at once would each look before the other's change. A killed one leaves the lock free, though what it started
  /// runs on.
  @Test func oneCommandRunsAtATime() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.set("waiting", "")
      let script = checkout.appending(path: "deploy/vigil-database").path
      let first = try box.run(
        """
        '\(script)' stop > first 2>&1 &
        until [ -e operator/stopping ]; do sleep 0.02; done
        echo $!
        """
      ).text.trimmingCharacters(in: .newlines)
      for words in [["copy"], ["backup"], ["stop"], ["put-away"], ["put-back", copy]] {
        let second = try box.give(words)
        #expect(second.end == .exited(1), "\(second.text)")
        #expect(second.text.contains("nothing was changed: another command of this script runs"))
        #expect(second.next.hasPrefix("once that one has said its last line"), "\(second.text)")
        #expect(second.next.hasSuffix(words.joined(separator: " ")), "\(second.text)")
      }
      try box.run("kill -9 \(first); tail --pid=\(first) -s 0.05 -f /dev/null")
      // the systemctl that it waited for is there still
      let after = try box.give("copy")
      #expect(after.end == .exited(0), "\(after.text)")
      try box.set("waiting", nil)
    }
  }

  // MARK: - Upgrade

  @Test func aCopyHoldsTheDatabaseAndItsBinary() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      let kept = try box.kept()
      #expect(kept == [URL(filePath: copy).lastPathComponent: ["vigil", "vigil.db"]])
      #expect(copy.contains("/vigil-copy-dev-"))
      #expect(try batches(in: URL(filePath: "\(copy)/vigil.db")) == 3)
      #expect(try box.names("copy-") == [])
      #expect(box.asked() == [])
      let modes = try command(["stat", "-c", "%a", copy, "\(copy)/vigil.db"])
      #expect(modes == "700\n600\n")
    }
  }

  /// The last line is of the machine as it is once the copy is made.
  @Test func aCopyDuringWhichVigilEndedSaysHowItStarts() async throws {
    try await withBox { server, box, key in
      try box.set("ending", "")
      let copied = try box.done("copy")
      #expect(copied.next.contains("systemctl start vigil.service"), "\(copied.text)")
    }
  }

  /// The new binary does not start, so the database never ran on it: what goes back with the database is the one that ran
  /// until the stop. The copy that is made after the stop lacks nothing.
  @Test func aFailedUpgradeKeepsTheBinaryOfItsDatabase() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      let stopped = try box.done("stop")
      #expect(commands(of: stopped.next) == [["copy"]])
      #expect(stopped.text.contains("its binary: \(box.binary.path)-stopped"), "\(stopped.text)")
      let copied = try box.done("copy")
      #expect(copied.next.contains("Install's step 2"), "\(copied.text)")
      let copy = try folder(saidIn: copied.text)
      #expect(try batches(in: URL(filePath: "\(copy)/vigil.db")) == 5)
      #expect(try box.isTheBuiltBinary("\(copy)/vigil"))
      try box.installOneThatDoesNotStart()
      #expect(try box.run("systemctl start vigil.service").end == .exited(1))

      let away = try folder(saidIn: try box.done("put-away").text)
      let name = URL(filePath: away).lastPathComponent
      #expect(try box.isTheBuiltBinary("\(box.binary.path)-\(name)"))
      try box.done("put-back", away)
      #expect(try box.isTheBuiltBinary(box.binary.path))
      #expect(try batches(in: box.file) == 5)
    }
  }

  /// The runbook's way back that loses nothing: the former binary on the same database.
  @Test func theRunbooksWayBackFromAFailedUpgradeKeepsEveryRow() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try box.done("stop")
      try box.installOneThatDoesNotStart()
      #expect(try box.run("systemctl start vigil.service").end == .exited(1))
      let runbook = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
      let lines = runbook.split(separator: "\n").filter {
        $0.hasPrefix("cp /opt/vigil/bin/vigil-stopped ")
      }
      let line = try #require(lines.first)
      let ran = try box.run(
        String(line).replacing("/opt/vigil/bin", with: "\(box.state.path)/operator"))
      #expect(ran.end == .exited(0), "\(line): \(ran.text)")
      #expect(try box.isTheBuiltBinary(box.binary.path))
      #expect(try batches(in: box.file) == 5)
    }
  }

  enum Unknown: CaseIterable {
    /// Killed, so that no `stop` said which binary ran.
    case killed
    /// The one that ran until the `stop` is known, and another wrote to the database since.
    case newerWroteSince
  }

  /// What nobody knows is said, and no binary is named as the database's.
  @Test(arguments: Unknown.allCases)
  func aBinaryThatIsNotKnownIsNotSaidToBeTheDatabases(_ unknown: Unknown) async throws {
    try await withBox { server, box, key in
      try await send(4, to: server, key: key)
      if unknown == .newerWroteSince {
        try box.done("stop")
        try box.installNewer()
        try box.run("systemctl start vigil.service")
      }
      try await send(1, to: server, key: key)
      try box.killVigil()
      let copied = try box.done("copy")
      #expect(copied.text.contains("nothing says which one ran on the database last"))
      let copy = try folder(saidIn: copied.text)
      #expect(copy.contains("/vigil-copy-binary-unknown-"))
      // the one that was installed may be it, and is overwritten by the next install
      #expect(try box.kept().values.first == ["vigil-installed", "vigil.db"])
      #expect(try box.run("cmp '\(copy)/vigil-installed' operator/vigil").end == .exited(0))
      #expect(try box.done("stop").text.contains("its binary: nothing says which one"))

      let put = try box.done("put-away")
      #expect(put.text.contains("nothing says which one ran on it"), "\(put.text)")
      let away = try folder(saidIn: put.text)
      #expect(away.contains("/replaced-binary-unknown-"))
      let installed = "vigil-\(URL(filePath: away).lastPathComponent)"
      #expect(try box.run("cmp operator/\(installed) operator/vigil").end == .exited(0))
      for each in [copy, away] {
        let back = try box.done("put-back", each)
        #expect(back.text.contains("the binary: left as it is"), "\(back.text)")
        #expect(try batches(in: box.file) == 5)
        try box.done("put-away")
      }
    }
  }

  /// Beside a file that is missing or empty, `sqlite3` would delete the log, which may hold the only rows there are.
  @Test(arguments: [false, true])
  func aCopyOfALostDatabaseKeepsItsLog(isEmptied: Bool) async throws {
    try await withFolder { folder in
      let box = try Box(at: folder)
      if isEmptied {
        try Data().write(to: box.file)
      }
      let log = folder.appending(path: "vigil.db-wal")
      try Data("the last writes".utf8).write(to: log)
      let ran = try box.give("copy")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(commands(of: ran.next).first == ["put-away"])
      #expect(try box.kept() == [:])
      #expect(try Data(contentsOf: log) == Data("the last writes".utf8))
    }
  }

  @Test func aCopyOfADamagedDatabaseSaysThatItIs() async throws {
    try await withFolder { folder in
      try await withServer(in: folder) { _ in }
      let box = try Box(at: folder)
      try box.damage(box.file)
      let ran = try box.give("copy")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("\(box.file.path) is damaged"), "\(ran.text)")
      #expect(try box.kept() == [:])
    }
  }

  @Test func aCopyWithoutAProjectIsNone() async throws {
    try await withFolder { folder in
      try await withServer(in: folder) { _ in }
      let box = try Box(at: folder)
      let ran = try box.give("copy")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("holds no project"), "\(ran.text)")
      #expect(try box.kept() == [:])
    }
  }

  /// A copy goes back with the binary that reads it, so there is none where the binary could not be read.
  @Test func aCopyIsThereOnceItsBinaryIs() async throws {
    try await withBox { server, box, key in
      try box.done("stop")
      // a program that starts and cannot be read
      try command(["chmod", "0111", box.binary.path + "-stopped"])
      let ran = try box.give("copy")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(try box.kept() == [:])
    }
  }

  /// The other was installed before vigil was stopped, or while it was: the database goes with the one that ran.
  @Test(arguments: ["copy", "stop", "put-away"])
  func aBinaryInstalledOverTheOneThatRunsIsNotTakenForIt(_ name: String) async throws {
    try await withBox { server, box, key in
      try box.installNewer()
      let ran = try box.done(name)
      let binary =
        switch name {
        case "copy": try folder(saidIn: ran.text) + "/vigil"
        case "stop": box.binary.path + "-stopped"
        default:
          box.binary.path + "-" + URL(filePath: try folder(saidIn: ran.text)).lastPathComponent
        }
      #expect(try box.isTheBuiltBinary(binary), "\(ran.text)")
      #expect(try !box.isTheBuiltBinary(box.binary.path))
    }
  }

  // MARK: - What stops vigil

  enum Path: CaseIterable {
    case missing, emptied
    /// Another whole database, put there while vigil runs on the one that was moved away.
    case another
    /// The same, and the log left where it was.
    case anotherBesideTheLog
    case logMissing, anotherLog

    /// The commands that lose vigil's file or its log, given in its folder.
    var commands: String {
      switch self {
      case .missing: "rm vigil.db"
      case .emptied: "truncate -s 0 vigil.db"
      case .another:
        "sqlite3 vigil.db \"VACUUM INTO 'other'\"; mkdir away; mv vigil.db* away; mv other vigil.db"
      case .anotherBesideTheLog: "sqlite3 vigil.db \"VACUUM INTO 'other'\"; mv other vigil.db"
      case .logMissing: "rm vigil.db-wal"
      case .anotherLog: "cp vigil.db-wal other; mv other vigil.db-wal"
      }
    }
  }

  /// Its end may lose the only whole database, and a copy of what is at the path would lack its last rows.
  @Test(arguments: ["copy", "backup", "stop", "put-away", "put-back"], Path.allCases)
  func noCommandStopsAVigilThatRunsOnAnotherFileOrLog(_ name: String, _ path: Path) async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      let kept = try box.kept()
      try box.run(path.commands)
      let there = try box.names("vigil.db")
      let ran = try box.give(name == "put-back" ? [name, copy] : [name])
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.next.hasPrefix("stop and restart nothing"), "\(ran.text)")
      #expect(ran.next.contains("\"A log without its database\""), "\(ran.text)")
      #expect(box.asked() == [])
      #expect(kill(try server.processID, 0) == 0)
      #expect(try box.kept() == kept)
      #expect(try box.names("vigil.db") == there)
    }
  }

  /// Restore's commands go on once that vigil was ended by hand, and an earlier copy goes back.
  @Test(arguments: Path.allCases)
  func aLostDatabaseThatIsGivenUpIsReplacedByAnEarlierCopy(_ path: Path) async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.run(path.commands)
      try box.run("systemctl stop vigil.service")
      try box.done("put-away")
      try box.done("put-back", copy)
      #expect(try batches(in: box.file) == 3)
    }
  }

  /// The log was moved under another name, and vigil opened a new one beside the database since.
  @Test func aVigilWithAnotherLogTooIsLeftAlone() async throws {
    try await withBox { server, box, key in
      let other = try box.run(
        """
        cp vigil.db-wal moved
        printf '%s\\n' 'exec 3< vigil.db 4< vigil.db-wal 5< moved' 'touch opened' 'while :; do sleep 1; done' > serve
        DATABASE_PATH="$PWD/vigil.db" bash serve > /dev/null 2>&1 < /dev/null &
        until [ -e opened ]; do sleep 0.02; done
        echo $!
        """
      ).text.trimmingCharacters(in: .newlines)
      let ran = try box.give("copy")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("vigil (\(other)) runs on another file"), "\(ran.text)")
    }
  }

  /// The settings were changed since vigil was started, so what is at their path says nothing of vigil's file.
  @Test(arguments: ["copy", "stop", "put-away"])
  func aVigilStartedOnAnotherPathIsLeftAlone(_ name: String) async throws {
    try await withBox { server, box, key in
      try box.run("sqlite3 vigil.db \"VACUUM INTO 'other.db'\"")
      try box.set("settings", "DATABASE_PATH=\(box.state.path)/other.db\n")
      let ran = try box.give(name)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("was not started on"), "\(ran.text)")
      #expect(box.asked() == [])
    }
  }

  /// A vigil that is not the unit's runs on after the stop, on what is then moved or replaced.
  @Test(arguments: ["stop", "put-away"])
  func aVigilThatIsNotTheUnitsIsNamed(_ name: String) async throws {
    try await withBox { server, box, key in
      try box.set("main", "0")
      let ran = try box.give(name)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("open: \(try server.processID) ("), "\(ran.text)")
      #expect(box.asked() == [])
    }
  }

  /// What comes after a stop is a start, which vigil refuses at a path without a database.
  @Test func aStopWithoutADatabaseIsRefused() async throws {
    try await withFolder { folder in
      let box = try Box(at: folder)
      let ran = try box.give("stop")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("is missing or empty"), "\(ran.text)")
    }
  }

  // MARK: - Restore

  enum RestoreFault: CaseIterable {
    /// The name mistyped, so that no such copy is there.
    case noSuchCopy
    /// The disk full at the binary, and the copy not named vigil.db.
    case binaryNotInstalled, copyNotPlaced
  }

  /// Whatever fails, nothing stands at the path, no part of a copy or of a binary is in use, and the same command, given
  /// again, ends well; what was replaced keeps every row.
  @Test(arguments: RestoreFault.allCases)
  func putBackIsGivenAgainAfterItsFailure(_ fault: RestoreFault) async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      try await send(5, to: server, key: key)
      let away = try folder(saidIn: try box.done("put-away").text)
      try box.installNewer()

      switch fault {
      case .noSuchCopy: break
      case .binaryNotInstalled: try box.set("failing", "install")
      case .copyNotPlaced: try box.set("failing", "mv -T")
      }
      let faulty = try box.give("put-back", fault == .noSuchCopy ? copy + "x" : copy)
      #expect(faulty.end == .exited(1), "\(faulty.text)")
      #expect(faulty.next.contains("vigil-database put-back"), "\(faulty.text)")
      #expect(
        faulty.text.contains(fault == .noSuchCopy ? "nothing was changed" : "vigil is stopped"))
      #expect(try box.names("vigil.db") + box.names("putting-back") == [])
      let isBack = try box.isTheBuiltBinary(box.binary.path)
      #expect(isBack == (fault == .copyNotPlaced))
      try box.set("failing", "")

      let back = try box.done("put-back", copy)
      #expect(back.next.contains("deploy check"))
      #expect(try box.isTheBuiltBinary(box.binary.path))
      // systemd starts no unit that failed some times within a minute
      #expect(box.asked().suffix(2) == ["reset-failed vigil.service", "start vigil.service"])
      #expect(try batches(in: box.file) == 3)
      #expect(try command(["stat", "-c", "%a", box.file.path]) == "640\n")
      #expect(try batches(in: URL(filePath: "\(away)/vigil.db")) == 8)
      try await send(1, to: server, key: key)
    }
  }

  /// systemd's own next start may succeed after the one that failed, and vigil stores rows on the copy then: no command that
  /// moves it is named, at the failure and at the same command given again.
  @Test func aStartThatFailsLeavesTheCopyWhereItIs() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try box.set("failing", "start")
      let failed = try box.give("put-back", copy)
      #expect(failed.end == .exited(1), "\(failed.text)")
      #expect(failed.text.contains("\(copy) is at \(box.file.path)"), "\(failed.text)")
      let again = try box.give("put-back", copy)
      #expect(again.end == .exited(1), "\(again.text)")
      try box.set("failing", "")
      try box.run("systemctl start vigil.service")
      try await send(2, to: server, key: key)
      let running = try box.give("put-back", copy)
      #expect(running.end == .exited(1), "\(running.text)")
      for each in [failed, again, running] {
        #expect(commands(of: each.next) == [], "\(each.text)")
      }
      #expect(try batches(in: box.file) == 5)
    }
  }

  /// vigil never ran on what was put back, and its binary is known all the same.
  @Test func aCopyThatDidNotStartIsPutAwayWithItsBinary() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try box.set("failing", "start")
      #expect(try box.give("put-back", copy).end == .exited(1))
      try box.set("failing", "")
      let away = try folder(saidIn: try box.done("put-away").text)
      #expect(!away.contains("unknown"), "\(away)")
    }
  }

  /// What fails between the placing of the file and the start moves nothing either.
  @Test func aFailureOnceTheCopyIsPlacedLeavesItThere() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try box.set("failing", "rmdir")
      let failed = try box.give("put-back", copy)
      #expect(failed.end == .exited(1), "\(failed.text)")
      #expect(failed.text.contains("\(copy) is at \(box.file.path)"), "\(failed.text)")
      #expect(commands(of: failed.next) == [])
      #expect(failed.next.contains("systemctl start vigil.service"))
      #expect(try batches(in: box.file) == 3)
    }
  }

  /// What was put back is said, and another copy goes there only once that is put away.
  @Test func putBackSaysWhichCopyIsThere() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      let away = try folder(saidIn: try box.done("put-away").text)
      try box.done("put-back", copy)
      let other = try box.give("put-back", away)
      #expect(other.end == .exited(1), "\(other.text)")
      #expect(other.text.contains("\(copy) was put back and is at"), "\(other.text)")
      #expect(commands(of: other.next) == [["put-away"], ["put-back", away]])
      let same = try box.give("put-back", copy)
      #expect(same.text.contains("\(copy) was put back, and vigil runs on it"), "\(same.text)")
      #expect(commands(of: same.next) == [])
    }
  }

  /// The database moved and its log not: the second try puts the log where the database is, and nothing goes back before.
  @Test func aPutAwayThatBrokeIsEndedByTheNext() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.killVigil()
      try box.set("failing", "mv -t")
      #expect(try box.give("put-away").end == .exited(1))
      try box.set("failing", "")
      #expect(try box.names("vigil.db").contains("vigil.db-wal"))
      try box.run("mv vigil.db-wal aside")
      let early = try box.give("put-back", copy)
      #expect(commands(of: early.next).first == ["put-away"], "\(early.text)")
      try box.run("mv aside vigil.db-wal")
      let away = try folder(saidIn: try box.done("put-away").text)
      #expect(try box.names("putting-away") == [])
      try box.done("put-back", away)
      #expect(try batches(in: box.file) == 5)
    }
  }

  /// The put-away that was cut off left the database aside, and a new one was made at the path: were the files of both
  /// moved into one folder, the log of one would lie beside the other.
  @Test func aPutAwayThatMeetsANewDatabaseMovesNothing() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try box.set("failing", "mv -t")
      #expect(try box.give("put-away").end == .exited(1))
      try box.set("failing", "")
      try box.run(
        "sqlite3 putting-away/vigil.db \"VACUUM INTO 'vigil.db'\"; echo log > vigil.db-wal")
      let before = try box.names("")
      let asked = box.asked()
      let ran = try box.give("put-away")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("putting-away holds another vigil.db than the one at"))
      #expect(try box.names("") == before)
      #expect(box.asked() == asked)
      #expect(try batches(in: box.state.appending(path: "putting-away/vigil.db")) == 5)
    }
  }

  /// Root runs the binary of what goes back.
  @Test func aFolderThatAnotherUserMadeIsNoCopy() async throws {
    try await withBox { server, box, key in
      try box.done("put-away")
      // root's, where the test is not root
      let others = try box.run(
        "[ $(id -u) = 0 ] || { echo /usr; exit; }; mkdir other; chown 65534 other; echo $PWD/other")
      let ran = try box.give("put-back", others.text.trimmingCharacters(in: .newlines))
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("is not root's"), "\(ran.text)")
    }
  }

  @Test func theFileOfACopyIsNotPutBackWithoutItsBinary() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      let ran = try box.give("put-back", "\(copy)/vigil.db")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(commands(of: ran.next) == [["put-back", copy]])
    }
  }

  /// The folder of the database is a link to one on another disk.
  @Test func aReplacedDatabaseBehindALinkGoesBackWithItsBinary() async throws {
    try await withBox { server, box, key in
      try box.done("stop")
      try box.run(
        "ln -s . link; sed -i 's|^DATABASE_PATH=.*|DATABASE_PATH='$PWD'/link/vigil.db|' operator/settings"
      )
      try box.run("systemctl start vigil.service")
      try box.done("put-away")
      let name = try #require(try box.names("replaced-").first)
      let back = try box.done("put-back", "\(box.state.path)/link/\(name)")
      #expect(back.text.contains("the binary: \(box.binary.path)-\(name)"), "\(back.text)")
    }
  }

  /// SQLite keeps the log beside the file that a link leads to: every command works there, and the link stays.
  @Test func aDatabaseBehindALinkIsCopiedAndPutBack() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try box.done("stop")
      try box.run("mkdir disk; mv vigil.db disk/other.db; ln -s disk/other.db vigil.db")
      try box.run("systemctl start vigil.service")
      try await send(1, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      #expect(try batches(in: URL(filePath: "\(copy)/vigil.db")) == 6)
      try box.done("stop")
      let put = try box.done("put-away")
      // init makes no database through a link
      #expect(put.next.contains("DATABASE_PATH=\(box.state.path)/disk/other.db in"), "\(put.text)")
      let away = try folder(saidIn: put.text)
      #expect(away.hasPrefix("\(box.state.path)/disk/replaced-"))
      try box.done("put-back", copy)
      try await send(1, to: server, key: key)
      try box.done("put-away")
      try box.done("put-back", away)
      #expect(try batches(in: box.state.appending(path: "disk/other.db")) == 6)
      #expect(try box.run("readlink vigil.db").text == "disk/other.db\n")
    }
  }

  /// The start ends well once vigil listens, and vigil ended after it.
  @Test func aVigilThatEndedAfterItsStartIsNotSaidToRun() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try box.set("failing", "staying")
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("vigil did not stay on it"), "\(ran.text)")
      #expect(commands(of: ran.next) == [])
    }
  }

  /// The disk may give a new file the number of the one that was put back and then deleted.
  @Test func aNewDatabaseIsNotTakenForTheOnePutBack() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try box.done("put-back", copy)
      try box.done("stop")
      // the disk gives the number of a file that is gone to a new one, so the marker is given the new one's
      try box.run(
        "rm vigil.db*; echo new > vigil.db; "
          + "sed -i \"1s/^[0-9:]*/$(stat -c %d:%i vigil.db)/\" operator/root/vigil-put-back")
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(commands(of: ran.next).first == ["put-away"])
    }
  }

  /// A file, a log or a journal at the path stays as it is, whichever kind of copy is given.
  @Test(arguments: ["vigil.db", "vigil.db-wal", "vigil.db-journal"], [false, true])
  func nothingIsPutOverAFileOrBesideALog(_ name: String, isReplaced: Bool) async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      let away = try folder(saidIn: try box.done("put-away").text)
      let there = box.state.appending(path: name)
      try Data("what is there".utf8).write(to: there)
      let ran = try box.give("put-back", isReplaced ? away : copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(commands(of: ran.next).first == ["put-away"])
      #expect(try Data(contentsOf: there) == Data("what is there".utf8))
      #expect(try box.names("vigil.db") == [name])
      #expect(try batches(in: URL(filePath: "\(away)/vigil.db")) == 0)
    }
  }

  /// One that came to the path after the look: no step of the script writes over it.
  @Test func aFileThatCameMeanwhileIsNotWrittenOver() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try box.installNewer()
      // the binary is installed after the look and before the copy is placed
      try box.run(
        "sed -i '2i echo meanwhile > \(box.file.path)' operator/bin/install")
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(try Data(contentsOf: box.file) == Data("meanwhile\n".utf8))
      #expect(box.asked() == ["stop vigil.service"])
    }
  }

  /// The way back to a replaced database: refused while the other is there, and with the binary that it ran on.
  @Test func aReplacedDatabaseGoesBackWithItsBinary() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      try box.done("stop")
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.installNewer()
      try box.run("systemctl start vigil.service")
      try await send(5, to: server, key: key)
      let away = try folder(saidIn: try box.done("put-away").text)
      try box.done("put-back", copy)
      #expect(try box.isTheBuiltBinary(box.binary.path))
      try await send(1, to: server, key: key)

      try box.run("rm operator/root/vigil-put-back")
      let early = try box.give("put-back", away)
      #expect(early.end == .exited(1), "\(early.text)")
      #expect(commands(of: early.next).first == ["put-away"])
      #expect(try batches(in: box.file) == 4)

      let second = try folder(saidIn: try box.done("put-away").text)
      try box.done("put-back", away)
      #expect(try !box.isTheBuiltBinary(box.binary.path))
      #expect(try batches(in: box.file) == 8)
      #expect(try batches(in: URL(filePath: "\(second)/vigil.db")) == 4)
      #expect(try box.names("replaced-") == [URL(filePath: second).lastPathComponent])
      try await send(1, to: server, key: key)
    }
  }

  enum ReplacedFault: CaseIterable { case damaged, binaryGone, logNotWritten }

  /// It is looked at as a copy is, and it does not go back on whatever binary is installed where its own is gone.
  @Test(arguments: ReplacedFault.allCases)
  func aReplacedDatabaseThatIsNotWholeIsNotPutBack(_ fault: ReplacedFault) async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let away = try folder(saidIn: try box.done("put-away").text)
      let words: String
      switch fault {
      case .damaged:
        try box.damage(URL(filePath: "\(away)/vigil.db"))
        words = "is no whole database"
      case .binaryGone:
        try box.run("rm operator/vigil-replaced-*")
        words = "vigil-\(URL(filePath: away).lastPathComponent) is gone"
      case .logNotWritten:
        try box.set("failing", "the log")
        words = "was not written into it"
      }
      let ran = try box.give("put-back", away)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains(words), "\(ran.text)")
      #expect(try box.names("vigil.db") == [])
    }
  }

  /// A `sqlite3` that fails, or is not there, says nothing of the file, and no damage is told from it.
  @Test(arguments: ["sqlite3", "no sqlite3"])
  func aSqliteThatFailsIsNoDamage(_ failing: String) async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      let kept = try box.kept()
      try box.set("failing", failing)
      let copied = try box.give("copy")
      try box.set("failing", "")
      let away = try folder(saidIn: try box.done("put-away").text)
      try box.set("failing", failing)
      for ran in [copied, try box.give("put-back", copy), try box.give("put-back", away)] {
        #expect(ran.end == .exited(1), "\(ran.text)")
        #expect(ran.text.contains("nothing was changed: sqlite3 gave no answer"), "\(ran.text)")
        #expect(ran.next.hasPrefix("mend what is said above"), "\(ran.text)")
      }
      #expect(try box.names("vigil.db") == [])
      #expect(try box.kept() == kept)
    }
  }

  /// A vigil that was killed left its last rows in the log, which goes away and comes back with the file.
  @Test func aReplacedDatabaseTakesItsLogBack() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try box.killVigil()
      #expect(try box.names("vigil.db").contains("vigil.db-wal"))
      let away = try folder(saidIn: try box.done("put-away").text)
      #expect(try box.names("vigil.db") == [])
      try box.done("put-back", away)
      #expect(try batches(in: box.file) == 5)
    }
  }

  /// Nothing was put away with it, as where nothing stood at the path, and put-back keeps the one that it replaces.
  @Test func theBinaryThatIsReplacedIsKept() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("stop")
      try box.run("rm vigil.db*")
      try box.installNewer()
      try box.run("cp operator/vigil newer")
      let away = try box.done("put-away")
      #expect(away.text.contains("nothing stands at"), "\(away.text)")
      try box.done("put-back", copy)
      #expect(try box.isTheBuiltBinary(box.binary.path))
      #expect(try box.run("cmp newer operator/vigil-replaced-*").end == .exited(0))
    }
  }

  @Test func aCopyMadeElsewhereLeavesTheBinaryAsItIs() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copy = box.root.appending(path: "elsewhere.db").path
      try box.run("sqlite3 vigil.db \"VACUUM INTO '\(copy)'\"")
      try box.done("put-away")
      try box.installNewer()
      // a log that stands beside it holds rows that one file lacks
      try Data("the last writes".utf8).write(to: URL(filePath: "\(copy)-wal"))
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(try box.names("vigil.db") == [])
      try FileManager.default.removeItem(atPath: "\(copy)-wal")

      let back = try box.done("put-back", copy)
      #expect(back.text.contains("the binary: left as it is"), "\(back.text)")
      #expect(try !box.isTheBuiltBinary(box.binary.path))
      #expect(try batches(in: box.file) == 3)
    }
  }

  @Test func aDamagedCopyIsNotPutBack() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try command(["truncate", "-s", "8192", "\(copy)/vigil.db"])
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("is no whole database"), "\(ran.text)")
      #expect(try box.names("vigil.db") == [])
    }
  }

  /// Between two starts of systemd's own no process runs, and the next one comes by itself.
  @Test func nothingIsPutBackWhileSystemdIsAboutToStartVigil() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try box.set("activating", "")
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(commands(of: ran.next).first == ["put-away"])
      #expect(try box.names("vigil.db") == [])
      try box.done("put-away")
      try box.done("put-back", copy)
    }
  }

  /// It would go on to write into the file that was moved.
  @Test func aDatabaseThatAnotherProgramHasOpenIsNotPutAway() async throws {
    try await withBox { server, box, key in
      let other = try command([
        "bash", "-c",
        "exec 9< \"$1\"; /usr/bin/sleep infinity < /dev/null > /dev/null 2>&1 & echo $!",
        "bash", box.file.path,
      ]).trimmingCharacters(in: .whitespacesAndNewlines)
      let ran = try box.give("put-away")
      kill(try #require(Int32(other)), SIGKILL)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("\(other) (/usr/bin/sleep infinity"), "\(ran.text)")
      #expect(box.asked() == [])
    }
  }

  /// The stop takes as long as vigil's last write, and another program may open the database meanwhile.
  @Test func aProgramThatOpenedTheDatabaseDuringTheStopIsNoticed() async throws {
    try await withBox { server, box, key in
      try box.set("opening", "")
      let ran = try box.give("put-away")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(
        ran.text.contains("vigil is stopped: these have \(box.file.path) open"), "\(ran.text)")
      #expect(try box.names("vigil.db") == ["vigil.db"])
    }
  }

  // MARK: - Backup

  @Test func aBackupGoesBackWithItsFiles() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let blob = box.state.appending(path: "blobs/a-body")
      try Data("a body".utf8).write(to: blob)
      let copied = try box.done("backup")
      let copy = try folder(saidIn: copied.text)
      #expect(try box.kept().values.first == ["blobs.tar.gz", "vigil", "vigil.db"])

      try box.done("put-away")
      try FileManager.default.removeItem(at: box.state.appending(path: "blobs"))
      try box.done("put-back", copy)
      #expect(try Data(contentsOf: blob) == Data("a body".utf8))
      #expect(try batches(in: box.file) == 3)
    }
  }

  // MARK: - The unit

  @Test(arguments: [
    ("DATABASE_PATH=vigil.db", "a path from the root"), ("PUBLIC_URL=http://x", "DATABASE_PATH of"),
  ])
  func settingsThatNameNoFileAreRefused(_ line: String, _ words: String) async throws {
    try await withFolder { folder in
      let box = try Box(at: folder)
      try box.set("settings", line + "\n")
      let ran = try box.give("put-away")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains(words), "\(ran.text)")
      #expect(box.asked() == [])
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
      let asking =
        "echo 'SELECT count(*) FROM projects;' | "
        + line.replacing("/var/lib/vigil", with: folder.path)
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
