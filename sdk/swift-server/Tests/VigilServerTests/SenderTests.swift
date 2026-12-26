import AsyncHTTPClient
import Foundation
import Synchronization
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

/// A vigil that answers each request by what a test scripts, and keeps what it was sent.
private final class ScriptedVigil: OneRPCSignedInTransport {
  struct Unreachable: Error, CustomStringConvertible {
    var description: String { "connection refused" }
  }

  /// To a batch; nil once the script is through, for a batch stored.
  enum Answer: Sendable {
    case unreachable
    case status(Int, body: String)
  }

  private struct State {
    var toBatches: [Answer]
    var toSettings: [Answer]
    var batches: [API.SendServerRecords.Input] = []
    var settingsCalls = 0
  }

  let answer: API.ServerSettings
  private let state: Mutex<State>

  init(
    toBatches: [Answer] = [], toSettings: [Answer] = [], settings answer: API.ServerSettings
  ) {
    self.answer = answer
    state = Mutex(State(toBatches: toBatches, toSettings: toSettings))
  }

  var batches: [API.SendServerRecords.Input] { state.withLock { $0.batches } }
  var settingsCalls: Int { state.withLock { $0.settingsCalls } }
  var records: [API.ServerRecord] { batches.flatMap(\.records) }

  func send(_ request: OneRPCRequest) async throws(Unreachable) -> OneRPCResponse {
    let body = request.body ?? Data()
    if request.path == API.SendServerRecords.path {
      guard let batch = try? JSONDecoder().decode(API.SendServerRecords.Input.self, from: body)
      else { return OneRPCResponse(status: 400, body: Data("no batch".utf8)) }
      let scripted = state.withLock {
        $0.batches.append(batch)
        return $0.toBatches.isEmpty ? nil : $0.toBatches.removeFirst()
      }
      return try answered(
        scripted, else: API.SendServerRecords.Output(batchID: batch.batchID, settings: answer))
    }
    let scripted = state.withLock {
      $0.settingsCalls += 1
      return $0.toSettings.isEmpty ? nil : $0.toSettings.removeFirst()
    }
    return try answered(scripted, else: API.GetServerSettings.Output(settings: answer))
  }

  private func answered(_ scripted: Answer?, else output: some Encodable) throws(Unreachable)
    -> OneRPCResponse
  {
    switch scripted {
    case .unreachable: throw Unreachable()
    case .status(let status, let body): return OneRPCResponse(status: status, body: Data(body.utf8))
    case nil:
      guard let body = try? JSONEncoder().encode(output) else { throw Unreachable() }
      return OneRPCResponse(status: 200, body: body)
    }
  }
}

private final class Said: Sendable {
  private let lines = Mutex<[String]>([])
  var all: [String] { lines.withLock { $0 } }
  func say(_ line: String) { lines.withLock { $0.append(line) } }
}

private let process = API.ServerProcess(
  service: shop, version: "0c9e01", environment: .production,
  instance: "2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b", host: "web-1")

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

@Test func aProcessAsksForItsSettingsFirstAndSamplesByThem() async {
  let recorder = makeRecorder(nil)
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let sender = makeSender(recorder, vigil)
  await sender.round()
  #expect(vigil.settingsCalls == 1)
  #expect(vigil.batches.isEmpty, "nothing recorded")
  recorder.request()
  await sender.round()
  #expect(vigil.batches.map(\.process) == [process])
  #expect(vigil.records.parts.map(\.sampledAt) == [1])
  #expect(vigil.settingsCalls == 1)
}

/// They are held as they ended, a request's own last of all.
@Test func aBatchHasATracesSpansInTheOrderTheyBegan() async {
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let sender = makeSender(recorder, vigil)
  let tracer = VigilTracer(recorder: recorder)
  let began = DefaultTracerClock.now.nanosecondsSinceEpoch
  func span(_ name: String, _ later: UInt64, in context: ServiceContext) -> VigilSpan {
    tracer.startSpan(name, context: context, at: Began(nanosecondsSinceEpoch: began + later))
  }
  let request = span("GET /cart", 0, in: .topLevel)
  let first = span("first", 1_000_000, in: request.context)
  let second = span("second", 2_000_000, in: request.context)
  let third = span("third", 2_000_000, in: request.context)
  for ended in [third, second, first, request] {
    ended.end()
  }
  await sender.round()
  // of the two that began in one instant the one that ended first is first
  #expect(
    vigil.records.parts.map { $0.spans.map(\.name) } == [["GET /cart", "first", "third", "second"]])
}

