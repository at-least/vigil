import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

@Test func cliMistakesAreAnsweredInTheirWords() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let cases: [(arguments: [String], words: String)] = [
      (["project", "create"], "Missing expected argument '<slug>'"),
      (["project", "create", "shop"], "a project is named shop already"),
      (["key", "create", "nosuch"], "no project is named nosuch"),
      (["token", "create", "daily-agent"], "a token is named daily-agent already"),
      (
        ["token", "create", "x", "--scope", "admin"],
        "The value 'admin' is invalid for '--scope <scope>'"
      ),
      (["token", "revoke", "nosuch"], "no token is named nosuch"),
      (["frobnicate"], "Unexpected argument 'frobnicate'"),
      (["logs", "shop"], "vigil logs: \"shop\" is not --<parameter>"),
      // what a terminal would act on is shown
      (["logs", "a\u{1b}[2K\nb"], "vigil logs: \"a?[2K\\nb\" is not --<parameter>"),
      (["logs", "--a\u{1b}[2K"], "vigil logs: \"--a?[2K\" takes a value"),
      (["logs", "--limit", "1", "--limit", "2"], "vigil logs: \"--limit\" is given twice"),
    ]
    for (arguments, words) in cases {
      let run = try await server.run(arguments, environment: ["VIGIL_TOKEN=\(token)"])
      #expect(run.end == .exited(2), "\(arguments)")
      #expect(run.stderr.contains(words), "\(arguments): \(run.stderr)")
    }
    let wide = String(repeating: "w", count: 10_000)
    let cut = try await server.run(["logs", wide], environment: ["VIGIL_TOKEN=\(token)"])
    #expect(cut.stderr.contains("_bytes is not --<parameter>"), "\(cut.stderr)")
    #expect(!cut.stderr.contains(wide), "\(cut.stderr)")
    let unknown = try await server.run(
      ["logs", "--project", "nosuch", "--service", "android"], environment: ["VIGIL_TOKEN=\(token)"]
    )
    #expect(unknown.end == .exited(2))
    #expect(
      try errors(Data(unknown.stdout.utf8)).map(\.detail) == [
        "no project is named \"nosuch\": vigil status lists them"
      ])
  }
}

/// A verb's names are the keys of its body, and JSON with such a run in a key is written by none: the name is refused where it
/// was typed, a query's too, and the command ends by its own word and no signal.
@Test(arguments: ["fix", "logs"])
func aNameOfMoreMarksThanAKeyMayHoldIsRefusedAsAMistake(tool: String) async throws {
  try await withServer { server in
    let token = try await createToken(server, "daily-agent")
    let name = "a" + String(repeating: "\u{301}", count: 31)
    for given in [["--\(name)", "x"], ["--\(name)=x"], ["--id", "F1", "--\(name)", "x"]] {
      let run = try await server.run([tool] + given, environment: ["VIGIL_TOKEN=\(token)"])
      #expect(run.end == .exited(2), "\(given): \(run.stderr)")
      #expect(
        run.stderr.hasPrefix(
          "vigil \(tool): the name \"--\(name)\": more than 30 combining marks in a row, which no parameter's has\n"
        ),
        "\(given): \(run.stderr)")
      #expect(run.stderr.contains("usage: vigil \(tool)"), "\(run.stderr)")
    }
  }
}

/// On the box an admin command is run as vigil-admin; serve and version are the binary's own.
@Test func anAdminCommandsUsageNamesItAsItIsRunOnTheBox() async throws {
  try await withServer { server in
    let helps = [
      (["key", "create", "--help"], "USAGE: vigil-admin key create <project>"),
      (["help", "service"], "USAGE: vigil-admin service <subcommand>"),
      (["init", "--help"], "USAGE: vigil-admin init"),
      (["tool-calls", "--help"], "USAGE: vigil-admin tool-calls"),
      (["version", "--help"], "USAGE: vigil version"),
      (["--help"], "USAGE: vigil <subcommand>"),
      ([], "USAGE: vigil <subcommand>"),
      (["help"], "USAGE: vigil <subcommand>"),
    ]
    for (arguments, usage) in helps {
      let help = try await server.run(arguments)
      #expect(help.end == .exited(0), "\(arguments): \(help.stderr)")
      #expect(help.stdout.contains(usage), "\(arguments): \(help.stdout)")
    }
    let mistake = try await server.run(["project", "create"])
    #expect(
      mistake.stderr.contains("Usage: vigil-admin project create <slug>"), "\(mistake.stderr)")
  }
}

