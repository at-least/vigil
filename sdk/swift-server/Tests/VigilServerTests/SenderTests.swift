import AsyncHTTPClient
import Foundation
import Synchronization
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// A vigil that answers each batch by what a test scripts, and keeps what it was sent.
private final class ScriptedVigil: BatchTransport {
  struct Unreachable: Error, CustomStringConvertible {
    var description: String { "connection refused" }
  }

  /// To a batch; nil once the script is through, for a batch stored.
  enum Answer: Sendable {
    case unreachable
    case status(Int, body: String, retryAfter: Int? = nil)
  }

  private struct State {
    var script: [Answer]
    var batches: [API.SendServerBatch.Input] = []
    var retryAfterSeconds: Int?
  }

  private let state: Mutex<State>

  init(_ script: [Answer] = []) {
    state = Mutex(State(script: script))
  }

  var batches: [API.SendServerBatch.Input] { state.withLock { $0.batches } }
  var records: [API.ServerSent] { batches.flatMap(\.records) }
  var retryAfterSeconds: Int? { state.withLock { $0.retryAfterSeconds } }

  func send(_ request: OneRPCRequest) async throws(Unreachable) -> OneRPCResponse {
    guard request.path == API.SendServerBatch.path,
      let batch = try? JSONDecoder().decode(
        API.SendServerBatch.Input.self, from: request.body ?? Data())
    else { return OneRPCResponse(status: 400, body: Data("no batch".utf8)) }
    let scripted = state.withLock {
      $0.batches.append(batch)
      $0.retryAfterSeconds = nil
      let answer = $0.script.isEmpty ? nil : $0.script.removeFirst()
      if case .status(_, _, let seconds) = answer { $0.retryAfterSeconds = seconds }
      return answer
    }
    switch scripted {
    case .unreachable: throw Unreachable()
    case .status(let status, let body, _):
      return OneRPCResponse(status: status, body: Data(body.utf8))
    case nil:
      guard
        let body = try? JSONEncoder().encode(API.SendServerBatch.Output(batchID: batch.batchID))
      else { throw Unreachable() }
      return OneRPCResponse(status: 200, body: body)
    }
  }
}

extension API.SendServerBatch.Input {
  /// The same but for its time, which each try has its own of.
  fileprivate func isTheSame(as other: Self) -> Bool {
    batchID == other.batchID && process == other.process && records == other.records
  }

  fileprivate var names: [String] { records.operations.map(\.name) }
}

private let process = API.ServerProcessRun(
  service: shop, version: "0c9e01", environment: .production,
  instance: "2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b", host: "web-1",
  startedAt: Date(timeIntervalSince1970: 1_765_400_000))

private func makeSender(
  _ recorder: Recorder, _ vigil: ScriptedVigil, _ said: Said = Said()
) -> Sender<ScriptedVigil> {
  Sender(
    recorder: recorder, process: process, address: "http://vigil.test", transport: vigil,
    say: { said.say($0) })
}

/// The error body every route of vigil's answers.
private func refusal(_ detail: String) -> String {
  #"{"errors":[{"status":"400","code":"BAD","title":"Bad","detail":"\#(detail)"}]}"#
}

@Test func aRoundSendsWhatWaitsAndNothingWhereNothingDoes() async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = ScriptedVigil()
  let sender = makeSender(recorder, vigil)
  await sender.round()
  #expect(vigil.batches.isEmpty, "nothing recorded")
  recorder.request()
  clock.advance(by: sendInterval)
  await sender.round()
  await sender.round()
  #expect(vigil.batches.map(\.names) == [["GET /cart"]])
  #expect(vigil.batches.map(\.process) == [process])
  #expect(vigil.batches.map(\.sentAt) == [clock.date])
}

/// By it vigil knows a process with nothing to say from one that died: five minutes after vigil last answered a batch,
/// and not after the last one recorded.
@Test func whereNothingIsSentForFiveMinutesAnEmptyBatchGoes() async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = ScriptedVigil()
  let sender = makeSender(recorder, vigil)
  func pass(_ time: Duration) async {
    clock.advance(by: time)
    await sender.round()
  }
  await pass(.seconds(299))
  #expect(vigil.batches.isEmpty)
  await pass(.seconds(1))
  #expect(vigil.batches.map(\.records) == [[]])
  await pass(.seconds(100))
  recorder.request()
  await pass(.seconds(5))
  #expect(vigil.batches.count == 2, "what was recorded is a sign of life too")
  await pass(.seconds(299))
  #expect(vigil.batches.count == 2)
  for _ in 0..<3 {
    await pass(.seconds(300))
  }
  #expect(vigil.batches.count == 5)
  #expect(vigil.batches.dropFirst(2).allSatisfy { $0.records.isEmpty })
}

