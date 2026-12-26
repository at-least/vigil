import Domain
import Foundation
import Hummingbird
import Ingest
import Journal
import Service
import VigilServerWire
import VigilServerWireServer

/// The routes of sdk/swift/Schema/server-v1's methods, which a project's servers send every batch and settings call to.
let sendServerRecordsPath = "/" + API.SendServerRecords.path
let getServerSettingsPath = "/" + API.GetServerSettings.path

/// The servers' API has no signed-out method: every batch is sent with its project's key.
struct NoSignedOutServerMethod: OneRPCSignedOutHandler {
  typealias Failure = ServerBatchFailure
}

/// `BatchFailure` of the servers' API, whose error body is a type of its own.
enum ServerBatchFailure: OneRPCFailure {
  case refused(APIError)
  case unexpected(any Error)

  var answer: APIError {
    switch self {
    case .refused(let error): error
    case .unexpected(let error): APIError(of: error)
    }
  }
  var status: Int { Int(answer.status.code) }
  var body: API.ErrorBody { answer.serversErrorBody }

  static func body(of unanswered: OneRPCUnanswered) -> API.ErrorBody {
    APIError(unanswered).serversErrorBody
  }
}

extension Routes {
  /// A server's batch or settings call.
  func ingestServer(_ request: Request, on connection: CallersConnection) async throws -> Response {
    let time = clock()
    let project = try await admitCaller(request, on: connection, kind: .server, at: time)
    return try await naming(project: project.slug) {
      try await withBatch(of: request, on: connection, owner: .keyed) { body in
        let answer = await oneRPCAnswer(
          verb: request.method.rawValue, path: request.uri.path, body: body,
          signedOut: NoSignedOutServerMethod(),
          signedIn: ServerIngestHandler(service: service, lines: callersLines, time: time)
        ) { call throws(ServerBatchFailure) in await call(project) }
        switch answer.outcome {
        case .output:
          return jsonResponse(.ok, answer.response.body)
        case .failed(_, .refused(let refusal)):
          throw refusal
        case .failed(_, .unexpected(let error)):
          throw error
        case .unanswered(let unanswered):
          throw APIError(unanswered)
        }
      }
    }
  }
}

/// The handler of the servers' methods: a batch planned, stored in one transaction and said in the
/// journal; a settings call answered.
struct ServerIngestHandler: OneRPCSignedInHandler {
  let service: Service
  let lines: CallersLines
  let time: Timestamp

  func sendServerRecords(_ input: API.SendServerRecords.Input, as project: Project)
    async throws(ServerBatchFailure) -> API.SendServerRecords.Output
  {
    let plan: ServerPlan
    do {
      plan = try Ingest.plan(input)
    } catch {
      throw .refused(APIError(error))
    }
    let outcome: ServerIngestOutcome
    let answer: ServerSettingsAnswer
    do {
      (outcome, answer) = try await service.ingest(plan, project: project.id, now: time)
    } catch {
      throw .unexpected(error)
    }
    switch outcome {
    case .stored(let stored):
      await lines.say(
        ServerBatchStored(
          project: project.slug, service: plan.process.service, batch: plan.batchID,
          lines: stored.lines, operations: stored.operations, reports: stored.reports,
          counted: stored.counted, pastKeep: stored.pastKeep, pastDay: stored.pastDay,
          roots: stored.roots,
          notHeld: stored.notHeld, leftOut: stored.leftOut, unreadable: plan.unreadable,
          attributesLeftOut: plan.attributesLeftOut, deploy: stored.deploy?.rawValue),
        of: .ofProject(project.slug))
      journalDayReached(
        stored.dayReached, project: project, service: plan.process.service, batch: plan.batchID)
    case .alreadyStored:
      await lines.say(
        IngestAlreadyStored(project: project.slug, batch: plan.batchID),
        of: .ofProject(project.slug))
    }
    return API.SendServerRecords.Output(batchID: plan.batchID, settings: serversWire(answer))
  }

