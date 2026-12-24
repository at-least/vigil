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
  let said = await withTaskGroup(of: HealthAnswers.Answer.self) { group in
    for _ in 0..<500 {
      group.addTask { await answers.answer(at: start) { await writer.ask() } }
    }
    return await group.reduce(into: [HealthAnswers.Answer]()) { $0.append($1) }
  }
  #expect(await writer.asks == 1)
  #expect(said.count == 500)
  #expect(said.allSatisfy { $0 == said.first })
}

@Test func aFailureStandsForItsSecondAndNoLonger() async {
  let writer = Writer()
  let answers = HealthAnswers()
  func status(after microseconds: Int64) async -> Int {
    Int(await answers.answer(at: start.adding(microseconds)) { await writer.ask() }.status.code)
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