/// A body that returned is a stop that somebody asked for, and one that threw is not: vigil tells the two apart by this
/// record alone, the last of the process's.
@Test func aStopThatWasAskedForIsTheLastRecord() async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = ScriptedVigil()
  recorder.request()
  for n in 0..<6 {
    recorder.log("no stock \(n)", .error)
  }
  await makeSender(recorder, vigil).finish(isAskedFor: true)
  #expect(vigil.batches.count == 1)
  #expect(vigil.records.last == .stopped(API.Stopped(at: clock.date)))
  #expect(vigil.records.stops.count == 1)
  #expect(vigil.records.furtherErrors.map(\.count) == [1], "the minute's counts go before it")
  // with nothing else to say too
  let quiet = ScriptedVigil()
  await makeSender(makeRecorder(clock: clock), quiet).finish(isAskedFor: true)
  #expect(quiet.batches.map(\.records) == [[.stopped(API.Stopped(at: clock.date))]])
}

@Test func aServerThatThrewTellsNoStop() async {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil()
  let said = Said()
  recorder.request()
  await makeSender(recorder, vigil, said).finish(isAskedFor: false)
  #expect(vigil.batches.map(\.names) == [["GET /cart"]])
  #expect(vigil.records.stops.isEmpty)
  let quiet = ScriptedVigil()
  await makeSender(makeRecorder(), quiet, said).finish(isAskedFor: false)
  #expect(quiet.batches.isEmpty)
  #expect(said.all.isEmpty)
}

/// A batch of the round before, whose answer never came, goes first, and the stop behind it.
@Test func aStopIsToldBehindTheBatchThatWasLeft() async {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil([.unreachable])
  let sender = makeSender(recorder, vigil)
  recorder.request("first")
  await sender.round()
  await sender.finish(isAskedFor: true)
  #expect(vigil.batches.map(\.names) == [["first"], ["first"], []])
  #expect(vigil.batches[1].isTheSame(as: vigil.batches[0]))
  #expect(vigil.batches[2].records.stops.count == 1)
}

/// However the network treats them: vigil stores a batch once by its id, so what it counts is what the batches of
/// different ids hold.
@Test func everyRequestOfTenThousandIsSentOnce() async throws {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  // each answer lost behind a batch that vigil may have stored, and a refusal to take more for now
  let vigil = ScriptedVigil([
    .unreachable, .status(503, body: ""), .status(200, body: "<html>"),
    .status(429, body: refusal("slow")),
  ])
  let sender = makeSender(recorder, vigil)
  await withTaskGroup(of: Void.self) { group in
    for part in 0..<10 {
      group.addTask {
        for n in 0..<1_000 {
          recorder.request("\(part) \(n)")
        }
      }
    }
  }
  for _ in 0..<10 {
    await sender.round()
    clock.advance(by: maxBackoff)
  }
  await sender.finish(isAskedFor: true)
  // lookup: a batch sent again is the first of its id
  let stored = Dictionary(vigil.batches.map { ($0.batchID, $0.records) }) { first, _ in first }
  let requests = stored.values.flatMap(\.operations)
  #expect(requests.count == 10_000)
  #expect(Set(requests.map(\.name)).count == 10_000)
  #expect(Set(requests.map(\.spanID)).count == 10_000)
  #expect(vigil.batches.count > stored.count)
  #expect(vigil.records.dropped.isEmpty)
}

/// vigil sees such a server as one with no traffic, so it is told on standard error, once, a minute after its start. One
/// that is set up is not, however quiet.
@Test(
  arguments: [[], [.logging], [.tracing], [.logging, .tracing]] as [Set<Bootstrap>], [false, true])
func aServerThatForgotABootstrapIsToldAfterAMinute(_ made: Set<Bootstrap>, records: Bool) async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = Vigil(recorder: recorder)
  if made.contains(.logging) { _ = vigil.logHandler }
  if made.contains(.tracing) { _ = vigil.tracer }
  let said = Said()
  let sender = makeSender(recorder, ScriptedVigil(), said)
  if records {
    // a line that is no error, which no batch holds
    recorder.log("asked")
  }
  clock.advance(by: bootstrapWait - .seconds(1))
  await sender.round()
  #expect(said.all.isEmpty, "the server may start for as long")
  for _ in 0..<3 {
    clock.advance(by: .seconds(1))
    await sender.round()
  }
  let missing = records ? [] : Bootstrap.allCases.filter { !made.contains($0) }
  #expect(said.all.count == (missing.isEmpty ? 0 : 1))
  for bootstrap in Bootstrap.allCases {
    #expect((said.all.first ?? "").contains(bootstrap.call) == missing.contains(bootstrap))
  }
}

