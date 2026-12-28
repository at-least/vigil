import Domain
import Foundation
import Hummingbird
import Ingest
import Journal
import Service
import VigilWire
import VigilWireServer

/// The route of `SendBatch`, which an app sends all that it has to: the path that OneRPC gives it.
let sendBatchPath = "/" + API.SendBatch.path

/// The route of an SDK before those that send to a method.
let oldFormatPath = "/v1/batches"

extension Routes {
  /// The route an installed build of an SDK before those that send to a method still sends to. Such an SDK drops a batch on 400 alone
  /// and sends it again for good on any other answer, a 401 or a 404 among them, so the 400 comes before the key is
  /// read.
  func refuseOldFormat(_ request: Request, on connection: CallersConnection) async -> Response {
    // the body is read to its end, each part dropped as it comes: HttpURLConnection, still writing a queue of megabytes
    // when the answer closes the connection, throws, which that SDK takes as a failed send and tries again
    do {
      try await bodies.dropping(request, on: connection, upTo: batchLimitBytes, of: .oldFormat)
    } catch {
      // the answer is the same, and the journal says how the body ended, which is all that `dropping` throws
      if let end = error as? BodyEnd {
        await say(end, path: request.uri.path)
      }
    }
    await callersLines.say(OldFormatRefused(), of: .oldFormat)
    return APIError(
      status: .badRequest, code: .invalid,
      detail:
        "\(oldFormatPath) is no route vigil takes: the batch is dropped. This build of the app holds a vigil "
        + "SDK before its current tag, which sends to \(sendBatchPath)"
    ).response
  }

  /// The project a batch is of, its rate limit taken: read of the key before the body is, so a call
  /// of no project's, or with the key of the other kind, costs no read. The path tells the kind it takes.
  func admitCaller(
    _ request: Request, on connection: CallersConnection, kind wanted: IngestKeyKind
  ) async throws -> Project {
    guard let key = bearer(request) else {
      throw APIError(
        status: .unauthorized, code: .notAuthorized,
        detail: "send the project's ingest key as Authorization: Bearer <key>", isAStrangers: true)
    }
    guard let (project, kind) = try await service.project(ingestKey: key) else {
      throw APIError(
        status: .unauthorized, code: .notAuthorized,
        detail:
          "the ingest key is no project's: vigil-admin key list <project> names a project's keys",
        isAStrangers: true)
    }
    // only a project's servers' environments hold a server key, and every app binary holds an app key
    guard kind == wanted else {
      let detail =
        switch wanted {
        case .app:
          "the ingest key is \(project.slug)'s server key, which an app's call is refused with: start the app's "
            + "SDK with the app key vigil-admin key list \(project.slug) names"
        case .server:
          "the ingest key is \(project.slug)'s app key, which a server's call is refused with, as every app binary "
            + "holds it: start the server's SDK with the server key vigil-admin key list \(project.slug) names, or "
            + "vigil-admin key create \(project.slug) --kind server makes"
        }
      // an app's key is in every copy of the app, and this refusal comes before the rate limit
      throw APIError(
        status: .forbidden, code: .forbidden, detail: detail, project: project.slug,
        isAStrangers: true)
    }
    let address: CallersAddress? =
      switch kind {
      case .app: await callersAddress(request, on: connection)
      case .server: nil
      }
    let bound: CallsBound
    switch await limiter.admit(
      CallsASecond.Caller(project: project.id, kind: kind), from: address)
    {
    case .admitted: return project
    case .refused(let past, let isFirst):
      bound = past
      if isFirst {
        journal(
          RateLimited(
            project: project.slug, key: kind.rawValue, limit: bound.callsPerSecond,
            detail: bound.wordsInTheJournal))
      }
    }
    throw busy(project.slug, past: bound)
  }

