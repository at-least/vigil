#if os(Linux)
  import Foundation
  import Testing
  import VigilHarness

  // deploy/vigil-database, which copies, puts back and saves the database on the box, run as the file stands. Linux alone, as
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
      # a binary of a version, which serves as the built one does
      printf '#!/bin/bash\nexec %q "$@"\n' "$2" > "$1/vigil"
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
          if [ "$main" != 0 ]; then
            kill "$main"
            tail --pid="$main" -s 0.05 -f /dev/null
          fi
          echo 0 > "$box/main"
          ;;
        'start vigil.service')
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
      cat > "$1/bin/ln" << 'EOF'
      #!/bin/bash
      if [ "$(cat "$(dirname "$0")/../failing" 2> /dev/null)" = ln ]; then echo 'ln: failed' >&2; exit 1; fi
      exec /usr/bin/ln "$@"
      EOF
      cat > "$1/bin/rmdir" << 'EOF'
      #!/bin/bash
      if [ "$(cat "$(dirname "$0")/../failing" 2> /dev/null)" = rmdir ]; then echo 'rmdir: failed' >&2; exit 1; fi
      exec /usr/bin/rmdir "$@"
      EOF
      cat > "$1/bin/mv" << 'EOF'
      #!/bin/bash
      # the move of several files, which breaks after the first
      if [ "$(cat "$(dirname "$0")/../failing" 2> /dev/null)" = mv ] && [ "$2" = -t ]; then
        /usr/bin/mv -t "$3" "$5"
        echo 'mv: failed' >&2
        exit 1
      fi
      exec /usr/bin/mv "$@"
      EOF
      cat > "$1/bin/sqlite3" << 'EOF'
      #!/bin/bash
      # the disk full as the log is written into the file
      if [ "$(cat "$(dirname "$0")/../failing" 2> /dev/null)" = sqlite3 ] && [[ $* = *journal_mode* ]]; then
        echo 'database or disk is full' >&2
        exit 1
      fi
      PATH=${PATH#*:} exec sqlite3 "$@"
      EOF
      cat > "$1/bin/getent" << 'EOF'
      #!/bin/bash
      [ "$*" = 'passwd 0' ] || { echo "getent: this stand-in knows no $*" >&2; exit 1; }
      echo "root:x:0:0:root:$(realpath "$(dirname "$0")/../root"):/bin/bash"
      EOF
      cat > "$1/bin/df" << 'EOF'
      #!/bin/bash
      if [ "$(cat "$(dirname "$0")/../failing" 2> /dev/null)" = df ]; then printf 'Avail\n4096\n'; exit; fi
      exec /usr/bin/df "$@"
      EOF
      cat > "$1/bin/sleep" << 'EOF'
      #!/bin/bash
      # the holder's, which loses the file whose name ends as missed says, as one that was gone before it was opened
      box=$(realpath "$(dirname "$0")/..")
      [ "$1" = infinity ] || exec /usr/bin/sleep "$@"
      missed=$(cat "$box/missed" 2> /dev/null || echo none)
      for fd in "/proc/$$/fd/"*; do
        n=${fd##*/}
        case $(readlink "$fd") in *"$missed" | *"$missed (deleted)") [ "$n" -lt 3 ] || exec {n}<&- ;; esac
      done
      [ ! -e "$box/dying" ] || { kill -9 "$(cat "$box/main")"; tail --pid="$(cat "$box/main")" -s 0.05 -f /dev/null; }
      held=("$box/root/vigil-held-"*)
      exec -a "vigil-database holds $(sed -n 's/^DATABASE_PATH=//p' "$box/settings") for ${held[-1]}" /usr/bin/sleep infinity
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

    private func give(_ words: [String]) throws -> (end: ChildEnd, text: String, next: String) {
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
      for name in try files.contentsOfDirectory(atPath: root.path) where name != "vigil-put-back" {
        kept[name] = try files.contentsOfDirectory(atPath: root.appending(path: name).path).sorted()
      }
      return kept
    }

    /// The names in the database's folder that begin with `prefix`.
    func names(_ prefix: String) throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: state.path)
        .filter { $0.hasPrefix(prefix) }.sorted()
    }

    /// The processes that say they hold this box's database.
    func holders() throws -> [Int32] {
      let found = try run(
        "grep -lsaF 'vigil-database holds \(file.path) for' /proc/[0-9]*/cmdline | cut -d/ -f3")
      // the shell that asks says it too, and is gone by now
      return found.text.split(separator: "\n").compactMap { Int32($0) }.filter { kill($0, 0) == 0 }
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

  /// Sends batches until `count` are answered 200, to a server whose file is lost: a connection of its that never read
  /// before asks for the file by its path as it opens the log, so what it is given is answered 500, and is sent again by an
  /// SDK.
  private func sendPastTheLoss(_ count: Int, to server: Server, key: String) async throws {
    var answered = 0
    for _ in 0..<(count * 100) where answered < count {
      let answer = try await sendRecords(server, key: key, try makeBatch(start: true))
      if answer.status == 200 { answered += 1 }
    }
    guard answered == count else {
      throw HarnessError(description: "\(answered) batches were answered 200, not \(count)")
    }
  }

  /// Sends batches until one is not answered, as when the server is stopped, and answers how many were with 200.
  private func sendUntilTheEnd(to server: Server, key: String) async -> Int {
    var answered = 0
    while let body = try? makeBatch(start: true),
      let answer = try? await sendRecords(server, key: key, body)
    {
      if answer.status == 200 { answered += 1 }
    }
    return answered
  }

  /// The folder that a command said it made.
  private func folder(saidIn text: String) throws -> String {
    let match = try #require(
      text.firstMatch(of: /(?:copied: |copied to |put away: )(\/[^\s,]+)/), "\(text)")
    return String(match.1)
  }

  /// The commands of the script that a last line names, in its order.
  private func commands(of next: String) -> [[String]] {
    next.matches(of: /vigil-database ([a-z-]+)(?: (\/\S+))?/).map {
      [String($0.1)] + ($0.2.map { [String($0)] } ?? [])
    }
  }

  // MARK: - Upgrade

  @Test func aCopyHoldsTheDatabaseAndItsBinary() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copied = try box.done("copy")
      let copy = try folder(saidIn: copied.text)
      let kept = try box.kept()
      #expect(kept == [URL(filePath: copy).lastPathComponent: ["vigil", "vigil.db"]])
      #expect(copy.contains("/vigil-copy-dev-"))
      #expect(try batches(in: URL(filePath: "\(copy)/vigil.db")) == 3)
      #expect(try box.names("copy-") == [])
      #expect(box.asked() == [])
      let modes = try command(["stat", "-c", "%a", copy, "\(copy)/vigil.db"])
      #expect(modes == "700\n600\n")

      #expect(commands(of: copied.next).first == ["stop"])
      let stopped = try box.done("stop")
      #expect(stopped.next.contains("Install's step 2"))
      #expect(box.asked() == ["stop vigil.service"])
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
      #expect(commands(of: ran.next) == [["hold"]])
      #expect(try box.kept() == [:])
      #expect(try Data(contentsOf: log) == Data("the last writes".utf8))
    }
  }

  @Test func aCopyOfADamagedDatabaseSaysThatItIs() async throws {
    try await withFolder { folder in
      try await withServer(in: folder) { _ in }
      let box = try Box(at: folder)
      // every page but the first
      try command([
        "dd", "if=/dev/zero", "of=\(box.file.path)", "bs=4096", "seek=1", "count=20",
        "conv=notrunc",
      ])
      let ran = try box.give("copy")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.next.contains("the file is damaged, and an earlier copy takes its place"))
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
    try await withFolder { folder in
      try await withServer(in: folder) { server in _ = try await createProject(server, "shop") }
      let box = try Box(at: folder)
      // a program that starts and cannot be read
      try command(["install", "-m", "0111", "/bin/echo", box.binary.path])
      let ran = try box.give("copy")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(try box.kept() == [:])
    }
  }

  /// The other was installed before vigil was stopped: the one that the database goes with is gone once vigil ends.
  @Test(arguments: ["copy", "put-away", "hold"])
  func aBinaryInstalledOverTheOneThatRunsIsNoticed(_ name: String) async throws {
    try await withBox { server, box, key in
      try box.run("printf '#!/bin/bash\\necho vigil newer\\n' > operator/vigil")
      if name == "hold" { try FileManager.default.removeItem(at: box.file) }
      let ran = try box.give(name)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("'vigil dev' runs, and 'vigil newer' is installed"), "\(ran.text)")
      #expect(box.asked() == [])
    }
  }

  // MARK: - What stops vigil

  enum Path: CaseIterable {
    case missing, emptied
    /// Another whole database, put there while vigil runs on the one that was moved away.
    case another
  }

  /// Its end may lose the only whole file.
  @Test(arguments: ["copy", "backup", "stop", "put-away"], Path.allCases)
  func noCommandStopsAVigilWhoseFileIsNotAtThePath(_ name: String, _ path: Path) async throws {
    try await withBox { server, box, key in
      switch path {
      case .missing: try box.run("rm vigil.db")
      case .emptied: try box.run("truncate -s 0 vigil.db")
      case .another:
        try box.run(
          "sqlite3 vigil.db \"VACUUM INTO 'other'\"; mkdir away; mv vigil.db* away; mv other vigil.db"
        )
      }
      let ran = try box.give(name)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(commands(of: ran.next) == [["hold"]])
      #expect(box.asked() == [])
      #expect(kill(try server.processID, 0) == 0)
      #expect(try box.kept() == [:])
    }
  }

  /// The settings were changed since vigil was started, so what is at their path says nothing of vigil's file.
  @Test(arguments: ["copy", "stop", "put-away", "hold"])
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

  /// What comes after a stop is a start, which the vigil that runs on, or a path without a database, would refuse.
  @Test func aStopAfterWhichVigilCouldNotStartIsRefused() async throws {
    try await withBox { server, box, key in
      try box.set("main", "0")
      let ran = try box.give("stop")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("not the unit's: \(try server.processID)"), "\(ran.text)")
      try box.setUnit(server)
      try FileManager.default.removeItem(at: box.file)
      try box.done("hold")
      let later = try box.give("stop")
      #expect(later.end == .exited(1), "\(later.text)")
      #expect(commands(of: later.next) == [["hold"]])
    }
  }

  /// One vigil runs on the file at the path and another on one that was moved away: none is stopped by the script, and the
  /// one that loses nothing is named.
  @Test func twoVigilsOnTwoFilesAreLeftAlone() async throws {
    try await withBox { server, box, key in
      try box.run(
        "sqlite3 vigil.db \"VACUUM INTO 'other'\"; mkdir away; mv vigil.db* away; mv other vigil.db"
      )
      let other = box.state.appending(path: "second")
      try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
      try await withServer(in: other, environment: ["DATABASE_PATH=\(box.file.path)"]) { second in
        for name in ["copy", "stop", "put-away", "hold"] {
          let ran = try box.give(name)
          #expect(ran.end == .exited(1), "\(ran.text)")
          #expect(ran.next.hasPrefix("end \(try second.processID) alone"), "\(ran.text)")
        }
        // both lost, and each its own
        try box.run("rm vigil.db*")
        let held = try box.give("hold")
        #expect(held.end == .exited(1), "\(held.text)")
        #expect(held.text.contains("not one database and one log"), "\(held.text)")
        #expect(try box.holders() == [])
        #expect(box.asked() == [])
      }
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
      try box.run("echo '# a newer one' >> operator/vigil")
      let newer = try Data(contentsOf: box.binary)
      let away = try folder(saidIn: try box.done("put-away").text)

      switch fault {
      case .noSuchCopy: break
      case .binaryNotInstalled: try box.set("failing", "install")
      case .copyNotPlaced: try box.set("failing", "ln")
      }
      let faulty = try box.give("put-back", fault == .noSuchCopy ? copy + "x" : copy)
      #expect(faulty.end == .exited(1), "\(faulty.text)")
      #expect(faulty.next.contains("vigil-database put-back"), "\(faulty.text)")
      #expect(try box.names("vigil.db") + box.names("putting-back") == [])
      if fault != .copyNotPlaced {
        #expect(try Data(contentsOf: box.binary) == newer)
      }
      try box.set("failing", "")

      let back = try box.done("put-back", copy)
      #expect(back.next.contains("deploy check"))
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

  /// What fails between the placing of the file and the start moves nothing either, and what vigil stores on it since is
  /// not taken for another database's.
  @Test func aFailureOnceTheCopyIsPlacedLeavesItThere() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      let held = try box.done("hold")
      let copy = try folder(saidIn: held.text)
      try box.done("put-away")
      try box.set("failing", "rmdir")
      let failed = try box.give("put-back", copy)
      #expect(failed.end == .exited(1), "\(failed.text)")
      #expect(commands(of: failed.next) == [["let-go"]])
      try box.set("failing", "")
      try box.run("systemctl start vigil.service")
      try await send(2, to: server, key: key)
      let again = try box.give("put-back", copy)
      #expect(commands(of: again.next) == [["let-go"]], "\(again.text)")
      try box.done("let-go")
      #expect(try batches(in: box.file) == 5)
    }
  }

  /// The database moved and its log not: the second try puts the log where the database is, and nothing goes back before.
  @Test func aPutAwayThatBrokeIsEndedByTheNext() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.run(
        "kill -9 $(cat operator/main); tail --pid=$(cat operator/main) -s 0.05 -f /dev/null")
      try box.set("failing", "mv")
      #expect(try box.give("put-away").end == .exited(1))
      try box.set("failing", "")
      #expect(try box.names("vigil.db").contains("vigil.db-wal"))
      try box.run("mv vigil.db-wal aside")
      let early = try box.give("put-back", copy)
      #expect(commands(of: early.next) == [["put-away"]], "\(early.text)")
      try box.run("mv aside vigil.db-wal")
      let away = try folder(saidIn: try box.done("put-away").text)
      #expect(try box.names("putting-away") == [])
      try box.done("put-back", away)
      #expect(try batches(in: box.file) == 5)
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
          + "sed -i \"s/^[0-9:]*/$(stat -c %d:%i vigil.db)/\" operator/root/vigil-put-back")
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(commands(of: ran.next) == [["put-away"]])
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
      #expect(commands(of: ran.next) == [["put-away"]])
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
      try box.run("echo '# a newer one' >> operator/vigil")
      // the binary is installed after the look and before the copy is placed
      try box.run(
        "sed -i '2i echo meanwhile > \(box.file.path)' operator/bin/install")
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(try Data(contentsOf: box.file) == Data("meanwhile\n".utf8))
      #expect(box.asked() == ["stop vigil.service"])
    }
  }

  /// The way back to a replaced database: refused while vigil has the other open, and with the binary that it ran on.
  @Test func aReplacedDatabaseGoesBackWithItsBinary() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let older = try Data(contentsOf: box.binary)
      let copy = try folder(saidIn: try box.done("copy").text)
      try await send(5, to: server, key: key)
      try box.run("cp operator/vigil new; echo '# a newer one' >> new; mv new operator/vigil")
      let newer = try Data(contentsOf: box.binary)
      let away = try folder(saidIn: try box.done("put-away").text)
      try box.done("put-back", copy)
      #expect(try Data(contentsOf: box.binary) == older)
      try await send(1, to: server, key: key)

      try box.run("rm operator/root/vigil-put-back")
      let early = try box.give("put-back", away)
      #expect(early.end == .exited(1), "\(early.text)")
      #expect(commands(of: early.next) == [["put-away"]])
      #expect(try batches(in: box.file) == 4)

      let second = try folder(saidIn: try box.done("put-away").text)
      try box.done("put-back", away)
      #expect(try Data(contentsOf: box.binary) == newer)
      #expect(try batches(in: box.file) == 8)
      #expect(try batches(in: URL(filePath: "\(second)/vigil.db")) == 4)
      #expect(try box.names("replaced-") == [URL(filePath: second).lastPathComponent])
      try await send(1, to: server, key: key)
    }
  }

  /// A vigil that was killed left its last rows in the log, which goes away and comes back with the file.
  @Test func aReplacedDatabaseTakesItsLogBack() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try box.run(
        "kill -9 $(cat operator/main); tail --pid=$(cat operator/main) -s 0.05 -f /dev/null")
      #expect(try box.names("vigil.db").contains("vigil.db-wal"))
      let away = try folder(saidIn: try box.done("put-away").text)
      #expect(try box.names("vigil.db") == [])
      try box.done("put-back", away)
      #expect(try batches(in: box.file) == 5)
    }
  }

  /// Where nothing stood at the path, nothing was put away with its binary, and put-back keeps the one it replaces.
  @Test func theBinaryThatIsReplacedIsKept() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("stop")
      try box.run("rm vigil.db*; echo '# a newer one' >> operator/vigil")
      let newer = try Data(contentsOf: box.binary)
      let away = try box.done("put-away")
      #expect(away.text.contains("nothing stands at"), "\(away.text)")
      try box.done("put-back", copy)
      let kept = try FileManager.default.contentsOfDirectory(atPath: "\(box.state.path)/operator")
        .filter { $0.hasPrefix("vigil-replaced-") }
      #expect(kept.count == 1)
      let one = try #require(kept.first)
      #expect(try Data(contentsOf: URL(filePath: "\(box.state.path)/operator/\(one)")) == newer)
    }
  }

  @Test func aCopyMadeElsewhereLeavesTheBinaryAsItIs() async throws {
    try await withBox { server, box, key in
      try await send(3, to: server, key: key)
      let copy = box.root.appending(path: "elsewhere.db").path
      try box.run("sqlite3 vigil.db \"VACUUM INTO '\(copy)'\"")
      let binary = try Data(contentsOf: box.binary)
      try box.done("put-away")
      // a log that stands beside it holds rows that one file lacks
      try Data("the last writes".utf8).write(to: URL(filePath: "\(copy)-wal"))
      let ran = try box.give("put-back", copy)
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(try box.names("vigil.db") == [])
      try FileManager.default.removeItem(atPath: "\(copy)-wal")

      let back = try box.done("put-back", copy)
      #expect(back.text.contains("the binary: left as it is"), "\(back.text)")
      #expect(try Data(contentsOf: box.binary) == binary)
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
      #expect(commands(of: ran.next) == [["put-away"]])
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

  // MARK: - A log without its database

  enum Loss: CaseIterable {
    case fileDeleted, fileAndLogDeleted
    /// The file and the log moved to one folder, which is then there or deleted.
    case bothMoved, bothMovedAndDeleted
    /// The log put aside by hand, once the file was deleted.
    case fileDeletedAndLogPutAside
    /// Both moved and named anew, so that nothing but how they begin tells what they are.
    case bothNamedAnew

    /// The commands that lose the file, given in vigil's folder.
    var commands: String {
      switch self {
      case .fileDeleted: "rm vigil.db"
      case .fileAndLogDeleted: "rm vigil.db vigil.db-wal"
      case .bothMoved: "mkdir away; mv vigil.db vigil.db-wal away"
      case .bothMovedAndDeleted: "mkdir away; mv vigil.db vigil.db-wal away; rm -r away"
      case .fileDeletedAndLogPutAside: "rm vigil.db; mkdir left; mv vigil.db-wal left"
      case .bothNamedAnew: "mv vigil.db old; mv vigil.db-wal old-log"
      }
    }
  }

  /// Gives `hold` while batches go on to be sent, and answers what it said and how many were answered 200 meanwhile.
  private func holdWhileSending(to server: Server, key: String, box: Box) async throws -> (
    held: (text: String, next: String), answered: Int
  ) {
    let sending = Task { await sendUntilTheEnd(to: server, key: key) }
    // the client asks a server that has ended again until its time is up, so the last one is not waited for
    defer { sending.cancel() }
    let held = try box.done("hold")
    sending.cancel()
    return (held, await sending.value)
  }

  /// Gives what the last line of `hold` names, and answers how many batches vigil then runs on.
  private func follow(_ next: String, box: Box) throws -> Int {
    let named = commands(of: next)
    guard named.map(\.first) == ["put-away", "put-back"], let copy = named.last?.last else {
      throw HarnessError(description: "hold named another next step: \(next)")
    }
    try box.done("put-away")
    let back = try box.done("put-back", copy)
    guard commands(of: back.next) == [["let-go"]] else {
      throw HarnessError(description: "what is held was not named: \(back.text)")
    }
    return try batches(in: box.file)
  }

  /// Every batch that vigil answered 200 until its end is in what goes back, and what was held is let go once vigil runs
  /// on that, and not before.
  @Test(arguments: Loss.allCases)
  func whatVigilAnsweredOutlivesItsLostFile(_ loss: Loss) async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try box.run(loss.commands)
      try await sendPastTheLoss(5, to: server, key: key)
      let (held, answered) = try await holdWhileSending(to: server, key: key, box: box)
      let early = try box.give("let-go")
      #expect(early.end == .exited(1), "\(early.text)")
      // the terminal that it was started in is closed
      kill(try #require(try box.holders().first), SIGHUP)
      #expect(try box.holders().count == 1)
      #expect(try follow(held.next, box: box) >= 10 + answered)
      let holder = try #require(try box.holders().first)
      let again = try box.done("hold", "\(holder)")
      #expect(commands(of: again.next) == [["let-go"]])
      try box.done("let-go")
      #expect(try box.holders() == [])
      try await send(1, to: server, key: key)
    }
  }

  /// Given again from its beginning, in a new shell each time: where the stop failed, where the folder that it made was
  /// deleted to make room, and once all is copied.
  @Test func holdGoesOnWithWhatItHolds() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      try box.set("failing", "stop")
      let failed = try box.give("hold")
      #expect(failed.end == .exited(1), "\(failed.text)")
      #expect(commands(of: failed.next) == [["hold"]])
      try box.set("failing", "")
      try box.run("rm -r operator/root/vigil-held-*")
      try await sendPastTheLoss(5, to: server, key: key)
      let (_, answered) = try await holdWhileSending(to: server, key: key, box: box)
      try box.run("rm -r operator/root/vigil-held-*")
      let held = try box.done("hold")
      #expect(try box.done("hold") == held)
      #expect(try box.holders().count == 1)
      #expect(try follow(held.next, box: box) >= 10 + answered)
    }
  }

  /// A vigil that was just started has a log with nothing in it, by which nothing tells that it is one: what vigil writes
  /// there after it was taken hold of is kept too.
  @Test func aLogThatIsStillEmptyIsHeld() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try box.run("systemctl stop vigil.service; systemctl start vigil.service")
      try FileManager.default.removeItem(at: box.file)
      try box.set("failing", "stop")
      // it was found and held, and not only once something was written there
      #expect(try box.give("hold").text.contains("systemctl: stop failed"))
      try box.set("failing", "")
      try await sendPastTheLoss(5, to: server, key: key)
      #expect(try follow(try box.done("hold").next, box: box) == 10)
    }
  }

  /// The file was moved back by hand after it was held, and vigil runs on it with another log: a copy of the file and the
  /// first log would be of two times.
  @Test func aVigilWithAnotherLogThanTheOneHeldIsNotStopped() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try box.run("mkdir away; mv vigil.db vigil.db-wal vigil.db-shm away")
      try box.set("failing", "stop")
      #expect(try box.give("hold").end == .exited(1))
      try box.set("failing", "")
      try box.run("mv away/* .; systemctl stop vigil.service; systemctl start vigil.service")
      let holder = try #require(try box.holders().first)
      let before = box.asked()
      let ran = try box.give("hold", "\(holder)")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(box.asked() == before)
    }
  }

  /// A second vigil that was started by hand on the same file is named, and what it answered until its own end is held.
  @Test func aSecondVigilOnTheLostDatabaseIsNamed() async throws {
    try await withBox { server, box, key in
      let other = box.state.appending(path: "second")
      try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
      let same = "DATABASE_PATH=\(box.file.path)"
      try await withServer(in: other, environment: [same]) { second in
        let number = try second.processID
        try await send(5, to: server, key: key)
        try FileManager.default.removeItem(at: box.file)
        try await sendPastTheLoss(5, to: second, key: key)
        let first = try box.give("hold")
        #expect(first.end == .exited(1), "\(first.text)")
        #expect(first.text.contains("still: \(number) ("), "\(first.text)")
        try await sendPastTheLoss(5, to: second, key: key)
        try box.run("kill \(number); tail --pid=\(number) -s 0.05 -f /dev/null")
        #expect(try follow(try box.done("hold").next, box: box) == 15)
      }
    }
  }

  /// One that runs beside a unit that does not is found, held and named.
  @Test func aVigilThatIsNotTheUnitsIsHeld() async throws {
    try await withBox { server, box, key in
      let number = try server.processID
      try box.set("main", "0")
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      let first = try box.give("hold")
      #expect(first.end == .exited(1), "\(first.text)")
      #expect(first.text.contains("still: \(number) ("), "\(first.text)")
      try box.run("kill \(number); tail --pid=\(number) -s 0.05 -f /dev/null")
      #expect(try follow(try box.done("hold").next, box: box) == 5)
    }
  }

  @Test func aVigilThatLostNothingIsNotStoppedByHold() async throws {
    try await withBox { server, box, key in
      let ran = try box.give("hold")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("nothing is lost"), "\(ran.text)")
      #expect(box.asked() == [])
      #expect(try box.holders() == [])
    }
  }

  @Test func whatNothingHoldsIsGone() async throws {
    try await withBox { server, box, key in
      try box.done("stop")
      try box.run("rm vigil.db")
      let ran = try box.give("hold")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("nothing holds its files"), "\(ran.text)")
      // a machine that was started again has the copy of an earlier hold
      #expect(ran.next.contains("\(box.root.path)/vigil-held-"), "\(ran.text)")
    }
  }

  /// What was held at an earlier loss and not let go is not taken for this one's, and with vigil stopped the reader says
  /// which is wanted.
  @Test func anEarlierLossIsNotTakenForThisOne() async throws {
    try await withBox { server, box, key in
      let copy = try folder(saidIn: try box.done("copy").text)
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      let first = try box.done("hold")
      try box.done("put-away")
      try box.done("put-back", copy)
      let earlier = try #require(try box.holders().first)

      try await send(2, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      let second = try box.done("hold")
      #expect(try folder(saidIn: second.text) != folder(saidIn: first.text))
      let holders = try box.holders()
      #expect(holders.count == 2)
      let others = holders.filter { $0 != earlier }
      let later = try #require(others.first)

      let which = try box.give("hold")
      #expect(which.end == .exited(1), "\(which.text)")
      #expect(which.text.contains(try folder(saidIn: first.text)), "\(which.text)")
      #expect(which.text.contains(try folder(saidIn: second.text)), "\(which.text)")
      #expect(try box.done("hold", "\(earlier)") == first)
      #expect(try box.done("hold", "\(later)") == second)
      #expect(try box.give("hold", "1").end == .exited(1))

      #expect(try follow(second.next, box: box) == 2)
      try box.done("let-go")
      #expect(try box.holders() == [])
    }
  }

  /// The file was put back once before this loss, and is back at the path by hand, without what was in its log: vigil runs
  /// on what `put-back` put there, and what is held is the only whole one all the same.
  @Test func anEarlierPutBackIsNotTakenForThisLoss() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      let copy = try folder(saidIn: try box.done("copy").text)
      try box.done("put-away")
      try box.done("put-back", copy)
      try await send(4, to: server, key: key)
      try box.run("mv vigil.db moved; rm vigil.db-wal")
      try await sendPastTheLoss(5, to: server, key: key)
      try box.done("hold")
      try box.run("mv moved vigil.db; systemctl start vigil.service")
      let early = try box.give("let-go")
      #expect(early.end == .exited(1), "\(early.text)")
      let holder = try #require(try box.holders().first)
      let healthy = try box.give("hold")
      #expect(healthy.next == "vigil-database hold \(holder)")
      #expect(try follow(try box.done("hold", "\(holder)").next, box: box) == 14)
    }
  }

  /// sqlite3 reads the log beside the copy as one with it, and the copy goes back alone.
  @Test func aCopyWithoutWhatIsInItsLogIsNone() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      try box.set("failing", "sqlite3")
      let ran = try box.give("hold")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("the log could not be written into"), "\(ran.text)")
      try box.set("failing", "")
      #expect(try follow(try box.done("hold").next, box: box) == 5)
    }
  }

  /// vigil runs, and on a new database: what is held is the only whole one still, or its copy is.
  @Test func whatIsHeldStaysUntilVigilRunsOnWhatWasPutBack() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      let held = try box.done("hold")
      let away = try box.done("put-away")
      #expect(away.next.contains("vigil-admin init"), "\(away.next)")
      try box.run(
        "DATABASE_PATH=vigil.db \"$PWD/operator/vigil\" init; systemctl start vigil.service")
      let ran = try box.give("let-go")
      #expect(ran.end == .exited(1), "\(ran.text)")
      let holder = try #require(try box.holders().first)
      #expect(ran.next.contains("vigil-database hold \(holder)"), "\(ran.text)")
      // the healthy vigil goes on, and the last line is the one of before
      let before = box.asked()
      #expect(try box.done("hold", "\(holder)") == held)
      #expect(box.asked() == before)
      #expect(try follow(held.next, box: box) == 5)
      #expect(try box.give("hold").next == "vigil-database let-go")

      // the copy was deleted, so what is held is not let go
      try box.run("rm -r operator/root/vigil-held-*")
      let uncopied = try box.give("let-go")
      #expect(uncopied.end == .exited(1), "\(uncopied.text)")
      #expect(try box.holders() == [holder])
      try box.done("hold", "\(holder)")
      try box.done("stop")
      #expect(try box.give("let-go").end == .exited(1))
      #expect(try box.holders() == [holder])
      try box.run("systemctl start vigil.service")
      try box.done("let-go")
    }
  }

  @Test func theRoomOfTheCopyIsLookedAtBeforeTheStop() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      try box.set("failing", "df")
      let ran = try box.give("hold")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("where 4096 are free"), "\(ran.text)")
      #expect(box.asked() == [])
      try box.set("failing", "")
      #expect(try follow(try box.done("hold").next, box: box) == 5)
    }
  }

  /// A file that went between the look at vigil's and the opening of it is missed: vigil goes on to run, and the copy of a
  /// log that nothing holds is never an empty one.
  @Test(arguments: ["vigil.db", "vigil.db-wal", "vigil.db-shm"])
  func aFileThatWasMissedIsNoticedBeforeTheStop(_ name: String) async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      try box.set("missed", name)
      let ran = try box.give("hold")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(box.asked() == [])
      // vigil has every file still, so what holds a part is no loss of its own that waits to be let go
      #expect(try box.holders() == [])
      try box.set("missed", nil)
      #expect(try follow(try box.done("hold").next, box: box) == 5)
      try box.done("let-go")
    }
  }

  /// The same of a vigil that ended meanwhile: what is left of it is held on and said, and is no copy.
  @Test func aHolderWithoutTheLogIsNoCopy() async throws {
    try await withBox { server, box, key in
      try await send(5, to: server, key: key)
      try FileManager.default.removeItem(at: box.file)
      try box.set("missed", "vigil.db-wal")
      try box.set("dying", "")
      let first = try box.give("hold")
      let holder = try #require(try box.holders().first)
      #expect(first.next == "vigil-database hold \(holder)")
      let ran = try box.give("hold", "\(holder)")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(ran.text.contains("holds not one database and one log"), "\(ran.text)")
      #expect(try box.kept().values.allSatisfy(\.isEmpty))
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
      let copy = try folder(saidIn: try box.done("copy").text)
      try await send(5, to: server, key: key)
      try box.run("dd if=vigil.db of=first-page bs=4096 count=1; truncate -s 0 vigil.db")
      switch emptying {
      case .emptied: break
      case .emptiedAndDeleted: try FileManager.default.removeItem(at: box.file)
      case .emptiedAndWrittenAgain:
        // the first page as it was, which is what makes the rest pass for a database
        try box.run("dd if=first-page of=vigil.db conv=notrunc")
      }
      let held = try box.give("hold")
      #expect(held.end == .exited(1), "\(held.text)")
      #expect(held.next.contains("<an earlier copy>"), "\(held.text)")
      let kept = try box.kept().first { $0.key.hasPrefix("vigil-held-") }
      let (name, files) = try #require(kept)
      #expect(!files.contains("vigil.db"))
      let log = try Data(contentsOf: box.root.appending(path: "\(name)/log-before-the-stop"))
      #expect(log.starts(with: [0x37, 0x7F, 0x06]))

      try box.done("put-away")
      try box.done("put-back", copy)
      try box.done("let-go")
      #expect(try batches(in: box.file) == 0)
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

  /// SQLite makes the log beside the file that the link leads to.
  @Test func aLinkAtThePathIsRefused() async throws {
    try await withFolder { folder in
      let box = try Box(at: folder)
      try box.run("touch elsewhere; ln -s elsewhere vigil.db")
      let ran = try box.give("put-away")
      #expect(ran.end == .exited(1), "\(ran.text)")
      #expect(try box.names("vigil.db") == ["vigil.db"])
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