/// Under its own id, which vigil stores once, whatever kept it from an answer, and by the machine's clock at each try;
/// and said once a streak.
@Test func aBatchNotStoredIsSentAgainAsItWas() async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = ScriptedVigil([
    .unreachable, .status(500, body: refusal("the database")),
    .status(429, body: refusal("slow")),
    .status(200, body: "<html>Sign in to the network</html>"),
    .status(200, body: #"{"batchID":"another"}"#),
  ])
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request("first")
  var times: [Date] = []
  for _ in 0..<5 {
    times.append(clock.date)
    await sender.round()
    recorder.request("later")
    clock.advance(by: maxBackoff)
  }
  #expect(vigil.batches.count == 5)
  #expect(vigil.batches.allSatisfy { $0.isTheSame(as: vigil.batches[0]) })
  #expect(vigil.batches.map(\.sentAt) == times)
  await sender.round()
  #expect(vigil.batches.count == 7, "the batch, and what came meanwhile")
  #expect(vigil.batches[5].isTheSame(as: vigil.batches[0]))
  #expect(vigil.batches[6].names == Array(repeating: "later", count: 5))
  #expect(
    said.all == [
      "could not send to http://vigil.test, will try again: connection refused",
      "vigil answers again",
    ])
}

/// A 429 and a 503 say when vigil takes more, which is past the wait of the SDK's own; no other status says so, and one
/// that names a shorter time than that wait shortens it for nobody.
@Test(
  arguments: [
    (429, 1_800, 1_800), (503, 90, 90), (503, 2, 5), (500, 90, 5), (429, nil, 5), (429, -7, 5),
    (429, 10_000_000, 86_400),
  ] as [(Int, Int?, Int)])
func theNextTryIsAfterTheTimeThatAnAnswerNames(_ status: Int, _ named: Int?, _ wanted: Int) async {
  for body in [refusal("slow"), "a proxy's"] {
    let clock = Clock()
    let recorder = makeRecorder(clock: clock)
    let vigil = ScriptedVigil([.status(status, body: body, retryAfter: named)])
    let sender = makeSender(recorder, vigil)
    recorder.request()
    await sender.round()
    clock.advance(by: .seconds(wanted - 1))
    await sender.round()
    #expect(vigil.batches.count == 1)
    clock.advance(by: .seconds(1))
    await sender.round()
    #expect(vigil.batches.count == 2)
  }
}

/// A page of a proxy's, or JSON of some other shape, is no word of vigil's on a batch, whatever its status: dropped for it,
/// one batch after another would empty the queue while such a proxy stands.
@Test(arguments: [
  ("<html>Bad Request</html>", "<html>Bad Request</html>"), ("", "an empty body"),
  (#"{"error":"bad host"}"#, #"{"error":"bad host"}"#),
]) func a400ThatIsNotVigilsIsLater(_ body: String, said words: String) async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = ScriptedVigil([.status(400, body: body)])
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request()
  for _ in 0..<2 {
    await sender.round()
    clock.advance(by: maxBackoff)
  }
  #expect(vigil.batches.count == 2, "the batch, and the same again")
  #expect(vigil.batches[1].isTheSame(as: vigil.batches[0]))
  #expect(
    said.all == [
      "could not send to http://vigil.test, will try again: http 400: not vigil's answer: " + words,
      "vigil answers again",
    ])
}

