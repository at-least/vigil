import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

// The part of a project's calls a second that one address has: server/SPEC.md 6.1. The server's clock stands still, so the calls
// between two of its steps are of one second.

/// `callsPerAddressPerSecond` in Domain.
private let part = 20

private let setting = "CALLER_ADDRESS_HEADER=Vigil-Caller"

/// A batch sent as the proxy hands it on, `callers` the values of its header.
private func send(_ server: Server, key: String, from callers: String..., batch: Data? = nil)
  async throws -> Response
{
  try await server.send(
    .post, "/" + API.SendRecords.path,
    headers: [(name: "Authorization", value: "Bearer \(key)")]
      + callers.map { (name: "Vigil-Caller", value: $0) },
    body: try batch ?? makeBatch(logs: [log(runStartMilliseconds, .info, "a line")]))
}

@Test func oneAddressPastItsPartLeavesTheProjectsCallsToTheOthers() async throws {
  try await withFolder { folder in
    try await withServer(in: folder, environment: [setting]) { server in
      let key = try await createProject(server, "shop")
      // more calls of the one than the project has in a second
      for number in 1...220 {
        let flood = try await send(server, key: key, from: "203.0.113.7", batch: Data("{}".utf8))
        #expect(flood.status == (number <= part ? 400 : 429), "\(number)")
        if number % 20 == 0 {
          #expect(try await send(server, key: key, from: "198.51.100.4").status == 200, "\(number)")
        }
      }
      let refused = try await send(server, key: key, from: "203.0.113.7")
      #expect(refused.status == 429)
      #expect(refused.header("Retry-After") == "1")
      #expect(refused.body.range(of: Data(#""retry_after_seconds":1"#.utf8)) != nil)
      let told = try errors(refused.body)
      #expect(told.map(\.code) == ["BUSY"])
      #expect(
        told.map(\.detail) == [
          "past 20 calls a second from one address, its part of what this project's app keys may make; send again after "
            + "meta.retry_after_seconds"
        ])
      let lines = try server.journal().filter { $0.contains(#""limit":"#) }
      #expect(lines.count == 1, "\(lines)")
      for words in [
        #""msg":"ingest: refused""#, #""project":"shop""#, #""key":"app""#, #""limit":20"#,
        "past the part of the requests a second that one address has",
      ] {
        #expect(lines.first?.contains(words) == true, "\(lines)")
      }
      try server.clock.advance(seconds: 1)
      #expect(try await send(server, key: key, from: "203.0.113.7").status == 200)
    }
  }
}

/// All that vigil keeps and says of calls that were stored, refused past the part and named wrongly, its libraries' records too:
/// no address of a caller is in it, however it is written.
@Test func noAddressOfACallerIsInTheJournalTheDatabaseOrAnAnswer() async throws {
  try await withFolder { folder in
    try await withServer(in: folder, environment: [setting, "LOG_LEVEL=trace"]) { server in
      let key = try await createProject(server, "shop")
      var answers = Data()
      for caller in ["203.0.113.77", "2001:db8:51:77::9"] {
        for number in 1...(part + 2) {
          let answer = try await send(server, key: key, from: caller)
          #expect(answer.status == (number <= part ? 200 : 429))
          answers += answer.body
        }
      }
      for callers in [["203.0.113.77:443"], ["203.0.113.77", "203.0.113.77"]] {
        let answer = try await server.send(
          .post, "/" + API.SendRecords.path,
          headers: [(name: "Authorization", value: "Bearer \(key)")]
            + callers.map { (name: "Vigil-Caller", value: $0) }, body: Data("{}".utf8))
        #expect(answer.status == 400)
        answers += answer.body
      }
      try server.askToStop()
      #expect(try await server.end() == .exited(0))

      var kept = ["answers": answers]
      for file in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
        // a folder has no contents
        kept[file] = FileManager.default.contents(atPath: folder.appending(path: file).path)
      }
      // the files are those that the calls wrote
      #expect(kept["vigil.db"]?.range(of: Data("a line".utf8)) != nil)
      #expect(kept["serve.out"]?.range(of: Data(#""limit":20"#.utf8)) != nil)
      #expect(kept["serve.out"]?.range(of: Data(#""found":"noAddress""#.utf8)) != nil)
      // as text, and the /64's eight bytes; an IPv4 address's four may stand in any file by chance
      let written = [
        Data("203.0.113".utf8), Data("2001:db8".utf8), Data("3405803853".utf8),
        Data([0x20, 0x01, 0x0D, 0xB8, 0x00, 0x51, 0x00, 0x77]),
        Data([0x77, 0x00, 0x51, 0x00, 0xB8, 0x0D, 0x01, 0x20]),
      ]
      for (file, bytes) in kept {
        for text in written {
          #expect(
            bytes.range(of: text) == nil, "\(file) has \(String(decoding: text, as: UTF8.self))")
        }
      }
    }
  }
}

