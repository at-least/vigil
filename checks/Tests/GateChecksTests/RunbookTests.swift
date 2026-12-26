import Testing

@testable import GateChecks

private let settingsFile = """
  databasePath = value("DATABASE_PATH")
  listenAddress = value("LISTEN_ADDR") ?? defaultListenAddress
  let defaultListenAddress = "127.0.0.1:9003"
  vigilURL = value("VIGIL_URL")
  notifySocket = value("NOTIFY_SOCKET")
  """

private let unit = """
  [Service]
  WatchdogSec=180
  RestartSec=2s
  User=vigil
  EnvironmentFile=/etc/vigil/vigil.env
  StateDirectory=vigil
  StateDirectoryMode=0750
  Group=vigil
  ExecStart=/opt/vigil/bin/vigil serve
  """

private let events = """
  struct Refused: JournalEvent {
    enum Message: String, Encodable {
      case ingest = "ingest: refused"
      case api = "api: refused"
    }
    var level: JournalLevel { status >= 500 ? .error : .notice }
    var msg: Message
    var status: Int
    var token: String?
  }
  struct RateLimited: JournalEvent {
    var level: JournalLevel { .notice }
    var msg = "ingest: refused"
    var limit: Int
  }
  struct Pass: JournalEvent {
    var level: JournalLevel { .info }
    var msg = "verify: pass"
    var lookedAtMs: Int64
    var kept: Int = 0
    static let words = "none of a line's"
    enum CodingKeys: String, CodingKey {
      case msg
      case lookedAtMs = "looked_at_ms"
    }
  }
  struct CaughtUp: JournalEvent {
    var level: JournalLevel { .info }
    var msg = "serve: caught up"
  }
  """

private let catalog = """
  Caddy forwards to 127.0.0.1:9003 and SQLite /var/lib/vigil/vigil.db is the database.
  ready=/var/lib/vigil-$(date +%Y) && install -d -o vigil -g vigil "$ready"; runuser -u vigil x; `install -d -o root -g root /opt/vigil/bin /etc/vigil`; chown root:root /opt/vigil/bin/vigil.new; sudo -u vigil x; /opt/vigil/bin/vigil version; init makes /var/lib/vigil (0750).
  ### 4. Settings: /etc/vigil/vigil.env (root, 0600)
  DATABASE_PATH and `LISTEN_ADDR` (default 127.0.0.1:9003) are set there, and QUERY_TIMEOUT is a code.
  {"level":"info","looked_at_ms":1,"msg":"verify: pass","time":"2026-12-11T10:18:29.172Z"}
  ## Diagnosis: the journal
  Watchdog timeout comes after 180 s without a tick, and systemd starts it again after 2 s.
  **notice**: refused.
  - `ingest: refused` (`limit`): past the rate.
  - `ingest: refused` (`status`, `token`?): a batch
    refused.
  - `api: refused` (`status`,
    `token`?): a call refused.
  **info**: decided.
  - `verify: pass` (`looked_at_ms`): a look.
  - `serve: caught up`: the passes ran.
  ## Diagnosis: the database
  - a bullet of another section
  useradd --system vigil
  """