private struct Began: TracerInstant {
  var nanosecondsSinceEpoch: UInt64
  static func < (one: Began, other: Began) -> Bool {
    one.nanosecondsSinceEpoch < other.nanosecondsSinceEpoch
  }
}

/// vigil sees such a server as one with no traffic, so it is told on standard error, once, a minute after its start. One
/// that is set up is not, however quiet.
@Test(
  arguments: [[], [.logging], [.tracing], [.logging, .tracing]] as [Set<Bootstrap>], [false, true])
func aServerThatForgotABootstrapIsToldAfterAMinute(_ made: Set<Bootstrap>, records: Bool) async {
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock)
  let vigil = Vigil(recorder: recorder)
  if made.contains(.logging) { _ = vigil.logHandler }
  if made.contains(.tracing) { _ = vigil.tracer }
  let said = Said()
  let sender = makeSender(recorder, ScriptedVigil(settings: settings(rate: 1)), said)
  if records {
    // a line outside the sample, which no batch holds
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

/// Each batch's answer brings them, so a process that sends asks no more; one with nothing to send asks daily.
@Test func theSettingsAreAskedForAgainADayAfterTheLastAnswer() async {
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock)
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let sender = makeSender(recorder, vigil)
  await sender.round()
  clock.advance(by: settingsMaxAge)
  recorder.request()
  await sender.round()
  #expect(vigil.settingsCalls == 1)
  clock.advance(by: settingsMaxAge)
  await sender.round()
  #expect(vigil.settingsCalls == 1, "a day after the batch's answer, and no longer")
  clock.advance(by: .seconds(1))
  await sender.round()
  #expect(vigil.settingsCalls == 2)
}

/// Under its own id, which vigil stores once, whatever kept it from an answer; and said once a streak.
@Test func aBatchNotStoredIsSentAgainAsItWas() async {
  let clock = Clock()
  let recorder = makeRecorder(settings(rate: 1), clock: clock)
  let vigil = ScriptedVigil(
    toBatches: [
      .unreachable, .status(500, body: refusal("the database")),
      .status(429, body: refusal("slow")),
      .status(200, body: "<html>Sign in to the network</html>"),
      .status(
        200,
        body:
          #"{"batchID":"another","settings":{"rate":1,"threshold":"error","budgets":[],"origins":[]}}"#
      ),
    ], settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request("first")
  for _ in 0..<5 {
    await sender.round()
    recorder.request("later")
    clock.advance(by: maxBackoff)
  }
  #expect(Set(vigil.batches.map(\.batchID)).count == 1)
  #expect(vigil.batches.allSatisfy { $0 == vigil.batches[0] })
  #expect(vigil.batches.count == 5)
  await sender.round()
  #expect(vigil.batches.count == 7, "the batch, and what came meanwhile")
  #expect(vigil.batches[5] == vigil.batches[0])
  #expect(vigil.batches[6].records.parts.count == 5)
  #expect(
    said.all == [
      "could not send to http://vigil.test, will try again: connection refused",
      "vigil answers again",
    ])
}

/// A page of a proxy's, or JSON of some other shape, is no word of vigil's on a batch or on the settings, whatever its
/// status: dropped for it, one batch after another would empty the queue while such a proxy stands.
@Test(arguments: [
  ("<html>Bad Request</html>", "<html>Bad Request</html>"), ("", "an empty body"),
  (#"{"error":"bad host"}"#, #"{"error":"bad host"}"#),
]) func a400ThatIsNotVigilsIsLater(_ body: String, said words: String) async {
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock)
  let vigil = ScriptedVigil(
    toBatches: [.status(400, body: body)], toSettings: [.status(400, body: body)],
    settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request(failed: true)
  for _ in 0..<3 {
    await sender.round()
    clock.advance(by: maxBackoff)
  }
  #expect(vigil.settingsCalls == 2, "asked again after a failure's wait, and not a day later")
  #expect(vigil.batches.count == 2, "the batch, and the same again")
  #expect(vigil.batches.last == vigil.batches.first)
  #expect(vigil.records.own.isEmpty, "\(vigil.records.own)")
  let failure =
    "could not send to http://vigil.test, will try again: http 400: not vigil's answer: "
  #expect(
    said.all == [
      failure + words, "vigil answers again", failure + words, "vigil answers again",
    ])
}

