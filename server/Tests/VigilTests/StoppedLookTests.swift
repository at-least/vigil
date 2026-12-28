import Domain
import Foundation
import Testing
import VigilHarness

@testable import Ingest
@testable import Service
@testable import vigil

/// Has the looks made once in a service whose server fell silent, by a database that fails from the minute's look's last transaction
/// on: what fails first is the question whether the hour's look is due.
private func lookWhileTheHoursQuestionFails(in folder: String) async throws {
  let lever = folder + "/database-fails"
  let settings = Settings(environment: [
    "DATABASE_PATH": folder + "/vigil.db", "DATABASE_FAILS_WHILE": lever,
  ])
  _ = try await settings.install()
  try await withService(settings) { service in
    let now = now()
    let (project, _) = try await service.createProject(slug: "shop", now: now)
    let lastSign = now.adding(-600_000_000)
    // the minute's look asks each server that has a process of long silence for those that were replaced, in a transaction, its last
    _ = try await service.ingest(
      PlannedBatch(
        batchID: "b1", service: "shop-api", release: ReleaseName(version: "c1", build: ""),
        counts: true, instance: "i1",
        sender: .server(PlannedProcess(host: "web-1", startedAt: lastSign, stoppedAt: nil)),
        runs: [], reports: [], moreErrors: [], rules: [], leftOut: LeftOut()),
      project: project.id, now: lastSign)
    var transactions = 0
    var looks = LookTimes(at: now)
    await looks.look(service) {
      transactions += 1
      // the minute's first, that of the runs, and that of the server's processes
      if transactions == 3 { try? Data("everything".utf8).write(to: URL(filePath: lever)) }
    }
    try FileManager.default.removeItem(atPath: lever)
  }
}

/// A question whether the hour's look is due that the database fails is told of as that look stopped: the minute's look, which ended,
/// has no line of it, and the hour's never began.
@Test func aFailedQuestionWhetherTheHoursLookIsDueIsToldOf() async throws {
  try await withFolder { folder in
    let ended = await #expect(
      processExitsWith: .success, observing: [\.standardOutputContent]
    ) { [path = folder.path as String] in
      try await lookWhileTheHoursQuestionFails(in: path)
    }
    let lines = String(decoding: ended?.standardOutputContent ?? [], as: UTF8.self)
      .split(separator: "\n").filter { $0.contains(#""msg":"look: "#) }
    #expect(lines.count == 1, "\(lines)")
    #expect(lines.first?.contains(#""msg":"look: stopped""#) == true, "\(lines)")
    #expect(lines.first?.contains(#""look":"hour""#) == true, "\(lines)")
    #expect(lines.first?.contains("DATABASE_FAILS_WHILE") == true, "\(lines)")
  }
}