private func files(
  runbook: String = catalog, events: String = events, settings: String = settingsFile,
  unit: String = unit, spec: String = "The `serve:\n  caught up` line, and `case: x` of code."
) -> [RepositoryFile] {
  [
    RepositoryFile(path: "server/SPEC.md", text: spec),
    RepositoryFile(
      path: "server/Sources/HTTP/Errors.swift", text: #"case queryTimeout = "QUERY_TIMEOUT""#),
    RepositoryFile(path: "RUNBOOK.md", text: runbook),
    RepositoryFile(path: "server/Sources/HTTP/Routes.swift", text: events),
    RepositoryFile(path: "server/Sources/vigil/Main.swift", text: settings),
    RepositoryFile(path: "deploy/vigil.service", text: unit),
  ]
}

private func changed(_ text: String, _ old: String, _ new: String) -> String {
  if !text.contains(old) { Issue.record("the plant's place is gone: \(old)") }
  return text.replacing(old, with: new)
}

@Test func aRunbookThatSaysWhatTheServerDoesIsTaken() {
  #expect(runbook(files()) == [])
}

/// An agent on the box reads what a line means in the runbook, so a line written and not listed, listed and not
/// written, or listed with other keys or under another level is refused, with the line to write.
@Test func aJournalLineTheRunbookListsOtherwiseIsRefused() {
  func said(_ old: String, _ new: String) -> [Finding] {
    runbook(files(runbook: changed(catalog, old, new)))
  }
  let renamed = said("(`looked_at_ms`):", "(`looked`):")
  #expect(renamed.map(\.place) == ["RUNBOOK.md:15"])
  #expect(
    renamed.first?.message.contains(
      "the server writes - `verify: pass` (`looked_at_ms`): under **info**") == true, "\(renamed)")
  // a key a line may leave out is listed as one
  #expect(said("`token`?): a batch", "`token`): a batch").map(\.place) == ["RUNBOOK.md:10"])
  #expect(said("- `serve: caught up`: the passes ran.", "").map(\.place) == ["RUNBOOK.md"])
  #expect(
    said("- `serve: caught up`:", "- `serve: gone`: was.\n- `serve: caught up`:").map(\.place)
      == ["RUNBOOK.md:16", "RUNBOOK.md:16"])
  #expect(said("**info**: decided.", "").map(\.place) == ["RUNBOOK.md:15", "RUNBOOK.md:16"])
  #expect(
    said("- `serve: caught up`:", "- The start ran:").map(\.place) == [
      "RUNBOOK.md:16", "RUNBOOK.md",
    ])
  #expect(said("\"looked_at_ms\":1", "\"looked\":1").map(\.place) == ["RUNBOOK.md:5"])
}

/// A line is shown as it is printed: with what every line has, and with the keys of the event alone, whose value may be
/// an object with keys of its own.
@Test func aJournalLineShownOtherwiseThanPrintedIsRefused() {
  func said(_ old: String, _ new: String) -> [String] {
    runbook(files(runbook: changed(catalog, old, new))).map(\.message)
  }
  #expect(said("\"looked_at_ms\":1", "\"looked_at_ms\":{\"pass\":{\"reason\":\"none\"}}") == [])
  for (old, missing) in [
    ("{\"level\":\"info\",", "level"), (",\"time\":\"2026-12-11T10:18:29.172Z\"", "time"),
  ] {
    let messages = said(old, old.hasPrefix("{") ? "{" : "")
    #expect(messages.count == 1, "\(messages)")
    #expect(messages.first?.contains("without its \(missing)") == true, "\(messages)")
  }
  let cut = said("\"looked_at_ms\":1,", "\"looked_at_ms\":,")
  #expect(cut.count == 1, "\(cut)")
  #expect(cut.first?.contains("is no JSON (") == true, "\(cut)")
  let unnamed = said(",\"msg\":\"verify: pass\"", "")
  #expect(unnamed.count == 1, "\(unnamed)")
  #expect(unnamed.first?.contains("without a msg") == true, "\(unnamed)")
  let level = said("{\"level\":\"info\",", "{\"level\":\"error\",")
  #expect(level.count == 1, "\(level)")
  #expect(level.first?.contains("at the level error") == true, "\(level)")
}

/// An event the check cannot read would be left out of the comparison with nothing said.
@Test func aJournalEventTheCheckCannotReadIsRefused() {
  func places(_ old: String, _ new: String) -> [String] {
    journalLines(changed(events, old, new), path: "a.swift").findings.map(\.place)
  }
  #expect(places("var msg = \"serve: caught up\"", "var msg: String") == ["a.swift:27"])
  #expect(places("{ .notice }", "{ chosen }") == ["a.swift:11"])
  for kind in ["final class", "enum", "actor", "extension"] {
    #expect(places("struct CaughtUp:", "\(kind) CaughtUp:") == ["a.swift:27"], "\(kind)")
  }
  #expect(
    places("var limit: Int", "var limit: Int\n  func encode(to encoder: any Encoder) throws {}")
      == ["a.swift:11"])
  #expect(
    runbook(files(events: "struct Line {}")).map(\.place).contains("server/Sources"))
}