/// What answers "later" for good costs a server no more memory than the queue's bound, the batch that is sent again and
/// again among it: the oldest that waits goes, and is counted once vigil answers.
@Test func aQueueThatNeverGoesIsHeldToItsBound() async {
  let clock = Clock()
  let limit = 10_000
  let recorder = makeRecorder(settings(rate: 1), clock: clock, limit: limit)
  let page = ScriptedVigil.Answer.status(400, body: "<html>Bad Request</html>")
  let vigil = ScriptedVigil(
    toBatches: Array(repeating: page, count: 50), settings: settings(rate: 1))
  let sender = makeSender(recorder, vigil)
  var most = 0
  for number in 0..<50 {
    recorder.log("\(number) " + String(repeating: "x", count: 1_000))
    await sender.round()
    most = max(most, recorder.with { recording, _ in recording.bytes })
    clock.advance(by: maxBackoff)
  }
  #expect(vigil.batches.count == 50)
  #expect(vigil.batches.allSatisfy { $0 == vigil.batches[0] })
  #expect(most <= limit)
  #expect(most > limit / 2)
  await sender.round()
  let kept = vigil.batches.dropFirst(51).flatMap(\.records)
  #expect(kept.loose.last?.line.message.hasPrefix("49 ") == true, "the newest are kept")
  let dropped = 49 - kept.loose.count
  #expect(
    vigil.records.own == [
      "vigil.queue status=full dropped_lines=\(dropped) dropped_payloads=0 dropped_starts=0"
    ])
}

/// vigil answered in between, if only to refuse, so the second failure is news, and waits as a first one does.
@Test func aFailureAfterAnAnswerIsAStreakOfItsOwn() async {
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock)
  let vigil = ScriptedVigil(
    toBatches: [.status(400, body: refusal("no such field")), .unreachable],
    toSettings: [.unreachable], settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  await sender.round()
  clock.advance(by: sendInterval)
  // the settings are answered now, and nothing is sent
  await sender.round()
  #expect(
    said.all == [
      "could not send to http://vigil.test, will try again: connection refused",
      "vigil answers again",
    ])
  recorder.request("refused")
  await sender.round()
  recorder.request("unreachable")
  await sender.round()
  #expect(
    said.all.last == "could not send to http://vigil.test, will try again: connection refused")
  clock.advance(by: sendInterval)
  await sender.round()
  #expect(vigil.batches.count == 3, "after a first failure's wait")
  #expect(said.all.last == "vigil answers again")
}

/// Else a server that records without a pause sends without one: a batch, and a write of vigil's, for each few records.
@Test func aRoundLeavesWhatIsRecordedWhileItSendsToTheNext() async {
  /// A vigil that stores each batch, during whose sending the server ends a request.
  struct BusyVigil: OneRPCSignedInTransport {
    let recorder: Recorder
    let vigil: ScriptedVigil
    func send(_ request: OneRPCRequest) async throws(ScriptedVigil.Unreachable) -> OneRPCResponse {
      if vigil.batches.count < 10 {
        recorder.request("meanwhile")
      }
      return try await vigil.send(request)
    }
  }
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: BusyVigil(recorder: recorder, vigil: vigil),
    say: { _ in })
  recorder.request("before")
  await sender.round()
  #expect(vigil.batches.map { $0.records.parts.flatMap(\.spans).map(\.name) } == [["before"]])
  await sender.round()
  #expect(vigil.batches.last?.records.parts.flatMap(\.spans).map(\.name) == ["meanwhile"])
  #expect(vigil.batches.count == 2)
}