/// What answers "later" for good costs a server no more memory than the queue's bound, the batch that is sent again and
/// again among it: the oldest that waits goes, and is counted once vigil answers.
@Test func aQueueThatNeverGoesIsHeldToItsBound() async {
  let clock = Clock()
  let limit = 20_000
  let recorder = makeRecorder(clock: clock, queueLimit: limit)
  let page = ScriptedVigil.Answer.status(400, body: "<html>Bad Request</html>")
  let vigil = ScriptedVigil(Array(repeating: page, count: 50))
  let sender = makeSender(recorder, vigil)
  var most = 0
  for number in 0..<50 {
    recorder.request("\(number) ")
    await sender.round()
    most = max(most, recorder.with { recording, _ in recording.queue.bytes })
    clock.advance(by: maxBackoff)
  }
  #expect(vigil.batches.count == 50)
  #expect(vigil.batches.allSatisfy { $0.isTheSame(as: vigil.batches[0]) })
  #expect(most <= limit)
  #expect(most > limit / 2)
  await sender.round()
  let kept = vigil.batches.dropFirst(51).flatMap(\.records)
  #expect(kept.operations.last?.name == "49 ", "the newest are kept")
  #expect(kept.dropped.map(\.what) == [.records])
  #expect(kept.dropped.map(\.count) == [49 - kept.operations.count])
}

/// vigil answered in between, if only to refuse, so the second failure is news, and waits as a first one does.
@Test func aFailureAfterAnAnswerIsAStreakOfItsOwn() async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = ScriptedVigil([
    .unreachable, .unreachable, .status(400, body: refusal("no such field")), .unreachable,
  ])
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  let failure = "could not send to http://vigil.test, will try again: connection refused"
  recorder.request("refused")
  for _ in 0..<3 {
    await sender.round()
    clock.advance(by: maxBackoff)
  }
  #expect(
    said.all == [
      failure, "vigil refused a batch, which is dropped: no such field (1 refused since the start)",
      "vigil answers again",
    ])
  recorder.request("unreachable")
  await sender.round()
  #expect(said.all.last == failure)
  clock.advance(by: sendInterval)
  await sender.round()
  #expect(vigil.batches.count == 5, "after a first failure's wait")
  #expect(said.all.last == "vigil answers again")
}

/// Else a server that records without a pause sends without one: a batch, and a write of vigil's, for each few records.
@Test func aRoundLeavesWhatIsRecordedWhileItSendsToTheNext() async {
  /// A vigil that stores each batch, during whose sending the server ends a request.
  struct BusyVigil: BatchTransport {
    let recorder: Recorder
    let vigil: ScriptedVigil
    var retryAfterSeconds: Int? { nil }
    func send(_ request: OneRPCRequest) async throws(ScriptedVigil.Unreachable) -> OneRPCResponse {
      if vigil.batches.count < 10 {
        recorder.request("meanwhile")
      }
      return try await vigil.send(request)
    }
  }
  let recorder = makeRecorder()
  let vigil = ScriptedVigil()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: BusyVigil(recorder: recorder, vigil: vigil),
    say: { _ in })
  recorder.request("before")
  await sender.round()
  #expect(vigil.batches.map { $0.names } == [["before"]])
  await sender.round()
  #expect(vigil.batches.last?.names == ["meanwhile"])
  #expect(vigil.batches.count == 2)
}

@Test func theWaitAfterAFailureDoublesToItsMost() async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = ScriptedVigil(Array(repeating: .unreachable, count: 9))
  let sender = makeSender(recorder, vigil)
  recorder.request()
  var waits: [Int] = []
  for _ in 0..<7 {
    let sent = vigil.batches.count
    var waited = 0
    while vigil.batches.count == sent {
      await sender.round()
      if vigil.batches.count == sent {
        clock.advance(by: .seconds(1))
        waited += 1
      }
    }
    waits.append(waited)
  }
  #expect(waits == [0, 5, 10, 20, 40, 60, 60])
}

/// What answers at vigil's address may be anything, and one Character of its words any number of bytes: a line on standard
/// error holds as few of an answer's as of a page's.
@Test func anAnswersWordsAreSaidWithinTheirBytes() async throws {
  let marks = marked("a")
  let named = String(
    decoding: try JSONEncoder().encode(
      API.SendServerBatch.Output(batchID: marks)), as: UTF8.self)
  for (answer, start) in [
    (.status(500, body: refusal(marks)), "will try again: http 500: a"),
    (.status(502, body: marks), "will try again: http 502: not vigil's answer: a"),
    (.status(200, body: named), "not vigil's answer: it names the batch \"a"),
    (.status(400, body: refusal(marks)), "vigil refused a batch, which is dropped: a"),
  ] as [(ScriptedVigil.Answer, String)] {
    let recorder = makeRecorder()
    let vigil = ScriptedVigil([answer])
    let said = Said()
    let sender = makeSender(recorder, vigil, said)
    recorder.request()
    await sender.round()
    let line = try #require(said.all.first)
    #expect(line.unicodeScalars.contains(start.unicodeScalars), "\(line.prefix(120))")
    // the words of the SDK's own beside the answer's
    #expect(line.utf8.count <= maxReasonBytes + 120, "\(start)")
  }
}