  /// The address that a call with an app's key counts for, nil where `callerAddressHeader` is not set. The journal is told of a
  /// call on which the proxy did not name it.
  private func callersAddress(_ request: Request, on connection: CallersConnection) async
    -> CallersAddress?
  {
    guard let callerAddressHeader else { return nil }
    let (address, fault) = callerAddressHeader.address(
      in: request.headers, onAConnectionFrom: connection.from)
    if let fault {
      await callersLines.say(
        CallersAddressNotNamed(header: callerAddressHeader.name.rawName, found: fault),
        of: .addressNotNamed(fault))
    }
    return address
  }

  /// An app's batch.
  func ingest(_ request: Request, on connection: CallersConnection) async throws -> Response {
    let time = clock()
    let project = try await admitCaller(request, on: connection, kind: .app)
    return try await naming(project: project.slug) {
      try await withBatch(of: request, on: connection, owner: .app(of: project.id)) { body in
        let answer = await oneRPCAnswer(
          verb: request.method.rawValue, path: request.uri.path, body: body,
          signedOut: NoSignedOutMethod(), signedIn: IngestHandler(routes: self, time: time)
        ) { call throws(BatchFailure) in await call(project) }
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

  func busy(_ project: String, past bound: CallsBound) -> APIError {
    APIError(
      status: .tooManyRequests, code: .busy,
      detail: "\(bound.wordsToTheCaller); send again after meta.retry_after_seconds",
      retryAfterSeconds: 1, project: project)
  }

  /// Answers a batch by its body's JSON, inflated when gzipped, at most `batchLimitBytes` either way.
  /// What it inflates to takes its room too, by the size its gzip says, before a byte of it is made.
  func withBatch(
    of request: Request, on connection: CallersConnection, owner: BodyOwner,
    _ answer: (Data) async throws -> Response
  ) async throws -> Response {
    let isGzip: Bool
    switch request.headers[.contentEncoding] {
    case nil: isGzip = false
    case let encoding? where isWord("identity", encoding): isGzip = false
    case let encoding? where isWord("gzip", encoding): isGzip = true
    case let other?:
      throw APIError(
        status: .unsupportedMediaType, code: .unsupportedMediaType,
        detail: "Content-Encoding \(shownArgument(other)) is not taken: send gzip or a plain body")
    }
    let pastLimit =
      "the batch is past the \(batchLimitBytes)-byte limit, which every SDK holds a batch to: drop it"
    return try await withBody(
      of: request, on: connection, upTo: batchLimitBytes, owner: owner, pastLimit: pastLimit
    ) { body in
      guard isGzip else { return try await answer(try decodableJSON(body, .batchAsSent)) }
      let size: Int
      do throws(NotGzip) {
        size = try inflatedSize(of: body)
      } catch {
        throw APIError(error)
      }
      guard size <= batchLimitBytes else { throw BodyEnd.pastLimit }
      return try await bodies.room.holding(size, of: owner) { _ in
        let inflated: Data
        do throws(NotGzip) {
          inflated = try gunzip(body, to: size)
        } catch {
          throw APIError(error)
        }
        return try await answer(try decodableJSON(inflated, .batchInflated))
      }
    }
  }
}

extension APIError {
  init(_ refusal: NotGzip) {
    self.init(
      status: .badRequest, code: .invalid, detail: "the body is not gzip: \(refusal.why)")
  }
}

/// The API has no signed-out method: every batch is sent with its project's key.
struct NoSignedOutMethod: OneRPCSignedOutHandler {
  typealias Failure = BatchFailure
}

/// The handler of `SendBatch`: a batch planned, stored in one transaction and said in the journal.
struct IngestHandler: OneRPCSignedInHandler {
  let routes: Routes
  let time: Timestamp

  func sendBatch(_ input: API.SendBatch.Input, as project: Project) async throws(BatchFailure)
    -> API.SendBatch.Output
  {
    let batch: PlannedBatch
    do throws(IngestRefusal) {
      batch = try await routes.service.plan(input, arrival: time)
    } catch {
      throw .refused(APIError(error))
    }
    let outcome: IngestOutcome
    do throws(IngestFailure) {
      outcome = try await routes.service.ingest(batch, project: project.id, now: time)
    } catch {
      switch error {
      case .tooManyNewReleases: throw .refused(tooManyNewReleases(at: time))
      case .unexpected(let error): throw .unexpected(error)
      }
    }
    if case .stored(let stored) = outcome, stored.reports > 0 {
      routes.reportsStored()
    }
    await routes.callersLines.say(outcome, of: batch, project: project)
    return API.SendBatch.Output(batchID: batch.batchID)
  }
}

/// The refusal of a call whose own release is a new one past the day's most: 429, as an SDK keeps what is answered so and sends it
/// again. Whoever has the app may have named the others, so the journal counts such calls as it does any stranger's.
func tooManyNewReleases(at time: Timestamp) -> APIError {
  let day: Int64 = 86_400_000_000
  let left = (time.day + 1) * day - time.rawValue
  return APIError(
    status: .tooManyRequests, code: .busy,
    detail:
      "this call is of a new release, and today's calls named \(maxNewReleasesPerDay) others that nobody registered, the "
      + "most of a day (UTC): register the release and its calls are taken at once, or send again after "
      + "meta.retry_after_seconds, when the day is over; until one of the two the install's later batches wait behind it",
    retryAfterSeconds: Int(left / 1_000_000) + 1, isAStrangers: true)
}

extension APIError {
  /// A batch the plan refuses, in its fields' words.
  init(_ refusal: IngestRefusal) {
    switch refusal {
    case .notAUUID(let parameter, let value):
      self = .parameter(.invalid, parameter, "\(parameter) is \(shownArgument(value)), not a UUID")
    case .timeOutOfRange(let parameter, let date):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(date), past what vigil counts in: a time is the milliseconds since the epoch"
      )
    case .empty(let parameter):
      self = .parameter(
        .invalid, parameter, "\(parameter) is empty: no batch is counted without it")
    case .tooLong(let parameter, let bytes, let most):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(bytes) bytes long, past its most, \(most): it is not cut, as a cut one would name another "
          + "release or host: send one of \(most) bytes at the most"
      )
    case .notBase64(let parameter):
      self = .parameter(
        .invalid, parameter, "\(parameter) is not base64: the exit record's trace stream")
    case .notInt32(let parameter, let value):
      self = .parameter(.invalid, parameter, "\(parameter) is \(value), past Android's 32 bits")
    case .notAnID(let parameter, let value, let hexDigits):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(shownArgument(value)), not \(hexDigits) lowercase hex digits")
    case .under(let parameter, let value, let least):
      self = .parameter(.invalid, parameter, "\(parameter) is \(value), under its least, \(least)")
    case .over(let parameter, let value, let most):
      self = .parameter(.invalid, parameter, "\(parameter) is \(value), past its most, \(most)")
    case .notAServersName(let parameter, let value):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(shownArgument(value)): a server is named with a lower-case letter, then lower-case letters, digits and "
          + "hyphens, at most \(maxNameLength), and never "
          + AppPlatform.allCases.map(\.rawValue).joined(separator: " or ") + ", which name the apps"
      )
    case .unknownWord(let parameter, let value, let known):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(shownArgument(value)), which this server does not know: it takes \(known.joined(separator: ", "))"
      )
    }
  }
}

struct RateLimited: JournalEvent {
  var level: JournalLevel { .notice }
  var msg = "ingest: refused"
  var project: String
  /// The kind of the key they came with.
  var key: String
  /// The calls a second of the bound that it was past (`CallsBound`).
  var limit: Int
  /// Which it was. An address's is said without the address.
  var detail: String
}

struct IngestAlreadyStored: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "ingest: already stored"
  var project: String
  var batch: String
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
  }
}

/// Batches sent to `oldFormatPath`, each answered 400: one line a second at most.
struct OldFormatRefused: JournalEvent, CallersLine {
  var level: JournalLevel { .notice }
  var msg = "ingest: old format refused"
  var path = oldFormatPath
  var status = 400
  /// How many were answered since the line before this one.
  var answered = 1

  mutating func takeIn(_ earlier: Self) {
    answered += earlier.answered
  }
}
