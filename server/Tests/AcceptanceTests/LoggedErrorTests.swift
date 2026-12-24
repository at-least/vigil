import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// An error the app logged at a Swift site of its own, as the SDK sends it the first time a launch logs one there.
func loggedError(_ message: String, line: Int) -> API.LoggedError {
  API.LoggedError(
    at: at(runStartMilliseconds - 30_000), severity: .error, message: message, count: 1,
    site: .swift(API.SwiftSite(fileID: "Shop/Checkout.swift", function: "pay(for:)", line: line)))
}

/// 1.0 is quiet; two launches of 2.0 log an error at one site, with other words and on another line after an edit:
/// one group, a logged error, whose new_error finding the deploy's first look opens, whose brief names the site, and
/// which ends no session.
@Test func anErrorTheAppLogsIsAGroupAndOpensNewError() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 4)
    }
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
      let key = try #require(try await keyOf(server))
      try await launches(
        server, key: key, version: "2.0", count: 4,
        logged: [
          loggedError("order 41 failed", line: 12), loggedError("order 97 failed", line: 14),
        ])
    }
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForJournal(server, #""msg":"serve: caught up""#)
      let token = try await createToken(server, "daily-agent")
      let second = try #require(try deploys(server).first)
      #expect(second.version == "2.0")
      #expect(second.findings == [1])
      let groups = try await groups(server, token: token)
      #expect(groups.map(\.outcome) == ["loggedError"])
      #expect(groups.map(\.events) == [2])
      #expect(
        groups.map(\.title) == ["Shop/Checkout.swift pay(for:): order 41 failed"])
      let group = try #require(groups.first?.id)
      let listed = try await reports(server, token: token, group: group).records("reports")
      #expect(try listed.values("report") == ["2", "1"])
      #expect(try await answeredReport(server, token: token, 1).outcome == "loggedError")
      let text = try await brief(server, token: token, "1")
      #expect(text.contains("\n  \"pay(for:) (Shop/Checkout.swift:12)\"\n"), "\(text)")
      #expect(try sessions(server) == (8, 0))
    }
  }
}

/// An install logs an error 40 minutes before its batch arrives (sent once it was back online): the error's sample in
/// its brief shows the lines the install wrote in the 10 minutes before it logged the error, by its own clock, which
/// the 10 minutes before the batch arrived would leave out: its last 15 of them, oldest first, the 20 steps before cut
/// to their last 13, and none of another install's nor one after the error. The other install logs an error of its
/// own with three lines before it: its sample leaves out the one past the 10 minutes.
@Test func aLoggedErrorsSampleShowsItsInstallsLinesBeforeItWasLogged() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 4)
    }
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
      let key = try #require(try await keyOf(server))
      try await launches(server, key: key, version: "2.0", count: 4)
      let loggedAt = runStartMilliseconds + hourSeconds * 1_000 - 40 * 60_000
      try await sendRelease(
        server, key: key, version: "2.0",
        logs: (0..<20).map { log(loggedAt - 9 * 60_000 + Int64($0) * 10_000, .info, "step \($0)") }
          + [
            log(loggedAt - 3 * 60_000, .info, "checkout opened"),
            log(loggedAt, .error, "payment declined offline"),
            log(loggedAt + 60_000, .info, "receipt shown"),
          ],
        logged: [
          API.LoggedError(
            at: at(loggedAt), severity: .error, message: "payment declined offline", count: 1,
            site: .swift(
              API.SwiftSite(fileID: "Shop/Checkout.swift", function: "pay(for:)", line: 12)))
        ],
        install: UUID())
      let otherLoggedAt = loggedAt - 60_000
      try await sendRelease(
        server, key: key, version: "2.0",
        logs: [
          log(otherLoggedAt - 11 * 60_000, .info, "coupon typed"),
          log(otherLoggedAt - 60_000, .info, "coupon checked"),
          log(otherLoggedAt, .error, "coupon refused"),
        ],
        logged: [
          API.LoggedError(
            at: at(otherLoggedAt), severity: .error, message: "coupon refused", count: 1,
            site: .swift(
              API.SwiftSite(fileID: "Shop/Coupon.swift", function: "apply(_:)", line: 30)))
        ],
        install: UUID())
      try await waitForTheWorker(server)
    }
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForJournal(server, #""msg":"serve: caught up""#)
      let token = try await createToken(server, "daily-agent")
      // the payment's group is the first stored, the coupon's the second
      let briefs = [
        try await brief(server, token: token, "1"), try await brief(server, token: token, "2"),
      ]
      let payment = briefs.first { $0.contains("newError of group 1\n") }
      let text = try #require(payment, "\(briefs)")
      #expect(text.contains("before it was logged"), "\(text)")
      #expect(text.contains(#"info "checkout opened""#), "\(text)")
      #expect(text.contains(#"info "step 7""#), "\(text)")
      #expect(text.contains(#"info "step 19""#), "\(text)")
      #expect(!text.contains(#"info "step 6""#), "\(text)")
      #expect(!text.contains("coupon checked"), "\(text)")
      #expect(!text.contains("receipt shown"), "\(text)")
      let coupon = briefs.first { $0.contains("newError of group 2\n") }
      let other = try #require(coupon, "\(briefs)")
      #expect(other.contains(#"info "coupon checked""#), "\(other)")
      #expect(!other.contains("coupon typed"), "\(other)")
    }
  }
}