/// A 400 says vigil never stores it, so sending it again would keep every later one back. The next batch counts it, and
/// none goes for that alone, or a vigil that refuses every batch would be sent the next at once.
@Test func aRefusedBatchIsDroppedAndCountedByTheNext() async {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  let vigil = ScriptedVigil([
    .status(400, body: refusal("no such field")), .status(400, body: refusal("no such name")),
  ])
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request("first")
  await sender.round()
  await sender.round()
  #expect(vigil.batches.count == 1)
  #expect(
    said.all == [
      "vigil refused a batch, which is dropped: no such field (1 refused since the start)"
    ])
  recorder.request("second")
  await sender.round()
  recorder.request("third")
  await sender.round()
  #expect(vigil.batches.map(\.names) == [["first"], ["second"], ["third"]])
  // what the second said was refused with it
  #expect(vigil.batches.map { $0.records.dropped.map(\.count) } == [[], [1], [2]])
  #expect(vigil.records.dropped.allSatisfy { $0.what == .batches && $0.at == clock.date })
}

/// An error body may hold no error: its batch is refused all the same, and said to be with no reason.
@Test func aRefusalThatNamesNoErrorIsSaidToHaveNoDetail() async {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil([.status(400, body: #"{"errors":[]}"#)])
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request()
  await sender.round()
  await sender.round()
  #expect(
    said.all == ["vigil refused a batch, which is dropped: no detail (1 refused since the start)"])
  #expect(vigil.batches.count == 1, "the batch, once")
}

/// vigil's reason names the record's place, so each may be a new one: a vigil that refuses every batch is said to have
/// refused them a few times, however many they are.
@Test func refusalsAreSaidAtEachDoubling() async {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil(
    (0..<100).map { .status(400, body: refusal("records[\($0)] is x")) })
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  for _ in 0..<100 {
    recorder.request()
    await sender.round()
  }
  #expect(vigil.batches.count == 100)
  #expect(
    said.all
      == [1, 2, 4, 8, 16, 32, 64].map {
        "vigil refused a batch, which is dropped: records[\($0 - 1)] is x (\($0) refused since the start)"
      })
}

/// `Vigil.run` has returned, and a server that goes on, or a task it left, records on: nobody sends it, so it is let go.
@Test func whatIsRecordedAfterTheLastSendIsNothing() async {
  let recorder = makeRecorder()
  let sender = makeSender(recorder, ScriptedVigil())
  await sender.finish(isAskedFor: true)
  recorder.log("late", .error)
  recorder.request("late")
  #expect(recorder.sentAtTheMinutesEnd().isEmpty)
}

/// A stop is waited for by a deploy: it tries once, for its time at most, and says what is lost.
@Test(arguments: [false, true])
func aStopThatCannotSendSaysWhatIsLost(isAskedFor: Bool) async {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil([.unreachable, .unreachable])
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request("first")
  await sender.round()
  recorder.request("second")
  for n in 0..<7 {
    recorder.log("no stock \(n)", .error)
  }
  await sender.finish(isAskedFor: isAskedFor)
  #expect(vigil.batches.count == 2)
  let lost =
    "stopped with 2 operations and 7 errors not sent, which are lost: connection refused"
  let untold =
    "vigil was not told of this stop, and takes it for a process that died: connection refused"
  #expect(said.all.dropFirst() == (isAskedFor ? [lost, untold] : [lost]))
  #expect(recorder.sent().isEmpty, "what is lost is held on for nobody")
}

/// Nothing says a refusal later than the stop, whatever its number; and vigil has not heard of a stop in a batch it refused.
@Test(arguments: [true, false])
func aStopSaysEachRefusalAndThatItWasNotTold(isAskedFor: Bool) async {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil((1...3).map { .status(400, body: refusal("reason \($0)")) })
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  for _ in 0..<2 {
    recorder.request()
    await sender.round()
  }
  recorder.request()
  await sender.finish(isAskedFor: isAskedFor)
  #expect(vigil.batches.map(\.records.stops.count) == [0, 0, isAskedFor ? 1 : 0])
  let refusals = (1...3).map {
    "vigil refused a batch, which is dropped: reason \($0) (\($0) refused since the start)"
  }
  let lost =
    "stopped with 0 operations and 0 errors not sent, and 0 records and 3 batches thrown away before of which vigil was not "
    + "told, which are lost: vigil refused the last batch: reason 3"
  let untold =
    "vigil was not told of this stop, and takes it for a process that died: vigil refused the last batch: reason 3"
  #expect(said.all == refusals + [lost] + (isAskedFor ? [untold] : []))
}

/// What the queue had no room for is told by the next batch that vigil stores: where a stop comes first, by its line.
@Test func aStopSaysWhatWasThrownAwayAndNeverTold() async throws {
  let clock = Clock()
  let one = {
    let recorder = makeRecorder()
    recorder.request()
    return recorder.with { recording, _ in recording.queue.bytes }
  }()
  func stop(_ script: [ScriptedVigil.Answer]) async -> [String] {
    let recorder = makeRecorder(clock: clock, queueLimit: one * 3)
    let vigil = ScriptedVigil(script)
    let said = Said()
    let sender = makeSender(recorder, vigil, said)
    // two of the five have no room, which the first batch says
    for _ in 0..<5 { recorder.request() }
    await sender.round()
    // with that batch unanswered these have none either
    for _ in 0..<4 { recorder.request() }
    await sender.finish(isAskedFor: false)
    return said.all.filter { $0.hasPrefix("stopped") }
  }
  #expect(await stop([]).isEmpty)
  #expect(
    await stop([.unreachable, .unreachable]) == [
      "stopped with 3 operations and 0 errors not sent, and 6 records and 0 batches thrown away before of which vigil was not "
        + "told, which are lost: connection refused"
    ])
  // the first is refused with what it said, and the second, which says all of that, never comes
  #expect(
    await stop([.status(400, body: refusal("no such field")), .unreachable]) == [
      "stopped with 3 operations and 0 errors not sent, and 3 records and 1 batches thrown away before of which vigil was not "
        + "told, which are lost: connection refused"
    ])
}