@Test func theWaitAfterAFailureDoublesToItsMost() async {
  let clock = Clock()
  let recorder = makeRecorder(settings(rate: 1), clock: clock)
  let vigil = ScriptedVigil(
    toBatches: Array(repeating: .unreachable, count: 9), settings: settings(rate: 1))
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
/// error, and one in a batch, holds as few of an answer's as of a page's.
@Test func anAnswersWordsAreSaidWithinTheirBytes() async throws {
  let marks = marked("a")
  let named = String(
    decoding: try JSONEncoder().encode(
      API.SendServerRecords.Output(batchID: marks, settings: settings(rate: 1))), as: UTF8.self)
  for (answer, start) in [
    (.status(500, body: refusal(marks)), "will try again: http 500: a"),
    (.status(502, body: marks), "will try again: http 502: not vigil's answer: a"),
    (.status(200, body: named), "not vigil's answer: it names the batch \"a"),
    (.status(400, body: refusal(marks)), "vigil refused a batch, which is dropped: a"),
  ] as [(ScriptedVigil.Answer, String)] {
    let recorder = makeRecorder(settings(rate: 1))
    let vigil = ScriptedVigil(toBatches: [answer], settings: settings(rate: 1))
    let said = Said()
    let sender = makeSender(recorder, vigil, said)
    recorder.request()
    await sender.round()
    let line = try #require(said.all.first)
    #expect(line.unicodeScalars.contains(start.unicodeScalars), "\(line.prefix(120))")
    // the words of the SDK's own beside the answer's
    #expect(line.utf8.count <= maxReasonBytes + 120, "\(start)")
    for own in recorder.sent().own {
      #expect(own.utf8.count <= maxReasonBytes + 120, "\(start)")
    }
  }
}

/// A 400 says vigil never stores it, so sending it again would keep every later one back.
@Test func aRefusedBatchIsDroppedAndSaid() async {
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(
    toBatches: [.status(400, body: refusal("no such field"))], settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request("first")
  await sender.round()
  await sender.round()
  #expect(vigil.batches.count == 2, "the batch, and the line that says so")
  #expect(
    vigil.records.own == [
      "vigil.send status=refused reason=no such field (1 refused since the start)"
    ])
  #expect(
    said.all == [
      "vigil refused a batch, which is dropped: no such field (1 refused since the start)"
    ])
  recorder.request("second")
  await sender.round()
  #expect(vigil.batches.last?.records.parts.flatMap(\.spans).map(\.name) == ["second"])
}

/// An error body may hold no error: its batch is refused all the same, and said to be with no reason.
@Test func aRefusalThatNamesNoErrorIsSaidToHaveNoDetail() async {
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(
    toBatches: [.status(400, body: #"{"errors":[]}"#)], settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request()
  await sender.round()
  await sender.round()
  #expect(
    said.all == ["vigil refused a batch, which is dropped: no detail (1 refused since the start)"])
  #expect(
    vigil.records.own == [
      "vigil.send status=refused reason=no detail (1 refused since the start)"
    ])
  #expect(vigil.batches.count == 2, "the batch, once, and the line that says so")
}

/// vigil's reason names the record's place, so each may be a new one: a vigil that refuses every batch, that of the line
/// that says so among them, is told and said to have refused them a few times, however many they are.
@Test func refusalsAreSaidAtEachDoubling() async {
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(
    toBatches: (0..<100).map { .status(400, body: refusal("records[\($0)] is x")) },
    settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  while vigil.batches.count < 100 {
    recorder.request()
    await sender.round()
  }
  let counts = [1, 2, 4, 8, 16, 32, 64]
  #expect(
    said.all
      == counts.map {
        "vigil refused a batch, which is dropped: records[\($0 - 1)] is x (\($0) refused since the start)"
      })
  #expect(
    vigil.records.own
      == counts.map {
        "vigil.send status=refused reason=records[\($0 - 1)] is x (\($0) refused since the start)"
      })
}

/// Its problems go meanwhile, by no settings.
@Test func aRefusedCallForTheSettingsKeepsNoBatchBack() async {
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock)
  let vigil = ScriptedVigil(
    toSettings: [.status(400, body: refusal("no such field"))], settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request(failed: true)
  await sender.round()
  #expect(vigil.settingsCalls == 1)
  #expect(vigil.records.parts.map(\.sampledAt) == [nil])
  #expect(vigil.records.own == ["vigil.settings status=refused reason=no such field"])
  #expect(
    said.all == ["vigil refused a call for the settings, asked again in a day: no such field"])
}

/// vigil refused it for what the process is, which no later call changes, so one a round would be a line of vigil's journal
/// every few seconds for nothing; and vigil itself may be another version by the next day.
@Test func aRefusedCallForTheSettingsIsMadeAgainADayLater() async {
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock)
  // and the batches too, any of whose answers would bring them
  let refused = ScriptedVigil.Answer.status(400, body: refusal("no such field"))
  let vigil = ScriptedVigil(
    toBatches: Array(repeating: refused, count: 10), toSettings: [refused],
    settings: settings(rate: 1))
  let sender = makeSender(recorder, vigil)
  await sender.round()
  await sender.round()
  clock.advance(by: settingsMaxAge)
  await sender.round()
  #expect(vigil.settingsCalls == 1, "no more within the day")
  clock.advance(by: .seconds(1))
  await sender.round()
  #expect(vigil.settingsCalls == 2, "and once it is over")
  #expect(!recorder.with { $0.areSettingsDue(at: $1) }, "whose answer is taken")
}