/// A flag is a word alone here and a boolean of a request, and each says its own.
@Test func aFlagTakesNoValueInTheCLIAndTrueOrFalseInARequest() async throws {
  try await withServer { server in
    let token = try await createToken(server, "daily-agent")
    let help = try await server.run(["findings", "--help"])
    #expect(
      help.stdout.contains("\n  --all  every finding, whatever its state\n"), "\(help.stdout)")
    let valued = try await server.run(
      ["findings", "--all", "true"], environment: ["VIGIL_TOKEN=\(token)"])
    #expect(valued.end == .exited(2))
    #expect(valued.stderr.contains("\"true\" is not --<parameter>"), "\(valued.stderr)")
    let empty = try await server.send(
      .get, "/api/v1/findings?all=",
      headers: [(name: "Authorization", value: "Bearer \(token)")])
    #expect(
      try errors(empty.body).first?.detail.hasSuffix("whatever its state (true or false)") == true,
      "\(String(decoding: empty.body, as: UTF8.self))")
  }
}

@Test func aToolsAddressIsTakenWithItsLastSlashAndRefusedWhereItIsNone() async throws {
  try await withServer { server in
    let token = "VIGIL_TOKEN=\(try await createToken(server, "daily-agent"))"
    let slashed = try await server.run(
      ["status"], environment: [token, "VIGIL_URL=\(server.url)/"])
    #expect(slashed.end == .exited(0), "\(slashed.stdout) \(slashed.stderr)")
    for (address, words) in [
      ("", "VIGIL_URL is required: the address of vigil's server"),
      ("http://[::1", "VIGIL_URL is http://[::1, not an http or https URL with a host"),
      ("vigil.example.com", "VIGIL_URL is vigil.example.com, not an http or https URL"),
    ] {
      let run = try await server.run(["status"], environment: [token, "VIGIL_URL=\(address)"])
      #expect(run.end == .exited(2), "\(address): \(run.stderr)")
      #expect(run.stderr.contains(words), "\(address): \(run.stderr)")
    }
  }
}

@Test func tokensAreShownOnce() async throws {
  try await withServer { server in
    let secret = try await createToken(server, "daily-agent")
    let list = try await server.run(["token", "list"])
    #expect(list.end == .exited(0))
    #expect(list.stdout.hasPrefix("daily-agent  agent  created "))
    #expect(!list.stdout.contains(secret))
    let journaled = try server.journal().filter { $0.contains(secret) }
    #expect(journaled.isEmpty)
    let asked = try await server.run(["status"], environment: ["VIGIL_TOKEN=\(secret)"])
    #expect(asked.end == .exited(0))
    #expect(try await server.run(["token", "revoke", "daily-agent"]).end == .exited(0))
    let revoked = try await server.run(["status"], environment: ["VIGIL_TOKEN=\(secret)"])
    #expect(revoked.end == .exited(2))
    #expect(try errors(Data(revoked.stdout.utf8)).map(\.code) == ["NOT_AUTHORIZED"])
  }
}

/// A tool's call that an address answers with a redirect goes nowhere it names, though vigil answers there: a POST
/// sent on as a GET elsewhere would be a call nobody made, and the token would go to whatever the answer names.
@Test func aToolsCallThatIsRedirectedIsFollowedNowhere() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let token = try await createToken(server, "daily-agent")
      let location = server.url.absoluteString + "/api/v1/status"
      try await withRedirectingAddress(
        in: folder.appending(path: "redirect"), location: location + "?project=shop"
      ) {
        redirecting, asked in
        let run = try await redirecting.run(
          ["status", "--project", "shop"], environment: ["VIGIL_TOKEN=\(token)"])
        #expect(run.end == .exited(1), "\(run.stderr)")
        // each named without the call's arguments
        #expect(
          run.stderr.contains(
            "/api/v1/status answered 302, a redirect to \"\(location)\", which is not followed"),
          "\(run.stderr)")
        #expect(asked() == ["/api/v1/status?project=shop"])
        let calls = try server.journal().filter { $0.contains(#""msg":"tool""#) }
        #expect(calls.isEmpty, "\(calls)")
      }
    }
  }
}

