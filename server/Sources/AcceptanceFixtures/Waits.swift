import Foundation
import VigilHarness

/// Waits until the worker has read every stored report. The last one's journal line comes after its read is stored, so a
/// test that reads the line waits for it (`waitForJournal`).
func waitForTheWorker(_ server: Server) async throws {
  guard try await becomesTrue({ try backlog(server).waiting == 0 })
  else {
    throw HarnessError(
      description: "reports still wait after \(waitedBeforeGivingUp): \(try server.journal())")
  }
}

/// Waits until no report waits and none's read failed: a failed read due again is read by the worker after the start's
/// passes, which do not wait for it.
func waitForTheFailedReads(_ server: Server) async throws {
  guard try await becomesTrue({ try backlog(server) == (0, 0) }) else {
    throw HarnessError(
      description: "a read still fails after \(waitedBeforeGivingUp): \(try server.journal())")
  }
}

/// The reports no worker has read, and those whose read failed, as they are stored: `/health` says them too, but its answer
/// stands for a second of the server's clock, which stands still.
func backlog(_ server: Server) throws -> (waiting: Int, failed: Int) {
  let counts = try command([
    "sqlite3", "-bail", server.folder.appending(path: "vigil.db").path,
    #"SELECT count(*) FILTER (WHERE symbolication = '{"waiting":{}}'), count(next_try_at) FROM reports"#,
  ]).split { !$0.isNumber }.compactMap { Int($0) }
  guard counts.count == 2 else {
    throw HarnessError(description: "the reports' counts are \(counts)")
  }
  return (counts[0], counts[1])
}

/// Waits for `count` journal lines holding `text`.
func waitForJournal(_ server: Server, _ text: String, count: Int = 1) async throws {
  guard try await becomesTrue({ try server.journal().count { $0.contains(text) } >= count }) else {
    throw HarnessError(
      description:
        "fewer than \(count) journal lines hold \(text) after \(waitedBeforeGivingUp): \(try server.journal())"
    )
  }
}

/// Waits until the start's passes ran.
func waitForTheStartPasses(_ server: Server) async throws {
  try await waitForJournal(server, #""msg":"serve: caught up""#)
}