@Test func aSettingTheRunbookAndTheBinaryNameOtherwiseIsRefused() {
  let unnamed = runbook(files(settings: settingsFile + "\nvalue(\"NEW_LEVER\")"))
  #expect(unnamed.map(\.place) == ["RUNBOOK.md"])
  #expect(unnamed.first?.message.contains("NEW_LEVER") == true)
  #expect(
    runbook(
      files(runbook: changed(catalog, "DATABASE_PATH and", "DATABASE_PATH, DATABASE_FILE and"))
    )
    .map(\.place) == ["RUNBOOK.md:4"])
  #expect(
    runbook(files(settings: changed(settingsFile, "127.0.0.1:9003", "127.0.0.1:9004"))).map(\.place)
      == ["RUNBOOK.md:1", "RUNBOOK.md:4"])
  #expect(
    runbook(files(settings: changed(settingsFile, "vigilURL = value(\"VIGIL_URL\")", ""))).map(
      \.place)
      == ["checks/Sources/GateChecks/Runbook.swift"])
  #expect(
    runbook(files(runbook: catalog + "\nVIGIL_URL is set")).map(\.place)
      == ["checks/Sources/GateChecks/Runbook.swift"])
  #expect(
    runbook(files(runbook: changed(catalog, "(default 127.0.0.1:9003)", "(default 0.0.0.0:9003)")))
      .map(\.place) == ["RUNBOOK.md:4"])
  // one that the right address begins is another
  #expect(
    runbook(files(runbook: changed(catalog, "127.0.0.1:9003", "127.0.0.1:90030"))).map(\.place)
      == ["RUNBOOK.md:1", "RUNBOOK.md:4"])
  #expect(
    runbook(files(settings: "nothing")).map(\.place) == ["server/Sources/vigil/Main.swift"])
}

@Test func aUnitValueTheRunbookShowsOtherwiseIsRefused() {
  for (old, new) in [
    ("WatchdogSec=180", "WatchdogSec=90"), ("RestartSec=2s", "RestartSec=5s"),
    ("RestartSec=2s", "RestartSec=2min"), ("User=vigil", "User=other"),
    ("vigil.env", "other.env"), ("bin/vigil", "bin/other"),
    ("StateDirectory=vigil", "StateDirectory=other"), ("0750", "0700"),
  ] {
    let findings = runbook(files(unit: changed(unit, old, new)))
    #expect(!findings.isEmpty, "\(new)")
    #expect(findings.allSatisfy { $0.place.hasPrefix("RUNBOOK.md:") }, "\(new): \(findings)")
  }
  // a unit of time that only ends in an s is told whole
  let inMilliseconds = runbook(files(unit: changed(unit, "RestartSec=2s", "RestartSec=2ms")))
  #expect(
    inMilliseconds.map(\.message) == [
      "shows 2, and deploy/vigil.service sets RestartSec=2ms: write the unit's value"
    ])
  // each place is read, so one right place hides no wrong one
  for (old, new, line) in [
    ("SQLite /var/lib/vigil/", "SQLite /var/lib/other/", 1),
    ("runuser -u vigil", "runuser -u root", 2), ("sudo -u vigil", "sudo -u root", 2),
    ("bin/vigil version", "bin/other version", 2), ("(0750)", "(0700)", 2),
    ("starts it again after 2 s", "starts it again after 5 s", 7),
    ("useradd --system vigil", "useradd --system other", 19),
  ] {
    #expect(
      runbook(files(runbook: changed(catalog, old, new))).map(\.place) == ["RUNBOOK.md:\(line)"],
      "\(new)")
  }
  let namingNoUser = changed(changed(catalog, "sudo -u vigil x;", ""), "runuser -u vigil x; ", "")
  #expect(runbook(files(runbook: namingNoUser)).map(\.place) == ["RUNBOOK.md"])
  #expect(
    runbook(files(unit: changed(unit, "User=vigil", ""))).map(\.place) == ["deploy/vigil.service"])
}

