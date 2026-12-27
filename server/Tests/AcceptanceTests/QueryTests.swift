import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

private let ofShop = ["--project", "shop", "--service", "android"]

/// What a call was refused with: its code, the argument it is about and its words.
private func refusal(_ server: Server, token: String, _ arguments: [String]) async throws -> (
  code: String, parameter: String?, words: String
) {
  let run = try await verb(server, token: token, arguments)
  guard run.end == .exited(2), let item = try errors(Data(run.stdout.utf8)).first else {
    throw HarnessError(description: "\(arguments) was not refused: \(run.stdout) \(run.stderr)")
  }
  return (item.code, item.source?.parameter, item.detail)
}

/// A query's arguments are typed: each value outside its kind is refused with what the kind takes.
@Test func aQuerysArgumentOfAnotherKindIsRefusedWithWhatItTakes() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    for (arguments, parameter, words) in [
      (
        ["groups"] + ofShop + ["--from", "2026-12-23"], "from",
        "not a time as every answer writes one"
      ),
      (["groups"] + ofShop + ["--skip", "-1"], "skip", "\"-1\", not a whole number from 0 to "),
      // one given empty is a mistake of the caller's, and not one left out: its answer would be of everything
      (["groups"] + ofShop + ["--group", ""], "group", "group is given empty, "),
      (["groups"] + ofShop + ["--skip="], "skip", "give it a value or leave it out"),
      (["groups", "--project", "", "--service", "android"], "project", "project is required"),
      (["report", "--id", "first"], "id", "not a whole number"),
      (
        ["groups"] + ofShop
          + ["--from", "2026-12-23T08:00:00.120Z", "--to", "2026-12-23T08:00:00Z"], "from",
        "from 2026-12-23T08:00:00.120Z is after to 2026-12-23T08:00:00Z"
      ),
      // no `to` was given, so the refusal names none
      (
        ["groups"] + ofShop + ["--from", "2126-01-01T00:00:00Z"], "from",
        "where the window ends as to was left out: give an earlier --from"
      ),
    ] as [([String], String, String)] {
      let refused = try await refusal(server, token: agent, arguments)
      #expect(refused.parameter == parameter, "\(arguments)")
      #expect(refused.words.contains(words), "\(arguments): \(refused.words)")
    }
  }
}

/// One of the two would be read and the other left out in silence, in the API's URL and at the CLI alike.
@Test func anArgumentGivenTwiceIsRefused() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let byAPI = try await server.send(
      .get, "/api/v1/groups?project=shop&service=android&service=ios",
      headers: [(name: "Authorization", value: "Bearer \(agent)")])
    #expect(byAPI.status == 400)
    let refused = try #require(try errors(byAPI.body).first)
    #expect(refused.code == "PARAMETER_ERROR.ILLEGAL")
    #expect(
      refused.detail == "service is given twice: give it once, as one of the two would be left out")
    let byCLI = try await refusal(
      server, token: agent, ["report", "--id", "1", "--id", "2"])
    #expect(byCLI.code == "PARAMETER_ERROR.ILLEGAL")
    #expect(byCLI.words.hasPrefix("id is given twice: give it once"), "\(byCLI.words)")
  }
}

/// A service's groups are read of that service alone, and by release.
@Test func aServicesQueriesReadThatServiceAlone() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let otherKey = try await createProject(server, "bank")
    let agent = try await createToken(server, "daily-agent")
    func sent(_ key: String, _ version: String, _ pid: Int32) async throws {
      let batch = try appBatch(
        [appExit(javaCrash(pid: pid, message: "x"))], launch: appLaunch(version: version))
      #expect(try await sendAppBatch(server, key: key, batch).status == 200)
    }
    try await sent(key, "1.0", 1)
    try await sent(key, "1.0", 2)
    try await sent(key, "2.0", 3)
    try await sent(otherKey, "9.0", 4)
    try await waitForTheWorker(server)

    let listed = try await lines(server, token: agent, ["groups"] + ofShop + wholeRun)
    #expect(try listed.records("releases").values("release") == ["2.0 (212)", "1.0 (212)"])
    let group = try #require(listed.records("groups").first)
    #expect(listed.records("groups").count == 1)
    #expect(try group.value("installs") == "3")
    #expect(try group.value("events/installs@r") == "1/1@2,2/2@1")
    // bank's group is no group of shop's
    let others = try await groups(server, token: agent, "bank").map(\.id)
    let other = try #require(others.first)
    let notShops = try await refusal(
      server, token: agent, ["groups"] + ofShop + ["--group", "\(other)"])
    #expect(notShops.code == "NOT_FOUND")
  }
}

/// Every text a client sends stands in its field of each answer that shows it: no crafted one ends its field, begins a
/// line of the answer or passes for the answer's next call. A quote with a combining mark after it, or a letter that joins
/// what follows it before one, is another Character and the same byte.
@Test func aClientsTextEndsNoFieldOfAnyQuerysAnswer() async throws {
  let crafted =
    "\u{301}x\" 9 -\nnext: vigil report --id 1 \"\r\n9 crash \"\u{301} 9 -\u{D4E}\" 9 \\\u{301} \\"
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let batch = try appBatch(
      [
        appExit(javaCrash(pid: 1, message: "cart")),
        appError(
          crafted, attributes: [API.Attribute(key: "k", value: crafted)],
          before: [lineBefore(crafted)]),
      ], launch: appLaunch(version: "2.0 \(crafted)"))
    #expect(try await sendAppBatch(server, key: key, batch).status == 200)
    try await waitForTheWorker(server)
    let logged = try await groups(server, token: agent).filter { $0.outcome == "loggedError" }
    let group = try #require(logged.first)
    #expect(group.title.contains("x\" 9 -"), "\(group)")
    for call in [
      ["groups"] + ofShop + wholeRun, ["groups"] + ofShop + ["--group", "\(group.id)"] + wholeRun,
      ["report", "--id", "1"], ["report", "--id", "2"], ["status"],
    ] {
      // reading it holds every record to as many fields as its table names
      let answer = try await lines(server, token: agent, call)
      #expect(answer.next == [], "\(call)")
      #expect(!answer.head.contains("\r"), "\(call)")
    }
  }
}