@Test func aStopSendsWhatIsHeld() async {
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  let running = VigilTracer(recorder: recorder).startSpan("GET /cart", context: .topLevel)
  recorder.log("asked", in: running.context)
  await sender.finish()
  #expect(vigil.records.parts.flatMap(\.lines).map(\.line.message) == ["asked"])
  #expect(said.all.isEmpty)
  running.end()
}

/// `Vigil.run` has returned, and a server that goes on, or a task it left, records on: nobody sends it, so it is let go.
@Test func whatIsRecordedAfterTheLastSendIsNothing() async {
  let recorder = makeRecorder(settings(rate: 1), draw: 0)
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let sender = makeSender(recorder, vigil)
  let running = VigilTracer(recorder: recorder).startSpan("GET /cart", context: .topLevel)
  await sender.finish()
  recorder.log("late", .error)
  recorder.log("late", in: running.context)
  running.end()
  recorder.request("late", failed: true)
  recorder.with { $0.finish(at: $1) }
  #expect(recorder.sent().isEmpty)
}

/// A stop is waited for by a deploy: it tries once, for its time at most, and says what is lost.
@Test func aStopThatCannotSendSaysWhatIsLost() async {
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(toBatches: [.unreachable, .unreachable], settings: settings(rate: 1))
  let said = Said()
  let sender = makeSender(recorder, vigil, said)
  recorder.request("first")
  await sender.round()
  recorder.request("second", failed: true) { recorder.log("asked", in: $0) }
  await sender.finish()
  #expect(vigil.batches.count == 2)
  #expect(
    said.all.last
      == "stopped with 2 lines and spans and 1 problems not sent, which are lost: connection refused"
  )
  #expect(recorder.sent().isEmpty, "what is lost is held on for nobody")
}

/// Every record was sent, and the request that still ran logged on meanwhile.
@Test func aStopSaysWhatWasRecordedDuringItsLastSend() async {
  /// A vigil that stores each batch, during whose sending the server runs `meanwhile`.
  struct SlowVigil: OneRPCSignedInTransport {
    let vigil: ScriptedVigil
    let meanwhile: @Sendable () -> Void
    func send(_ request: OneRPCRequest) async throws(ScriptedVigil.Unreachable) -> OneRPCResponse {
      meanwhile()
      return try await vigil.send(request)
    }
  }
  let recorder = makeRecorder(settings(rate: 1))
  let running = VigilTracer(recorder: recorder).startSpan("GET /cart", context: .topLevel)
  let context = running.context
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let said = Said()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: SlowVigil(vigil: vigil) { recorder.log("late", in: context) },
    say: { said.say($0) })
  recorder.request("done")
  await sender.finish()
  #expect(vigil.batches.count == 1)
  #expect(
    said.all == [
      "stopped with 1 lines and spans and 0 problems not sent, which are lost: recorded during the last send or after it"
    ])
  running.end()
}

/// A vigil that takes a connection and never answers.
@Test(.timeLimit(.minutes(10))) func aStopSendsForItsTimeAtMost() async {
  struct SilentVigil: OneRPCSignedInTransport {
    struct Cancelled: Error, CustomStringConvertible {
      var description: String { "cancelled" }
    }
    func send(_ request: OneRPCRequest) async throws(Cancelled) -> OneRPCResponse {
      // longer than any test: only a cancel ends it
      try? await Task.sleep(for: .seconds(3_600))
      throw Cancelled()
    }
  }
  let recorder = makeRecorder(settings(rate: 1))
  let said = Said()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test", transport: SilentVigil(),
    say: { said.say($0) })
  recorder.request()
  await sender.finish(within: .milliseconds(10))
  #expect(
    said.all == [
      "stopped with 1 lines and spans and 0 problems not sent, which are lost: the stop's time was over"
    ])
}

