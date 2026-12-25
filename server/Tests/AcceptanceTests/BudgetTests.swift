import Foundation
import Testing
import VigilHarness
import VigilServerWire
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md 6.3 says what bounds a service's time budgets, and why.

/// The most budgets of a service (`maxOperationNames` in Domain), and the most bytes of their JSON (`maxBudgetsJSONBytes`
/// in Service).
private let mostBudgets = 200
private let mostBytes = 24 << 10

/// What an answer to an app's or a server's batch stays under with as many budgets as a service may have.
private let mostOfAnAnswer = 32 << 10

private func set(_ server: Server, _ service: String, _ arguments: [String]) async throws -> Run {
  try await server.run(["service", "set", "shop", service] + arguments)
}

private func budgets(_ names: [String]) -> [String] {
  names.flatMap { ["--budget", "\($0)=1"] }
}

/// The bytes that the budgets of `names` take of an answer, each 1 ms.
private func jsonBytes(_ names: [String]) throws -> Int {
  try VigilWire.OneRPCWire.json(
    of: names.map { VigilWire.API.OperationBudget(operation: $0, milliseconds: 1) },
    nameOfTheWhole: "the budgets"
  ).count
}

private func heldBudgets(_ server: Server, _ key: String) async throws -> [VigilWire.API
  .OperationBudget]
{
  let answer = try await sendRecords(server, key: key, makeBatch(start: true))
  try #require(answer.status == 200)
  return try JSONDecoder().decode(VigilWire.API.SendRecords.Output.self, from: answer.body).settings
    .budgets
}

/// A set that would leave a service more budgets than it may have is refused whole, says how many there are and what makes
/// room, and one that takes one away beside it is taken.
@Test func aServiceHasAsManyBudgetsAsItHasOperationNames() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    _ = try await heldBudgets(server, key)
    let names = (0..<mostBudgets).map { "operation \($0)" }
    #expect(try await set(server, "android", budgets(names)).end == .exited(0))
    #expect(try await heldBudgets(server, key).count == mostBudgets)

    let refused = try await set(server, "android", ["--rate", "0.5"] + budgets(["one more"]))
    #expect(refused.end == .exited(2), "\(refused.stdout)")
    for word in [
      "\(mostBudgets + 1) time budgets", "\(mostBudgets) of them at the most",
      "--no-budget <operation>", "vigil-admin service list shop",
    ] {
      #expect(refused.stderr.contains(word), "\(word): \(refused.stderr)")
    }
    let listed = try await server.run(["service", "list", "shop"]).stdout
    #expect(listed.contains("android  app  rate 1.0  threshold error"), "\(listed)")
    // one that is held is set anew, as it takes no place more
    #expect(try await set(server, "android", ["--budget", "operation 7=9"]).end == .exited(0))

    let exchanged = try await set(
      server, "android", budgets(["one more"]) + ["--no-budget", "operation 7"])
    #expect(exchanged.end == .exited(0), "\(exchanged.stderr)")
    let held = try await heldBudgets(server, key).map(\.operation)
    let others = names.filter { $0 != "operation 7" }
    #expect(held == (others + ["one more"]).sorted())

    let absent = try await set(server, "android", ["--no-budget", "operation 7"])
    #expect(absent.end == .exited(2), "\(absent.stdout)")
    #expect(
      absent.stderr.contains("android of shop has no time budget of operation 7"),
      "\(absent.stderr)")
  }
}

/// The budgets are bounded by the bytes they take of an answer, each character that JSON writes as an escape by its six:
/// an app's and a server's answer to a batch stay under 32 KB at the bound, and a byte past it is refused.
@Test func aServicesBudgetsTakeABoundedPartOfAnAnswer() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let serverKey = try await createServerKey(server, "shop")
    _ = try await heldBudgets(server, key)
    let path = "/" + VigilServerWire.API.SendServerRecords.path
    func ofAServer() async throws -> Response {
      try await server.send(
        .post, path, headers: [(name: "Authorization", value: "Bearer \(serverKey)")],
        body: serversBatch(textOf: 1))
    }
    #expect(try await ofAServer().status == 200)

    let escaped = (0..<99).map { "\($0) " + String(repeating: "\u{1}", count: 32) }
    let left = try mostBytes - jsonBytes(escaped + [""])
    let names = escaped + [String(repeating: "a", count: left)]
    #expect(try jsonBytes(names) == mostBytes)
    for service in ["android", "shop-api"] {
      let past = try await set(server, service, budgets(escaped + [names[99] + "a"]))
      #expect(past.end == .exited(2), "\(past.stdout)")
      for word in ["take \(mostBytes + 1) bytes", "\(mostBytes) bytes at the most"] {
        #expect(past.stderr.contains(word), "\(word): \(past.stderr)")
      }
      let taken = try await set(server, service, budgets(names))
      #expect(taken.end == .exited(0), "\(taken.stderr)")
    }
    let answers = [
      try await sendRecords(server, key: key, makeBatch(start: true)), try await ofAServer(),
    ]
    for answer in answers {
      #expect(answer.status == 200)
      #expect(answer.body.count > mostBytes)
      #expect(answer.body.count < mostOfAnAnswer, "\(answer.body.count)")
    }
  }
}