/// The database given to root is one the service cannot write, and the binary given to the service's user is one that
/// root runs at the next upgrade.
@Test func aFileTheRunbookGivesToAnotherOwnerIsRefused() {
  let database = "install -d -o vigil -g vigil \"$ready\""
  let folders = "install -d -o root -g root /opt/vigil/bin /etc/vigil"
  let binary = "chown root:root /opt/vigil/bin/vigil.new"
  for (old, new, said) in [
    (
      database, "install -d -o root -g root \"$ready\"",
      ["write `-o vigil -g vigil`"]
    ),
    (
      database, "install -d -o vigil -g root /var/lib/vigil",
      ["write `-o vigil -g vigil`"]
    ),
    (database, "install -d \"$ready\"", ["to whoever runs it"]),
    (database, database + "; chown root:root /var/lib/vigil/blobs", ["write `chown vigil:vigil`"]),
    (
      folders, "install -d -o vigil -g vigil /opt/vigil/bin /etc/vigil",
      ["gives /opt/vigil/bin to vigil:vigil", "gives /etc/vigil to vigil:vigil"]
    ),
    (
      folders, folders + "; install -o vigil -g vigil x /opt/vigil/bin/vigil",
      ["write `-o root -g root`"]
    ),
    (
      database, "install -d -o vigil \"$ready\"",
      ["to vigil and names no group, and what is under /var/lib/"]
    ),
    (
      binary, "chown vigil:vigil /opt/vigil/bin/vigil.new",
      ["gives /opt/vigil/bin/vigil.new to vigil:vigil"]
    ),
    (binary, "chown root /opt/vigil/bin/vigil.new", ["to root and names no group"]),
    (
      binary, "ssh root@vigil.example.com chown vigil:vigil /opt/vigil/bin/vigil.new",
      ["write `chown root:root`"]
    ),
    (binary, "sudo chown vigil:vigil /opt/vigil/bin/vigil.new", ["write `chown root:root`"]),
    (
      folders, "ssh me@box sudo install -d -o vigil -g vigil /opt/vigil/bin; " + folders,
      ["gives /opt/vigil/bin to vigil:vigil"]
    ),
    // whose it is to be cannot be told
    (database, database + "; install -d -o vigil -g vigil \"$made\"", ["writes $made, and whose"]),
    (binary, "chown root:root new", ["`chown root:root new` writes new, and whose"]),
    (binary, "chown root:root /srv/new", ["writes /srv/new, and whose"]),
    (folders, "install --owner=vigil x /opt/x; " + folders, ["the option --owner=vigil"]),
    (binary, "chown -R vigil:vigil /opt/vigil", ["write `chown root:root`"]),
    // a command whose words are not read
    (
      binary, "ssh -p 22 root@vigil.example.com chown vigil:vigil /opt/vigil/bin/vigil",
      ["the option -p after ssh"]
    ),
    (
      binary, "ssh root@vigil.example.com -p 22 chown vigil:vigil /opt/vigil/bin/vigil",
      ["the option -p after ssh"]
    ),
    (
      binary, "sudo -n chown vigil:vigil /opt/vigil/bin/vigil",
      ["`sudo -n chown vigil:vigil /opt/vigil/bin/vigil` has the option -n after sudo"]
    ),
    (
      binary, "ssh root@vigil.example.com sudo -n install -o vigil -g vigil x /opt/vigil/bin/vigil",
      ["the option -n after sudo"]
    ),
    (
      binary, "chown --reference=/var/lib/vigil /opt/vigil/bin/vigil",
      ["the option --reference=/var/lib/vigil"]
    ),
    (binary, "chown --from=root vigil:vigil /opt/vigil/bin/vigil", ["the option --from=root"]),
    (binary, "chown vigil:vigil", ["names vigil:vigil alone"]),
    (
      binary, "sudo ssh root@vigil.example.com chown vigil:vigil /opt/vigil/bin/vigil",
      ["write `chown root:root`"]
    ),
    (
      binary, "sudo ssh root@vigil.example.com sudo chown vigil:vigil /opt/vigil/bin/vigil",
      ["write `chown root:root`"]
    ),
    (
      binary, "sudo ssh -p 22 root@vigil.example.com chown vigil:vigil /opt/vigil/bin/vigil",
      ["the option -p after ssh"]
    ),
    (
      database, database + "; `install /root/copy.db /var/lib/vigil/vigil.db`",
      ["gives /var/lib/vigil/vigil.db to whoever runs it"]
    ),
    (
      database, database + "; sudo install copy.db /var/lib/vigil/vigil.db",
      ["gives /var/lib/vigil/vigil.db to whoever runs it"]
    ),
    // a folder that is not named
    (
      database, database + "; `install -d -o vigil -g vigil`",
      ["`install -d -o vigil -g vigil` names no path"]
    ),
    (database, database + "; install -d -o vigil -g vigil", ["names no path"]),
    // options after the operands, in a sentence as in code
    (
      folders, folders + "; install x /opt/vigil/bin/vigil -o vigil -g vigil",
      ["gives /opt/vigil/bin/vigil to vigil:vigil"]
    ),
    (
      folders, folders + "; `install x /opt/vigil/bin/vigil -o vigil -g vigil`",
      ["gives /opt/vigil/bin/vigil to vigil:vigil"]
    ),
  ] {
    let findings = runbook(files(runbook: changed(catalog, old, new)))
    #expect(findings.map(\.place) == said.map { _ in "RUNBOOK.md:2" }, "\(new): \(findings)")
    for (finding, words) in zip(findings, said) {
      #expect(finding.message.contains(words), "\(new): \(finding)")
    }
  }
  let inABlock = runbook(
    files(runbook: "\(catalog)\n```\ninstall vigil.new /opt/vigil/bin/vigil\n```\n"))
  #expect(inABlock.map(\.place) == ["RUNBOOK.md:21"], "\(inABlock)")
  #expect(
    inABlock.first?.message.contains("gives /opt/vigil/bin/vigil to whoever runs it") == true,
    "\(inABlock)")
  // the program's name or its word in a sentence, and options of a command that gives no file
  for text in [
    "`chown`", "`ssh -t`", "`sudo -n true`", "ssh -p 22 root@vigil.example.com ls", "`install`",
    "install the binary into /opt/vigil/bin", "a code (install /opt/vigil/bin by hand)",
    "install the binary into /opt/vigil/bin - by hand - and start it",
    // a package manager's word
    "ssh -p 22 root@vigil.example.com apt-get install jq",
    "`ssh -p 22 root@vigil.example.com apt-get install -y jq`", "`sudo -n apt install jq`",
    "ssh root@vigil.example.com sudo -n apt-get -y install jq",
  ] {
    let findings = runbook(files(runbook: changed(catalog, binary, "\(binary); \(text)")))
    #expect(findings == [], "\(text)")
  }
  // a folder no command writes in would be compared with nothing
  let unread = runbook(files(runbook: changed(catalog, database, "")))
  #expect(unread.map(\.place) == ["RUNBOOK.md"])
  #expect(unread.first?.message.contains("writes under /var/lib/") == true, "\(unread)")
  let ofNoGroup = runbook(files(unit: changed(unit, "Group=vigil", "")))
  #expect(ofNoGroup.map(\.place) == ["deploy/vigil.service"])
  #expect(ofNoGroup.first?.message.contains("has no line `Group=`") == true, "\(ofNoGroup)")
}

/// A line's name in a sentence goes stale when the line is renamed, as its entry in the catalog does.
@Test func aJournalLineNamedInASentenceByOldWordsIsRefused() {
  #expect(
    runbook(files(spec: "ok\nthen `serve: all done` is written")).map(\.place) == [
      "server/SPEC.md:2"
    ])
  #expect(
    runbook(files(runbook: catalog + "\nsee `verify: passed`")).map(\.place) == ["RUNBOOK.md:20"])
}

@Test func theRunbooksCheckSaysWhatItDidNotRead() {
  #expect(runbook([]).map(\.place) == ["RUNBOOK.md"])
  #expect(
    runbook(files().filter { $0.path != "deploy/vigil.service" }).map(\.place)
      == ["deploy/vigil.service"])
  let withNoCodes = runbook(files().filter { $0.path != "server/Sources/HTTP/Errors.swift" })
  #expect(withNoCodes.map(\.place) == ["server/Sources/HTTP/Errors.swift"], "\(withNoCodes)")
  #expect(withNoCodes.first?.message.hasPrefix("is not among the files read") == true)
}