/// The key is a line of the input, as a program's words are every user's of the machine to read.
@Test func aKeyIsRevokedByItsInput() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    func revoke(_ input: String) throws -> (end: ChildEnd, text: String) {
      try outcome(
        [
          "bash", "-c", "printf '%s' \"$GIVEN\" | \"$1\" key revoke", "bash",
          checkout.appending(path: "server/.build/debug/vigil").path,
        ],
        environment: [
          "GIVEN": input, "DATABASE_PATH": server.folder.appending(path: "vigil.db").path,
          "BLOB_DIR": server.folder.appending(path: "blobs").path,
        ])
    }
    let none = try revoke("")
    #expect(none.end == .exited(2), "\(none.text)")
    #expect(none.text.contains("no key is on the input"), "\(none.text)")
    // one among the words is refused, and neither taken as the key nor said again
    let among = try await server.run(["key", "revoke", key])
    #expect(among.end == .exited(2))
    #expect(among.stderr.contains("takes the key as a line of its input"), "\(among.stderr)")
    #expect(!among.stderr.contains(key), "\(among.stderr)")
    #expect(try await sendRecords(server, key: key, try makeBatch(start: true)).status == 200)

    #expect(!none.text.contains("Type the key"), "\(none.text)")
    let help = try await server.run(["key", "revoke", "--help"])
    #expect(help.stdout.contains("From another machine it is run by `ssh -t`"), "\(help.stdout)")
    // a second key that nobody hears of would go on working
    let other = String(repeating: "f", count: 64)
    for (input, said) in [
      ("\(key)\n\(other)\n", "more than one line of the input holds something"),
      ("\(key)\n\n \(other)", "more than one line of the input holds something"),
      ("\n\(key)\n", "the first line of the input is empty"),
      ("\(key)\(key)\(key)\n", "the input is longer than a key, which has 64 characters"),
      ("\(other)0", "no project has the key that was given, of 65 characters, and a key has 64"),
    ] {
      let refused = try revoke(input)
      #expect(refused.end == .exited(2), "\(refused.text)")
      #expect(refused.text.contains(said), "\(refused.text)")
      #expect(refused.text.contains("Nothing was revoked"), "\(refused.text)")
      #expect(!refused.text.contains(key), "\(refused.text)")
      #expect(!refused.text.contains(other), "\(refused.text)")
    }
    #expect(try await sendRecords(server, key: key, try makeBatch(start: true)).status == 200)
    let revoked = try revoke("  \(key) \r\n\n")
    #expect(revoked.end == .exited(0), "\(revoked.text)")
    #expect(try await sendRecords(server, key: key, try makeBatch(start: true)).status == 401)
  }
}

/// An input with no end is refused by its first page, and is not read into memory.
@Test func anInputWithoutAnEndIsNoKey() throws {
  let ran = try outcome([
    "bash", "-c", #"ulimit -t 20; "$1" key revoke < /dev/zero"#, "bash",
    checkout.appending(path: "server/.build/debug/vigil").path,
  ])
  #expect(ran.end == .exited(2), "\(ran.text)")
  #expect(ran.text.contains("the input is longer than a key"), "\(ran.text)")
}

/// Without a word of its own the command would stand at a terminal as if it hung. The key is taken at its line's end, and
/// Ctrl-D ends the question.
@Test(
  .enabled(if: isLinux, "the terminal is made by util-linux's script, whose words are not macOS's"))
func aKeyIsAskedForAtATerminal() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    func typed(_ given: String) throws -> (end: ChildEnd, text: String) {
      try outcome(
        [
          "bash", "-c",
          // the terminal stays open after what is typed, as a person's does, until the command has ended, or for `hangLimit`
          // where it reads on
          #"""
          { printf "$GIVEN"; for _ in {1..\#(pollsBeforeGivingUp)}; do [ ! -e "$ENDED" ] || break; sleep 0.05; done; } | \
            script --quiet --return --command \
            '"$VIGIL" key revoke; end=$?; : >"$ENDED"; exit $end' /dev/null
          """#,
        ],
        environment: [
          "GIVEN": given,
          "ENDED": server.folder.appending(path: "ended-\(UUID().uuidString)").path,
          "VIGIL": checkout.appending(path: "server/.build/debug/vigil").path,
          "DATABASE_PATH": server.folder.appending(path: "vigil.db").path,
          "BLOB_DIR": server.folder.appending(path: "blobs").path,
        ])
    }
    let ended = try typed(#"\004"#)
    #expect(ended.end == .exited(2), "\(ended.text)")
    #expect(ended.text.contains("no key is on the input"), "\(ended.text)")
    #expect(ended.text.contains("Ctrl-D, and not Ctrl-C, ends this and revokes"), "\(ended.text)")
    // the first hands on what was typed, and the second ends it
    let halfway = try typed(key + #"\004\004"#)
    #expect(halfway.end == .exited(2), "\(halfway.text)")
    #expect(halfway.text.contains("the line was not ended by Enter"), "\(halfway.text)")
    #expect(try await sendRecords(server, key: key, try makeBatch(start: true)).status == 200)

    // what is typed after the line is the shell's
    let ran = try typed(key + #"\nls\n"#)
    #expect(ran.end == .exited(0), "\(ran.text)")
    #expect(ran.text.contains("Type the key to revoke, and then Enter. "), "\(ran.text)")
    #expect(ran.text.contains("vigil-admin key list <project>"), "\(ran.text)")
    #expect(try await sendRecords(server, key: key, try makeBatch(start: true)).status == 401)
  }
}
