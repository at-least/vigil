import Foundation
import Service
import Testing

private let checkout = URL(filePath: #filePath).deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// systemd leaves a service stopped that it started `StartLimitBurst` times in a row: vigil is past such a report first.
@Test func aReportIsGivenUpBeforeSystemdGivesUpVigil() throws {
  let unit = try String(
    contentsOf: checkout.appending(path: "deploy/vigil.service"), encoding: .utf8)
  let burst = try #require(unit.firstMatch(of: /\nStartLimitBurst=(\d+)\n/).flatMap { Int($0.1) })
  #expect(maxUnendedReadings + 1 < burst)
}
