import Foundation
import Testing
import VigilHarness

@testable import AcceptanceFixtures

// Each number is written here again, as these tests take none of the server's code: one that changes there alone fails its
// test at the limit or a byte past it.

/// The most bytes of a registration's body (`registrationLimitBytes` in HTTP).
private let registrationLimitBytes = 4 << 20

/// The most bytes of a verb's body and of a request of MCP's (`agentCallLimitBytes` in HTTP).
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
    let count = registrationLimitBytes / 41
    var commits = Data()
    for number in 0..<count {
      let digits = String(number, radix: 16)
      commits += Data((String(repeating: "a", count: 40 - digits.count) + digits + "\n").utf8)
    }
    commits += Data(repeating: UInt8(ascii: "\n"), count: registrationLimitBytes - commits.count)
    let whole = try await register(commits)
    #expect(whole.status == 200)
    #expect(String(decoding: whole.body, as: UTF8.self) == #"{"commits":\#(count)}"#)
    let past = try await register(commits + Data("\n".utf8))
    #expect(past.status == 400)
    #expect(
      try errors(past.body).map(\.detail) == [
        "the body is past the \(registrationLimitBytes) bytes a registration holds: send git log --format=%H -n 1000, the "
          + "newest first"
      ])
  }
}

@Test func aVerbAndAnMCPRequestAtTheLimitAreReadAndOnePastItIsRefused() async throws {
  try await withServer { server in
    let agent = [
      (name: "Authorization", value: "Bearer \(try await createToken(server, "daily-agent"))")
    ]
    func note(_ bytes: Int) async throws -> (status: Int, detail: String?) {
      let answer = try await server.send(
        .post, "/api/v1/findings/note", headers: agent,
        body: padded(#"{"id":"7","text":"seen"}"#, to: bytes))
      return (answer.status, try errors(answer.body).first?.detail)
    }
    // read, as it says that no finding has the id
    #expect(try await note(agentCallLimitBytes).status == 404)
    let past = try await note(agentCallLimitBytes + 1)
    #expect(past.status == 400)
    #expect(
      past.detail == "the body is past \(agentCallLimitBytes) bytes, more than any note holds")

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