/// The proxy that does not name a call's address: such calls share one part, and the journal has a line a second of each way,
/// which says how many and not what was sent.
@Test func callsWhoseAddressTheProxyDoesNotNameShareOnePartAndTheJournalSaysSo() async throws {
  try await withFolder { folder in
    try await withServer(in: folder, environment: [setting]) { server in
      let key = try await createProject(server, "shop")
      for number in 1...part {
        let answer: Response
        switch number % 3 {
        case 0: answer = try await send(server, key: key)
        case 1:
          answer = try await send(server, key: key, from: "203.0.113.\(number)", "203.0.113.1")
        default: answer = try await send(server, key: key, from: "rubbish \(number)")
        }
        #expect(answer.status == 200)
      }
      let refused = try await send(server, key: key, from: "more rubbish")
      #expect(refused.status == 429)
      let told = try errors(refused.body)
      #expect(
        told.map(\.detail) == [
          "past 20 calls a second from all callers together whose address the proxy in front of vigil did not name, who share the "
            + "part that one address has of what this project's app keys may make; send again after meta.retry_after_seconds"
        ])
      let past = try server.journal().filter { $0.contains(#""limit":20"#) }
      #expect(past.count == 1, "\(past)")
      #expect(
        past.first?.contains(
          "which all callers share whose address the proxy in front did not name: the lines `ingest: caller's address not named` say"
        )
          == true, "\(past)")
      #expect(try await send(server, key: key, from: "203.0.113.7").status == 200)
      let msg = #""msg":"ingest: caller's address not named""#
      let atOnce = try server.journal().filter { $0.contains(msg) }
      // with fewer, the wait below would end at its limit alone
      try #require(atOnce.count == 3, "\(atOnce)")
      try server.clock.advance(seconds: 1)
      try await waitForJournal(server, msg, count: 6)
      let lines = try server.journal().filter { $0.contains(msg) }
      // 6, 7 and 8 of the three ways, one of each said at once
      for (found, calls) in [("missing", 5), ("moreThanOnce", 6), ("noAddress", 7)] {
        let own = lines.filter { $0.contains(#""found":"\#(found)""#) }
        #expect(own.count == 2, "\(lines)")
        #expect(own.first?.contains(#""calls":1,"#) == true, "\(own)")
        #expect(own.last?.contains(#""calls":\#(calls),"#) == true, "\(own)")
      }
      for line in lines {
        #expect(line.contains(#""header":"Vigil-Caller""#), "\(line)")
        #expect(line.contains(#""level":"warning""#), "\(line)")
        #expect(!line.contains("rubbish"), "\(line)")
      }
    }
  }
}

@Test func withoutTheSettingCallsAreCountedByProjectAloneAndTheStartSaysSo() async throws {
  let msg = #""msg":"serve: calls counted by project alone""#
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let said = try server.journal().filter { $0.contains(msg) }
      #expect(said.count == 1, "\(said)")
      let key = try await createProject(server, "shop")
      for _ in 0...part {
        #expect(try await send(server, key: key, from: "203.0.113.7").status == 200)
      }
    }
    try await withServer(in: folder, clockOffsetSeconds: 60, environment: [setting]) { server in
      let said = try server.journal().filter { $0.contains(msg) }
      #expect(said.isEmpty)
    }
  }
}
