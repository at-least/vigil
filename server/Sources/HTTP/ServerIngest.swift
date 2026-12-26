import Domain
import Foundation
import Hummingbird
import Ingest
import Journal
import Service
import VigilServerWire
import VigilServerWireServer

/// The route of `SendServerBatch`, which a project's servers send all that they have to.
let sendServerBatchPath = "/" + API.SendServerBatch.path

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
  /// A server's batch.
  func ingestServer(_ request: Request, on connection: CallersConnection) async throws -> Response {
    let time = clock()
    let project = try await admitCaller(request, on: connection, kind: .server)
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

/// The handler of `SendServerBatch`: a batch planned, stored in one transaction and said in the journal.
struct ServerIngestHandler: OneRPCSignedInHandler {
  let service: Service
  let lines: CallersLines
  let time: Timestamp

  func sendServerBatch(_ input: API.SendServerBatch.Input, as project: Project)
    async throws(ServerBatchFailure) -> API.SendServerBatch.Output
  {
    let batch: PlannedBatch
    do throws(IngestRefusal) {
      batch = try Ingest.plan(input, arrival: time)
    } catch {
      throw .refused(APIError(error))
    }
    let outcome: IngestOutcome
    do throws(IngestFailure) {
      outcome = try await service.ingest(batch, project: project.id, now: time)
    } catch {
      switch error {
      case .tooManyNewReleases: throw .refused(tooManyNewReleases(at: time))
      case .unexpected(let error): throw .unexpected(error)
      }
    }
    await lines.say(outcome, of: batch, project: project)
    return API.SendServerBatch.Output(batchID: batch.batchID)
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
          "\(path) is no method: the servers' SDK sends \(sendServerBatchPath)"
      )
    case .wrongVerb(let method, let allowed):
      self.init(
        status: .methodNotAllowed, code: .methodNotAllowed,
        detail: "/\(API.pathPrefix)\(method) takes \(allowed.rawValue)")
    case .unreadableInput(_, let why):
      self.init(
        status: .badRequest, code: .invalid, detail: "the body is not a batch: \(why)",
        parameter: why.place)
    case .unwritableOutput(_, let why):
      self.init(
        status: .internalServerError, code: .unexpected, detail: "the answer did not encode: \(why)"
      )
    }
  }
}