/// A vigil that stores each batch, during whose sending the server runs `meanwhile`.
private struct SlowVigil: BatchTransport {
  let vigil: ScriptedVigil
  let meanwhile: @Sendable () -> Void
  var retryAfterSeconds: Int? { nil }
  func send(_ request: OneRPCRequest) async throws(ScriptedVigil.Unreachable) -> OneRPCResponse {
    meanwhile()
    return try await vigil.send(request)
  }
}

/// Five of a site go whole and the others as a count of the minute's, which nobody ends any more.
@Test func aStopCountsEachErrorThatCameDuringItsLastSend() async {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil()
  let said = Said()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: SlowVigil(vigil: vigil) {
      for n in 0..<8 { recorder.log("no stock \(n)", .error) }
    }, say: { said.say($0) })
  await sender.finish(isAskedFor: true)
  #expect(vigil.batches.count == 1)
  #expect(
    said.all == [
      "stopped with 0 operations and 8 errors not sent, which are lost: recorded during the last send or after it"
    ])
}

/// Every record was sent, and a request that still ran ended meanwhile.
@Test func aStopSaysWhatWasRecordedDuringItsLastSend() async {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil()
  let said = Said()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: SlowVigil(vigil: vigil) { recorder.request("late") },
    say: { said.say($0) })
  recorder.request("done")
  await sender.finish(isAskedFor: true)
  #expect(vigil.batches.count == 1)
  #expect(
    said.all == [
      "stopped with 1 operations and 0 errors not sent, which are lost: recorded during the last send or after it"
    ])
}

/// A vigil that takes a connection and never answers.
@Test(.timeLimit(.minutes(10))) func aStopSendsForItsTimeAtMost() async {
  struct SilentVigil: BatchTransport {
    struct Cancelled: Error, CustomStringConvertible {
      var description: String { "cancelled" }
    }
    var retryAfterSeconds: Int? { nil }
    func send(_ request: OneRPCRequest) async throws(Cancelled) -> OneRPCResponse {
      // longer than any test: only a cancel ends it
      try? await Task.sleep(for: .seconds(3_600))
      throw Cancelled()
    }
  }
  let recorder = makeRecorder()
  let said = Said()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test", transport: SilentVigil(),
    say: { said.say($0) })
  recorder.request()
  await sender.finish(isAskedFor: false, within: .milliseconds(10))
  #expect(
    said.all == [
      "stopped with 1 operations and 0 errors not sent, which are lost: the stop's time was over"
    ])
}

