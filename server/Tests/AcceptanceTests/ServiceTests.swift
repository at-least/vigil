import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// A batch of an app's, one of a server's and a registration each make the service that they name.
@Test func aServiceIsMadeByWhatFirstNamesIt() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    try await waitForTheStartsSweep(server)
    let none = try await server.run(["service", "list", "shop"])
    #expect(none.stdout.contains("shop has no service yet"), "\(none.stdout)")

    let serverKey = try await createServerKey(server, "shop")
    let sent = try [
      await sendAppBatch(server, key: key, try appBatch([], launchStart: true)),
      await sendServerBatch(server, key: serverKey, try serverBatch(textOf: 1)),
    ]
    #expect(sent.map(\.status) == [200, 200])
    try await registerRelease(server, ci: ci, "2.0", [c2], service: "ios")
    let listed = try await server.run(["service", "list", "shop"])
    #expect(listed.stdout == "android  app\nios  app\nshop-api  server\n")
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
