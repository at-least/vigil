import Domain
import Foundation
import Hummingbird
import Journal
import Service

/// `/health`'s newest answer, which stands for a second from when the writer was asked: whoever likes calls `/health` as
/// often as they like, and each ask is a job of the one writer. A call that comes while the writer is asked waits for that
/// ask. `serve` owns the one value.
actor HealthAnswers {
  struct Answer: Equatable {
    var status: HTTPResponse.Status
    var contentType: String
    var body: Data
  }

  private var last: (askedAt: Timestamp, answer: Answer)?
  private var asking: Task<Answer, Never>?

  /// The answer at `now`, by `ask` where none stands. A clock set back asks anew.
  func answer(at now: Timestamp, _ ask: @escaping @Sendable () async -> Answer) async -> Answer {
    if let asking { return await asking.value }
    if let last, (last.askedAt..<last.askedAt.adding(1_000_000)).contains(now) {
      return last.answer
    }
    let task = Task { await ask() }
    asking = task
    let answer = await task.value
    asking = nil
    last = (now, answer)
    return answer
  }
}

extension Routes {
  func health() async -> Response {
    let answer = await healthAnswers.answer(at: clock()) { await askTheWriter() }
    return response(answer.status, contentType: answer.contentType, answer.body)
  }

  /// What `/health` answers of the database now. A failure's one line of the journal is written here, as many calls have
  /// this one answer.
  private func askTheWriter() async -> HealthAnswers.Answer {
    let backlog: (waiting: Int, failed: Int)
    do {
      backlog = try await service.backlog()
    } catch {
      journal(
        Unexpected(
          method: HTTPRequest.Method.get.rawValue, path: "/health", error: String(describing: error)
        ))
      let refusal = APIError(
        status: .serviceUnavailable, code: .serviceUnavailable,
        detail: "the database does not answer; the server's journal has the cause")
      return HealthAnswers.Answer(
        status: refusal.status, contentType: "application/json", body: refusal.body)
    }
    let text =
      "ok, \(backlog.waiting) report\(backlog.waiting == 1 ? "" : "s") waiting"
      + (backlog.failed == 0 ? "" : ", \(backlog.failed) failed") + "\n"
    return HealthAnswers.Answer(
      status: .ok, contentType: "text/plain; charset=utf-8", body: Data(text.utf8))
  }
}
