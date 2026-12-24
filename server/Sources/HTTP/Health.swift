import Domain
import Foundation
import Hummingbird
import Journal
import Service

/// The most calls of `/health` that wait at once for the writer, or for a reader that is free to look for the database's
/// files, each of which holds a connection: a few times what the box's check and those who look at it have under way. A
/// guess, measured on no box.
let mostWaitingForHealth = 16

/// `/health`'s newest answer, which stands for a second from when the writer was asked: whoever likes calls `/health` as
/// often as they like, and each ask is a job of the one writer. A call that comes while the writer is asked waits for that
/// ask, as many as `mostWaitingForHealth`. `serve` owns the one value.
actor HealthAnswers {
  struct Answer: Equatable {
    var status: HTTPResponse.Status
    var contentType: String
    var body: Data
  }

  private var last: (askedAt: Timestamp, answer: Answer)?
  private var asking: Task<Answer, Never>?
  private var waiting = 0

  /// The answer at `now`, by `ask` where none stands, and nil where as many wait for one as may. A clock set back asks anew.
  func answer(at now: Timestamp, _ ask: @escaping @Sendable () async -> Answer) async -> Answer? {
    if asking == nil, let last, (last.askedAt..<last.askedAt.adding(1_000_000)).contains(now) {
      return last.answer
    }
    guard waiting < mostWaitingForHealth else { return nil }
    waiting += 1
    defer { waiting -= 1 }
    if let asking { return await asking.value }
    let task = Task { await ask() }
    asking = task
    let answer = await task.value
    asking = nil
    last = (now, answer)
    return answer
  }
}

extension Routes {
  func health() async throws(APIError) -> Response {
    guard let answer = await healthAnswers.answer(at: clock(), { await askTheWriter() }) else {
      throw APIError(
        status: .tooManyRequests, code: .busy,
        detail:
          "the server answers, and \(mostWaitingForHealth) calls of /health wait for its database: for its writer, which "
          + "is at another write, or for one of its readers, which are all at long reads; ask again after "
          + "meta.retry_after_seconds",
        retryAfterSeconds: 1, isAStrangers: true)
    }
    return response(answer.status, contentType: answer.contentType, answer.body)
  }

  /// What `/health` answers of the database now. It waits for the writes before it, and first for a reader that is free
  /// (`Store.lookForItsFiles`), which four slow reads of agents keep it from for `queryTimeLimit` at the most. A failure's one
  /// line of the journal is written here, as many calls have this one answer.
  private func askTheWriter() async -> HealthAnswers.Answer {
    let backlog: (waiting: Int, failed: Int)
    do {
      backlog = try await service.backlog()
    } catch let lost as DatabaseLost {
      let refusal = APIError(lost)
      return HealthAnswers.Answer(
        status: refusal.status, contentType: "application/json", body: refusal.body)
    } catch {
      journal(
        Unexpected(
          method: HTTPRequest.Method.get.rawValue, path: CallersText("/health"),
          error: String(describing: error)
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