/// The answer to the send in flight may come as the stop's time ends: what was recorded meanwhile is lost, and said.
@Test func aStopBeginsNoSendOnceItsTimeIsOver() async {
  /// A vigil that stores each batch, and answers once its caller's time is over.
  struct LateVigil: OneRPCSignedInTransport {
    let vigil: ScriptedVigil
    let recorder: Recorder
    let sendBegan: AsyncStream<Void>.Continuation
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
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let said = Said()
  let (whileNoSendBegan, sendBegan) = AsyncStream<Void>.makeStream()
  let sender = Sender(
    recorder: recorder, process: process, address: "http://vigil.test",
    transport: LateVigil(vigil: vigil, recorder: recorder, sendBegan: sendBegan),
    say: { said.say($0) })
  recorder.request("before")
  // the time is over once a send is in flight
  await sender.finish { for await _ in whileNoSendBegan {} }
  #expect(vigil.batches.map { $0.records.parts.flatMap(\.spans).map(\.name) } == [["before"]])
  #expect(
    said.all == [
      "stopped with 1 lines and spans and 0 problems not sent, which are lost: the stop's time was over"
    ])
}

/// Under ingest's limit on a body, with as much in it as it holds.
@Test func aBatchIsUnderIngestsLimit() async throws {
  let recorder = makeRecorder(settings(rate: 1))
  let vigil = ScriptedVigil(settings: settings(rate: 1))
  let sender = makeSender(recorder, vigil)
  let long = String(repeating: "x", count: maxMessageBytes)
  for _ in 0..<200 {
    recorder.request { recorder.log(long, in: $0) }
  }
  await sender.round()
  let sizes = try vigil.batches.map { try JSONEncoder().encode($0).count }
  #expect(sizes.allSatisfy { $0 <= batchLimitBytes })
  #expect(sizes[0] > batchLimitBytes * 9 / 10)
  #expect(vigil.records.parts.count == 200)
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
  let sender = Sender(
    recorder: makeRecorder(nil), process: process, address: "http://vigil.test",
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

/// An error body may repeat it too, and of a refusal the words go into a line that is sent to vigil.
@Test func aRefusalThatRepeatsTheKeyIsSaidWithoutIt() async throws {
  let body = refusal("no route takes Bearer \(aKey)")
  let listener = try Listener([
    .whole("502 Bad Gateway", body: body), .whole("400 Bad Request", body: body),
    .whole("502 Bad Gateway", body: body),
  ])
  defer { listener.stop() }
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock)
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
  #expect(listener.requests.allSatisfy { $0.contains("Bearer \(aKey)") })
  let sent = try #require(listener.bodies.last)
  #expect(sent.contains("vigil.settings status=refused"), "\(sent)")
  let failures = said.all.filter { $0 != "vigil answers again" }
  #expect(failures.count == 3, "a 502, a refusal, and the batch's 502: \(failures)")
  for text in failures + [sent] {
    #expect(!text.contains(aKey), "\(text)")
    #expect(text.contains("Bearer \(keyNotShown)"), "\(text)")
  }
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
private final class HurriedAtFirst: OneRPCSignedInTransport {
  let client: HTTPClient
  let base: URL
  private let isFirst = Mutex(true)

  init(client: HTTPClient, base: URL) {
    self.client = client
    self.base = base
  }

  func send(_ request: OneRPCRequest) async throws(HTTPTransport.Failure) -> OneRPCResponse {
    let isFirst = isFirst.withLock { first in
      defer { first = false }
      return first
    }
    var transport = HTTPTransport(client: client, base: base, key: aKey)
    if isFirst { transport.limit = .seconds(5) }
    return try await transport.send(request)
  }
}

/// Else the sender would wait on it for good: no batch, no settings, and every held trace held on.
@Test(.timeLimit(.minutes(10)), arguments: [Listener.Answer.After.isSilent, .trickles])
func anAnswerThatDoesNotEndFailsItsSendAlone(after head: Listener.Answer.After) async throws {
  let settings = settings(rate: 1)
  let answer = API.GetServerSettings.Output(settings: settings)
  let listener = try Listener([
    Listener.Answer(text: "HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\n", after: head),
    .whole("200 OK", body: String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)),
  ])
  defer { listener.stop() }
  let clock = Clock()
  let recorder = makeRecorder(nil, clock: clock)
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
  #expect(said.all.last == "vigil answers again")
  #expect(!recorder.with { $0.areSettingsDue(at: $1) })
}