/// The answer to the send in flight may come as the stop's time ends: what was recorded meanwhile is lost, and said.
@Test func aStopBeginsNoSendOnceItsTimeIsOver() async {
  /// A vigil that stores each batch, and answers once its caller's time is over.
  struct LateVigil: BatchTransport {
    let vigil: ScriptedVigil
    let recorder: Recorder
    let sendBegan: AsyncStream<Void>.Continuation
    var retryAfterSeconds: Int? { nil }
    func send(_ request: OneRPCRequest) async throws(ScriptedVigil.Unreachable) -> OneRPCResponse {
      if vigil.batches.isEmpty {
        recorder.request("meanwhile")
      }
      sendBegan.finish()
      // a stream nobody ends: a cancel alone ends the wait for it
      let (never, held) = AsyncStream<Void>.makeStream()
      for await _ in never {}
      withExtendedLifetime(held) {}
      return try await vigil.send(request)
    }
  }
  let recorder = makeRecorder()
  let vigil = ScriptedVigil()
  let said = Said()
  let (whileNoSendBegan, sendBegan) = AsyncStream<Void>.makeStream()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: LateVigil(vigil: vigil, recorder: recorder, sendBegan: sendBegan),
    say: { said.say($0) })
  recorder.request("before")
  // the time is over once a send is in flight
  await sender.finish(isAskedFor: false) { for await _ in whileNoSendBegan {} }
  #expect(vigil.batches.map { $0.names } == [["before"]])
  #expect(
    said.all == [
      "stopped with 1 operations and 0 errors not sent, which are lost: the stop's time was over"
    ])
}

/// Under ingest's limit on a body, with as much in it as it holds.
@Test func aBatchIsUnderIngestsLimit() async throws {
  let recorder = makeRecorder()
  let vigil = ScriptedVigil()
  let sender = makeSender(recorder, vigil)
  let long = String(repeating: "x", count: maxMessageBytes)
  for number in 0..<200 {
    recorder.request { recorder.log(long, .error, line: number, in: $0) }
  }
  await sender.round()
  let sizes = try vigil.batches.map { try JSONEncoder().encode($0).count }
  #expect(sizes.allSatisfy { $0 <= batchLimitBytes })
  #expect(sizes[0] > batchLimitBytes * 9 / 10)
  #expect(vigil.records.errors.count == 200)
}

private func makeClient() -> HTTPClient {
  HTTPClient(
    eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: Vigil.clientConfiguration())
}

/// What `run` says of its one try to send to `base`, which fails by itself: a hang alone meets the time a request may take
/// here, however slow the machine.
private func failure(sendingTo base: URL, key: String = aKey) async throws -> String {
  let client = makeClient()
  let said = Said()
  let recorder = makeRecorder()
  recorder.request()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: HTTPTransport(client: client, base: base, key: key, limit: .seconds(600)),
    say: { said.say($0) })
  await sender.round()
  try await client.shutdown()
  return said.all.joined(separator: "\n")
}

/// What answers at vigil's address may name any other, which would be sent the server's lines.
@Test func aRedirectIsNotFollowed() async throws {
  let elsewhere = try Listener([.whole("200 OK")])
  defer { elsewhere.stop() }
  let moved = try Listener([
    .whole("307 Temporary Redirect", headers: ["Location: \(try elsewhere.url.absoluteString)/"])
  ])
  defer { moved.stop() }
  let said = try await failure(sendingTo: moved.url)
  #expect(said.contains("http 307"), "\(said)")
  #expect(moved.requests.count == 1)
  #expect(
    elsewhere.requests.isEmpty,
    "a redirect followed carries the server's records to an address its configuration does not name"
  )
}

/// What answers at vigil's address may send a request's headers back, the key among them, and the sender says what an answer
/// holds that is none of vigil's on standard error.
@Test(arguments: ["400 Bad Request", "502 Bad Gateway"])
func aPageThatRepeatsTheKeyIsSaidWithoutIt(_ status: String) async throws {
  let listener = try Listener([
    .whole(status, body: "GET /echo\nAuthorization: Bearer \(aKey)")
  ])
  defer { listener.stop() }
  let said = try await failure(sendingTo: listener.url)
  #expect(listener.requests.allSatisfy { $0.contains("Bearer \(aKey)") })
  #expect(!said.contains(aKey), "\(said)")
  #expect(said.contains("Bearer \(keyNotShown)"), "\(said)")
}

