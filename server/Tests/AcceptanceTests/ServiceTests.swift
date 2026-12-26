import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

@Test func aServiceIsMadeByItsFirstRecordAndSetByTheAdminAlone() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    try await waitForTheStartPasses(server)
    let none = try await server.run(["service", "list", "shop"])
    #expect(none.stdout.contains("shop has no service yet"), "\(none.stdout)")

    // an Android batch makes the android service, a registration of ios the ios one
    #expect(
      try await sendAppBatch(server, key: key, try appBatch([], launchStart: true)).status == 200)
    try await registerRelease(server, ci: ci, "2.0", [c2], service: "ios")
    let listed = try await server.run(["service", "list", "shop"])
    #expect(
      listed.stdout
        == "android  app  rate 1.0  threshold error\nios  app  rate 1.0  threshold error\n",
      "\(listed.stdout)")

    let set = try await server.run([
      "service", "set", "shop", "android", "--rate", "0.25", "--threshold", "warn", "--budget",
      "sign=in=800", "--budget", "checkout=2000",
    ])
    #expect(set.end == .exited(0), "\(set.stderr)")
    let after = try await server.run(["service", "list", "shop"])
    let android = try #require(after.stdout.split(separator: "\n").first)
    #expect(android.hasPrefix("android  app  rate 0.25 (1.0 taken until "), "\(android)")
    // budgets by name, whatever order they were given in; an operation's name is the app's own words, so a budget
    // splits at its last =
    #expect(
      android.hasSuffix("threshold warn  budget checkout=2000ms  budget sign=in=800ms"),
      "\(android)")

    let refusals: [([String], String)] = [
      (["service", "set", "shop", "web", "--rate", "0.5"], "shop has no service named web"),
      (["service", "set", "shop", "android"], "nothing to set"),
      (["service", "set", "nope", "android", "--rate", "0.5"], "no project is named nope"),
      (["service", "set", "shop", "android", "--rate", "0"], "--rate"),
      (["service", "set", "shop", "android", "--rate", "1.5"], "--rate"),
      (
        ["service", "set", "shop", "android", "--rate", "1e-19"],
        "traces that send what is no problem, from 0.000001 (one in 1000000) to 1"
      ),
      (["service", "set", "shop", "android", "--threshold", "loud"], "--threshold"),
      (["service", "set", "shop", "android", "--budget", "checkout"], "--budget"),
      (["service", "set", "shop", "android", "--budget", "checkout=-1"], "--budget"),
    ]
    for (arguments, words) in refusals {
      let run = try await server.run(arguments)
      #expect(run.end == .exited(2), "\(arguments): \(run.stdout)")
      #expect(run.stderr.contains(words), "\(arguments): \(run.stderr)")
    }

    // serve says what another process set, the old settings beside the new
    try await waitForJournal(server, #""msg":"service: set""#)
    let setLine = try server.journal().first { $0.contains(#""msg":"service: set""#) }
    let line = try #require(setLine)
    #expect(line.contains(#""service":"android""#), "\(line)")
    #expect(
      line.contains(#""old":{"budgets":[],"rate":1,"replacedRates":[],"threshold":"error"}"#),
      "\(line)")
    #expect(line.contains(#""rate":0.25"#), "\(line)")
  }
}

@Test func anAppsBatchWithAServerKeyIsRefused() async throws {
  try await withServer { server in
    let appKey = try await createProject(server, "shop")
    // a key is an app's unless named
    let unnamed = try await server.run(["key", "create", "shop"])
    #expect(unnamed.stdout.hasPrefix("app ingest key "), "\(unnamed.stdout)")
    let newestAppKey = try #require(unnamed.stdout.split(separator: " ").dropFirst(3).first)
    #expect(newestAppKey != Substring(appKey))
    let created = try await server.run(["key", "create", "shop", "--kind", "server"])
    #expect(created.stdout.hasPrefix("server ingest key "), "\(created.stdout)")
    let serverKey = try #require(created.stdout.split(separator: " ").dropFirst(3).first)
    let refused = try await sendAppBatch(
      server, key: String(serverKey), try appBatch([], launchStart: true))
    #expect(refused.status == 403)
    let body = String(decoding: refused.body, as: UTF8.self)
    #expect(body.contains("an app's call is refused with"), "\(body)")
    // the journal names the project the key is of
    try await waitForJournal(server, #""msg":"ingest: refused""#)
    let refusedLine = try server.journal().first { $0.contains(#""msg":"ingest: refused""#) }
    let line = try #require(refusedLine)
    #expect(line.contains(#""project":"shop""#), "\(line)")
    let listed = try await server.run(["key", "list", "shop"])
    #expect(listed.stdout.contains("  server  created "), "\(listed.stdout)")
    // the server key, the newest of all, is not the one an app is told to send with
    #expect(
      listed.stdout.contains(
        """
        An app sends with the newest app key:
          iOS:     Vigil.start(url: URL(string: "\(server.url)")!, key: "\(newestAppKey)")
          Android: Vigil.start(context, "\(server.url)", "\(newestAppKey)")

        The newest server key is \(serverKey): a server has it as VIGIL_KEY in its environment, not in its
        code, and runs in Vigil.run with this:
          Vigil.Configuration(
            url: URL(string: "\(server.url)")!, key: ProcessInfo.processInfo.environment["VIGIL_KEY"] ?? "",
            service: "<server's name>", version: "<version>", environment: .production)
        """), "\(listed.stdout)")
    let unaddressed = try await server.run(["key", "list", "shop"], environment: ["PUBLIC_URL="])
    #expect(unaddressed.end == .exited(2), "\(unaddressed.stdout)")
    #expect(unaddressed.stderr.contains("PUBLIC_URL is required"), "\(unaddressed.stderr)")
  }
}

@Test func aReleaseOfNoServiceOfItsKindIsRefused() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    func refusal(_ query: String) async throws -> String {
      let refused = try await server.send(
        .post, "/api/v1/releases?project=shop&\(query)",
        headers: [(name: "Authorization", value: "Bearer \(ci)")], body: Data(c1.utf8))
      #expect(refused.status == 400)
      return String(decoding: refused.body, as: UTF8.self)
    }
    let unknown = try await refusal("service=iOS&version=1&build=1")
    #expect(
      unknown.contains(
        #"service is \"iOS\": an app's release is registered as ios or android, and"#),
      "\(unknown)")
    // a server's release is its version alone
    let withBuild = try await refusal("service=shop-api&version=\(c1)&build=1")
    #expect(
      withBuild.contains("whose release is its version alone: leave build out"), "\(withBuild)")
  }
}