  func getServerSettings(_ input: API.GetServerSettings.Input, as project: Project)
    async throws(ServerBatchFailure) -> API.GetServerSettings.Output
  {
    let process: PlannedProcess
    do {
      process = try Ingest.plan(input)
    } catch {
      throw .refused(APIError(error))
    }
    do {
      let (answer, deploy) = try await service.recordProcess(
        answeringSettingsFor: process, project: project.id, now: time)
      await lines.say(
        SettingsAnswered(
          project: project.slug, service: process.service,
          version: CallersText(process.release.version),
          build: CallersText(process.release.build), counts: process.counts,
          deploy: deploy?.rawValue),
        of: .ofProject(project.slug))
      return API.GetServerSettings.Output(settings: serversWire(answer))
    } catch {
      throw .unexpected(error)
    }
  }
}

/// The settings as the servers' API says them.
private func serversWire(_ answer: ServerSettingsAnswer) -> API.ServerSettings {
  let threshold: API.ServerSeverity =
    switch answer.settings.threshold {
    case .info: .info
    case .warn: .warn
    case .error: .error
    case .fatal: .fatal
    }
  return API.ServerSettings(
    rate: answer.settings.rate.rawValue, threshold: threshold,
    budgets: answer.settings.budgets.map {
      API.ServerBudget(operation: $0.operation, milliseconds: $0.milliseconds)
    },
    origins: answer.origins.map {
      API.OriginRates(service: $0.service, rates: $0.rates.map(\.rawValue))
    })
}

struct ServerBatchStored: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "ingest: stored"
  var project: String
  var service: String
  var batch: String
  var lines: Int
  var operations: Int
  var reports: Int
  /// The problems its count records said, which have no row.
  var counted: Int
  /// The trace parts and lines whose problems are all past the keep rule: counted, their errors' rows alone stored.
  var pastKeep: Int
  /// The trace parts and lines that the project's day had no room for: counted, and not stored.
  var pastDay: Int
  /// The root operations sampled.
  var roots: Int
  /// The trace parts and lines of a rate or an origin vigil does not hold, taken as outside the sample.
  var notHeld: Int
  /// The trace parts and lines outside the sample with no problem, which are not stored.
  var leftOut: Int
  var unreadable: Int
  var attributesLeftOut: Int
  /// The deploy it made, or the newest that one of them made.
  var deploy: Int64?
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
    lines += earlier.lines
    operations += earlier.operations
    reports += earlier.reports
    counted += earlier.counted
    pastKeep += earlier.pastKeep
    pastDay += earlier.pastDay
    roots += earlier.roots
    notHeld += earlier.notHeld
    leftOut += earlier.leftOut
    unreadable += earlier.unreadable
    attributesLeftOut += earlier.attributesLeftOut
    deploy = deploy ?? earlier.deploy
  }

  enum CodingKeys: String, CodingKey {
    case msg, project, service, batch, lines, operations, reports, counted, roots, unreadable,
      deploy, calls
    case pastKeep = "past_keep"
    case pastDay = "past_day"
    case notHeld = "rate_not_held"
    case leftOut = "left_out"
    case attributesLeftOut = "attributes_left_out"
  }
}

extension APIError {
  /// `errorBody` as the servers' API has it.
  var serversErrorBody: API.ErrorBody {
    API.ErrorBody(errors: [
      API.ErrorEntry(
        status: String(status.code), code: code.rawValue, title: status.reasonPhrase,
        detail: detail, source: parameter.map { API.ErrorSource(parameter: $0) },
        meta: retryAfterSeconds.map { API.ErrorMeta(retryAfterSeconds: $0) })
    ])
  }

  /// A request the servers' `oneRPCAnswer` answers itself.
  init(_ unanswered: OneRPCUnanswered) {
    switch unanswered {
    case .noSuchMethod(let path):
      self.init(
        status: .notFound, code: .notFound,
        detail:
          "\(path) is no method: the servers' SDK sends \(sendServerBatchPath), \(sendServerRecordsPath) and "
          + "\(getServerSettingsPath)"
      )
    case .wrongVerb(let method, let allowed):
      self.init(
        status: .methodNotAllowed, code: .methodNotAllowed,
        detail: "/\(API.pathPrefix)\(method) takes \(allowed.rawValue)")
    case .unreadableInput(let method, let why):
      let input =
        "/\(API.pathPrefix)\(method)" == getServerSettingsPath ? "a settings call" : "a batch"
      self.init(
        status: .badRequest, code: .invalid, detail: "the body is not \(input): \(why)",
        parameter: why.place)
    case .unwritableOutput(_, let why):
      self.init(
        status: .internalServerError, code: .unexpected, detail: "the answer did not encode: \(why)"
      )
    }
  }
}