/// An error body may repeat it too.
@Test func aRefusalThatRepeatsTheKeyIsSaidWithoutIt() async throws {
  let body = refusal("no route takes Bearer \(aKey)")
  let listener = try Listener([
    .whole("502 Bad Gateway", body: body), .whole("400 Bad Request", body: body),
  ])
  defer { listener.stop() }
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  recorder.request()
  let client = makeClient()
  let said = Said()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: HTTPTransport(client: client, base: try listener.url, key: aKey),
    say: { said.say($0) })
  await sender.round()
  clock.advance(by: sendInterval)
  await sender.round()
  try await client.shutdown()
  #expect(listener.requests.count == 2)
  #expect(listener.requests.allSatisfy { $0.contains("Bearer \(aKey)") })
  let failures = said.all.filter { $0 != "vigil answers again" }
  #expect(failures.count == 2, "a 502 and a refusal: \(failures)")
  for text in failures {
    #expect(!text.contains(aKey), "\(text)")
    #expect(text.contains("Bearer \(keyNotShown)"), "\(text)")
  }
}

/// `Retry-After` as vigil writes it, a number of seconds, off the answer's own head.
@Test func theTimeAnAnswerNamesIsReadOffItsHead() async throws {
  let listener = try Listener([
    .whole("429 Too Many Requests", headers: ["Retry-After: 1800"], body: refusal("slow")),
    .whole("503 Service Unavailable"),
  ])
  defer { listener.stop() }
  let client = makeClient()
  let transport = HTTPTransport(client: client, base: try listener.url, key: aKey)
  let batch = API.SendServerBatch.Input(
    batchID: UUID().uuidString.lowercased(), sentAt: Date(), process: process, records: [])
  for seconds in [1_800, nil] {
    await #expect(throws: (any Error).self) { try await transport.sendServerBatch(batch) }
    #expect(transport.retryAfterSeconds == seconds)
  }
  #expect(listener.requests.count == 2)
  try await client.shutdown()
}

/// The sender waits before it tries again, a wait that doubles: the client's own tries, one after another until the
/// request's time is over, would hide from the operator what refused them, and hold the sender that long. Each try here is a
/// connection whose TLS fails, as a refused one is seen by nobody.
@Test func aConnectionThatFailsIsTriedOnceInItsSend() async throws {
  let listener = try Listener([], hangsUp: true)
  defer { listener.stop() }
  let said = try await failure(
    sendingTo: try #require(URL(string: "https://127.0.0.1:\(listener.port)")))
  #expect(said.contains("could not send"), "\(said)")
  #expect(listener.hangUps == 1)
}

@Test func aRefusedConnectionIsSaidWithItsReason() async throws {
  let said = try await failure(sendingTo: try #require(URL(string: "http://127.0.0.1:1")))
  #expect(said.contains("Connection refused"), "\(said)")
}

/// A vigil over HTTP whose first request may take five seconds, in which its answer's head comes, and each later one as
/// long as any does.
private final class HurriedAtFirst: BatchTransport {
  let client: HTTPClient
  let base: URL
  private let isFirst = Mutex(true)
  var retryAfterSeconds: Int? { nil }

  init(client: HTTPClient, base: URL) {
    self.client = client
    self.base = base
  }

  func send(_ request: OneRPCRequest) async throws(HTTPTransport.Failure) -> OneRPCResponse {
    let isFirst = isFirst.withLock { first in
      defer { first = false }
      return first
    }
    let limit = isFirst ? .seconds(5) : requestTimeout
    return try await HTTPTransport(client: client, base: base, key: aKey, limit: limit)
      .send(request)
  }
}

/// Else the sender would wait on it for good, and send nothing more.
@Test(.timeLimit(.minutes(10)), arguments: [Listener.Answer.After.isSilent, .trickles])
func anAnswerThatDoesNotEndFailsItsSendAlone(after head: Listener.Answer.After) async throws {
  let listener = try Listener([
    Listener.Answer(text: "HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\n", after: head),
    .whole("400 Bad Request", body: refusal("no such field")),
  ])
  defer { listener.stop() }
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  recorder.request()
  let client = makeClient()
  let said = Said()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: HurriedAtFirst(client: client, base: try listener.url),
    say: { said.say($0) })
  await sender.round()
  #expect(listener.headsWritten == 1, "its answer's end was waited for, and not its head")
  #expect(
    said.all == [
      "could not send to http://vigil.test, will try again: no whole answer in 5.0 seconds"
    ])
  clock.advance(by: sendInterval)
  await sender.round()
  try await client.shutdown()
  #expect(listener.requests.count == 2)
  #expect(said.all.last == "vigil answers again")
}
