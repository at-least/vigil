import Domain
import Foundation
import HTTPTypes
import Testing

@testable import HTTP

/// The writer as `HealthAnswers` asks it: how often, and what it says next.
private actor Writer {
  var asks = 0
  var isAnswering = true

  func fail() { isAnswering = false }

  func ask() -> HealthAnswers.Answer {
    asks += 1
    return HealthAnswers.Answer(
      status: isAnswering ? .ok : .serviceUnavailable, contentType: "text/plain",
      body: Data("\(asks)".utf8))
  }
}

private let start = Timestamp(rawValue: 1_700_000_000_000_000)

@Test func theWriterIsAskedOnceForAllTheCallsOfASecond() async {
  let writer = Writer()
  let answers = HealthAnswers()
  let said = await withTaskGroup(of: HealthAnswers.Answer?.self) { group in
    for _ in 0..<mostWaitingForHealth {
      group.addTask { await answers.answer(at: start) { await writer.ask() } }
    }
    return await group.reduce(into: [HealthAnswers.Answer?]()) { $0.append($1) }
  }
  #expect(await writer.asks == 1)
  #expect(said.count == mostWaitingForHealth)
  #expect(said.first != .some(nil))
  #expect(said.allSatisfy { $0 == said.first })
  // the answer is used again within its second, by one call after another, more of them than may wait
  for _ in 0...mostWaitingForHealth {
    #expect(await answers.answer(at: start) { await writer.ask() } == said.first)
  }
}

/// A writer that does not return, as one behind a long write: as many calls wait for it as may, and the one past them is
/// answered at once. Once it returned they have its answer, and the next call asks again.
@Test(.timeLimit(.minutes(10))) func aCallPastThoseThatWaitForTheWriterIsAnsweredWhileTheyWait()
  async
{
  let writer = Writer()
  let answers = HealthAnswers()
  let (returns, writerReturns) = AsyncStream.makeStream(of: Void.self)
  // the time limit's end lets the writer return: were there no most, each call would wait and the test never end
  await withTaskCancellationHandler {
    await withTaskGroup(of: HealthAnswers.Answer?.self) { group in
      for _ in 0...mostWaitingForHealth {
        group.addTask {
          await answers.answer(at: start) {
            for await _ in returns {}
            return await writer.ask()
          }
        }
      }
      #expect(await group.next() == .some(nil))
      #expect(await writer.asks == 0)
      writerReturns.finish()
      let said = await group.reduce(into: [HealthAnswers.Answer?]()) { $0.append($1) }
      let statuses = said.map { $0?.status }
      #expect(statuses == Array(repeating: .ok, count: mostWaitingForHealth))
    }
  } onCancel: {
    writerReturns.finish()
  }
  #expect(await writer.asks == 1)
  #expect(await answers.answer(at: start.adding(1_000_000)) { await writer.ask() } != nil)
  #expect(await writer.asks == 2)
}

@Test func aFailureStandsForItsSecondAndNoLonger() async {
  let writer = Writer()
  let answers = HealthAnswers()
  func status(after microseconds: Int64) async -> Int? {
    let answer = await answers.answer(at: start.adding(microseconds)) { await writer.ask() }
    return (answer?.status.code).map { Int($0) }
  }
  #expect(await status(after: 0) == 200)
  await writer.fail()
  #expect(await status(after: 999_999) == 200)
  #expect(await status(after: 1_000_000) == 503)
  #expect(await status(after: 1_999_999) == 503)
  #expect(await writer.asks == 2)
  // a clock set back
  #expect(await status(after: -1) == 503)
  #expect(await writer.asks == 3)
}
