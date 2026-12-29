import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

// Each number is written here again, as these tests take none of the server's code: one that changes there alone fails its
// test at the limit or a byte past it.

/// The most bytes of a registration's body (`registrationLimitBytes` in HTTP).
private let registrationLimitBytes = 66_000

/// The most commits of a registration (`commitsOfARelease` in Domain).
private let commitsOfARelease = 1_000

/// The most bytes of a request of MCP's (`agentCallLimitBytes` in HTTP).
private let agentCallLimitBytes = 1 << 20

/// `text` with spaces after it, `bytes` in all: JSON takes them.
private func padded(_ text: String, to bytes: Int) -> Data {
  Data((text + String(repeating: " ", count: bytes - text.utf8.count)).utf8)
}

@Test func aRegistrationAtTheLimitIsTakenAndOnePastItIsToldWhatToSend() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    func register(_ body: Data) async throws -> Response {
      try await server.send(
        .post, "/api/v1/releases?project=shop&service=android&version=1&build=1",
        headers: [(name: "Authorization", value: "Bearer \(ci)")], body: body)
    }
    // as many commits as it holds, each a line, and what is left of it in lines that name none
    func lines(_ count: Int) -> Data {
      Data(
        (0..<count).map { number in
          let digits = String(number, radix: 16)
          return String(repeating: "0", count: 40 - digits.count) + digits + "\n"
        }.joined().utf8)
    }
    var commits = lines(commitsOfARelease)
    commits += Data(repeating: UInt8(ascii: "\n"), count: registrationLimitBytes - commits.count)
    let whole = try await register(commits)
    #expect(whole.status == 200)
    #expect(String(decoding: whole.body, as: UTF8.self) == #"{"commits":\#(commitsOfARelease)}"#)
    let past = try await register(commits + Data("\n".utf8))
    #expect(past.status == 400)
    #expect(
      try errors(past.body).map(\.detail) == [
        "the body is past the \(registrationLimitBytes) bytes a registration holds: send git log --format=%H -n 1000, the "
          + "newest first"
      ])
    let oneMore = try await register(lines(commitsOfARelease + 1))
    #expect(oneMore.status == 400)
    #expect(
      try errors(oneMore.body).map(\.detail) == [
        "the body lists more than the 1000 commits of a registration: send git log --format=%H -n 1000, the newest first"
      ])
  }
}

@Test func anMCPRequestAtTheLimitIsReadAndOnePastItIsRefused() async throws {
  try await withServer { server in
    let agent = [
      (name: "Authorization", value: "Bearer \(try await createToken(server, "daily-agent"))")
    ]
    func ping(_ bytes: Int) async throws -> String {
      let answer = try await server.send(
        .post, "/mcp", headers: agent,
        body: padded(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, to: bytes))
      return String(decoding: answer.body, as: UTF8.self)
    }
    #expect(try await ping(agentCallLimitBytes) == #"{"id":1,"jsonrpc":"2.0","result":{}}"#)
    let refused = try await ping(agentCallLimitBytes + 1)
    #expect(
      refused.contains("parse error: an MCP request is at most \(agentCallLimitBytes) bytes"),
      "\(refused)")
  }
}
