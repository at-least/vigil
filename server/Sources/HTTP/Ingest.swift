import Domain
import Foundation
import Hummingbird
import Ingest
import Journal
import Service
import VigilWire
import VigilWireServer

/// The routes of sdk/swift/Schema/v1's methods, which the SDKs send every batch and settings call to: the paths
/// OneRPC gives them.
let sendRecordsPath = "/" + API.SendRecords.path
let getSettingsPath = "/" + API.GetSettings.path

/// The route of an SDK from before `SendRecords`.
let oldFormatPath = "/v1/batches"

extension Routes {
  /// The route an installed build of an SDK before `SendRecords` still sends to. Such an SDK drops a batch on 400 alone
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
        + "SDK before its current tag, which sends to \(sendRecordsPath)"
    ).response
  }

  /// The project a batch or a settings call is of, its rate limit taken: read of the key before the body is, so a call
  /// of no project's, or with the key of the other kind, costs no read. The path tells the kind it takes.
  func admitCaller(
    _ request: Request, on connection: CallersConnection, kind wanted: IngestKeyKind,
    at time: Timestamp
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
      IngestLimiter.Caller(project: project.id, kind: kind), from: address,
      at: time.rawValue / 1_000_000)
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
    throw busy(past: bound)
  }

  /// The address that a call with an app's key counts for, nil where `callerAddressHeader` is not set. The journal is told of a
  /// call on which the proxy did not name it.
  private func callersAddress(_ request: Request, on connection: CallersConnection) async
    -> CallersAddress?
  {
    guard let callerAddressHeader else { return nil }
    let (address, fault) = callerAddressHeader.address(
      in: request.headers, onAConnectionFrom: connection.channel.remoteAddress)
    if let fault {
      await callersLines.say(
        CallersAddressNotNamed(header: callerAddressHeader.name.rawName, found: fault),
        of: .addressNotNamed(fault))
    }
    return address
  }

  /// An app's batch or settings call.
  func ingest(_ request: Request, on connection: CallersConnection) async throws -> Response {
    let time = clock()
    let project = try await admitCaller(request, on: connection, kind: .app, at: time)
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

  func busy(past bound: CallsBound) -> APIError {
    APIError(
      status: .tooManyRequests, code: .busy,
      detail: "\(bound.wordsToTheCaller); send again after meta.retry_after_seconds",
      retryAfterSeconds: 1)
  }

  /// Answers a batch or a settings call by its body's JSON, inflated when gzipped, at most `batchLimitBytes` either way.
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

/// The handler of `SendRecords` and `GetSettings`: a batch planned, stored in one transaction and said in the
/// journal; a settings call answered with its service's settings.
struct IngestHandler: OneRPCSignedInHandler {
  let routes: Routes
  let time: Timestamp

  func sendRecords(_ input: API.SendRecords.Input, as project: Project) async throws(BatchFailure)
    -> API.SendRecords.Output
  {
    let plan: IngestPlan
    do throws(IngestRefusal) {
      plan = try await routes.service.plan(input)
    } catch {
      throw .refused(APIError(error))
    }
    let outcome: IngestOutcome
    let settings: ServiceSettings
    do throws(IngestFailure) {
      (outcome, settings) = try await routes.service.ingest(plan, project: project.id, now: time)
    } catch {
      switch error {
      case .refused(let refusal): throw .refused(APIError(refusal))
      case .tooManyNewReleases: throw .refused(tooManyNewReleases(at: time))
      case .unexpected(let error): throw .unexpected(error)
      }
    }
    switch outcome {
    case .stored(let stored):
      if stored.reports > 0 {
        routes.reportsStored()
      }
      await routes.callersLines.say(
        IngestStored(
          project: project.slug, batch: plan.batchID, lines: stored.lines,
          operations: stored.operations, pastKeep: stored.pastKeep, pastDay: stored.pastDay,
          pastDayUnread: stored.pastDayUnread.count,
          pastDayUnreadWhy: stored.pastDayUnread.isEmpty
            ? nil : Set(stored.pastDayUnread.map(\.rawValue)).sorted(),
          reports: stored.reports,
          duplicateReports: stored.duplicateReports,
          unreadable: plan.unreadable + stored.newReleasesLeftOut,
          releasesUnread: plan.releasesUnread,
          appBinariesLeftOut: plan.appBinariesLeftOut, deviceTextsCut: plan.deviceTextsCut,
          attributesLeftOut: plan.attributesLeftOut,
          debugIDsLeftOut: stored.debugIDsLeftOut,
          session: stored.session, deploy: stored.deploy?.rawValue),
        of: .ofProject(project.slug))
      journalDayReached(
        stored.dayReached, project: project, service: plan.service.rawValue, batch: plan.batchID)
    case .alreadyStored:
      await routes.callersLines.say(
        IngestAlreadyStored(project: project.slug, batch: plan.batchID),
        of: .ofProject(project.slug))
    }
    return API.SendRecords.Output(batchID: plan.batchID, settings: wire(settings))
  }

  func getSettings(_ input: API.GetSettings.Input, as project: Project) async throws(BatchFailure)
    -> API.GetSettings.Output
  {
    let plan: SettingsPlan
    do {
      plan = try Ingest.plan(input)
    } catch {
      throw .refused(APIError(error))
    }
    do throws(IngestFailure) {
      let (settings, deploy) = try await routes.service.recordInstall(
        answeringSettingsFor: plan, project: project.id, now: time)
      await routes.callersLines.say(
        SettingsAnswered(
          project: project.slug, service: plan.service.rawValue,
          version: CallersText(plan.release.version),
          build: CallersText(plan.release.build), counts: plan.counts, deploy: deploy?.rawValue),
        of: .ofProject(project.slug))
      return API.GetSettings.Output(settings: wire(settings))
    } catch {
      switch error {
      case .refused(let refusal): throw .refused(APIError(refusal))
      case .tooManyNewReleases: throw .refused(tooManyNewReleases(at: time))
      case .unexpected(let error): throw .unexpected(error)
      }
    }
  }
}

/// The refusal of a call whose own release is a new one past the day's most: 429, as an SDK keeps what is answered so and sends it
/// again. Whoever has the app may have named the others, so the journal counts such calls as it does any stranger's.
private func tooManyNewReleases(at time: Timestamp) -> APIError {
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

/// The settings as the wire says them.
func wire(_ settings: ServiceSettings) -> API.Settings {
  API.Settings(
    rate: settings.rate.rawValue, threshold: wire(settings.threshold),
    budgets: settings.budgets.map {
      API.OperationBudget(operation: $0.operation, milliseconds: $0.milliseconds)
    })
}

func wire(_ severity: Severity) -> API.LogSeverity {
  switch severity {
  case .info: .info
  case .warn: .warn
  case .error: .error
  case .fatal: .fatal
  }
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
    case .underTheThreshold(let parameter, let severity, let threshold):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(severity), under the launch's threshold \(threshold): a logged error is at or above it"
      )
    case .notARate(let parameter, let value):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(value): a sampling rate is a fraction \(SamplingRate.rangeWords)")
    case .rateNotHeld(let parameter, let value):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(value), a rate the service has not held in the last \(rateHeldFor / 86_400_000_000) days: send at the rate "
          + "GetSettings answers")
    case .notAnID(let parameter, let value, let hexDigits):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(shownArgument(value)), not \(hexDigits) lowercase hex digits")
    case .halfASpan(let parameter):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is missing: a line's traceID and spanID are sent together or not at all")
    case .under(let parameter, let value, let least):
      self = .parameter(.invalid, parameter, "\(parameter) is \(value), under its least, \(least)")
    case .over(let parameter, let value, let most):
      self = .parameter(.invalid, parameter, "\(parameter) is \(value), past its most, \(most)")
    case .tooManyCounted(let together, let most):
      self = .parameter(
        .invalid, "records",
        "the counted records of this batch say \(together) problems together, past the most of one batch, \(most)"
      )
    case .contextOfNoProblem(let parameter, let place):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is \(place), which is not the place in records of another record's report or operation"
      )
    case .contextFromTheSample(let parameter):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is set by a sampled launch, which sends every record of itself: leave it out")
    case .sessionOutsideTheSample(let parameter):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is true from a launch not sampled, which counts no session: send it false")
    case .outsideTheSample(let parameter):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is sent by a launch not sampled, which sends its problems alone and a line only as one's "
          + "context (contextOf)")
    case .looseLineOutsideTheSample(let parameter):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) is a line in no span with neither sampledAt nor errorSite: outside the sample a process sends "
          + "its logged errors alone")
    case .contextOfNoError(let parameter):
      self = .parameter(
        .invalid, parameter,
        "\(parameter) holds lines before a line that is no logged error: send them with one that has an errorSite"
      )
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
  /// The calls a second of the bound that it was past, the project's or one address's.
  var limit: Int
  /// Which of the two it was. An address's is said without the address.
  var detail: String
}

struct IngestStored: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "ingest: stored"
  var project: String
  var batch: String
  var lines: Int
  var operations: Int
  /// Problem operations counted and, past the keep rule, not stored.
  var pastKeep: Int
  /// Lines, operations and reports that the project's day had no room for: not stored, and counted but for a line and all
  /// that a debug build sends.
  var pastDay: Int
  /// The reports that came past the day and could not be read, which are counted nowhere.
  var pastDayUnread: Int
  /// Why, each reason once; nil of none.
  var pastDayUnreadWhy: [String]?
  var reports: Int
  var duplicateReports: Int
  var unreadable: Int
  var releasesUnread: Int
  var appBinariesLeftOut: Int
  var deviceTextsCut: Int
  var attributesLeftOut: Int
  var debugIDsLeftOut: Int
  /// Whether a session began with it, or with one of them.
  var session: Bool
  /// The deploy it made, or the newest that one of them made.
  var deploy: Int64?
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
    lines += earlier.lines
    operations += earlier.operations
    pastKeep += earlier.pastKeep
    pastDay += earlier.pastDay
    pastDayUnread += earlier.pastDayUnread
    let whys = (pastDayUnreadWhy ?? []) + (earlier.pastDayUnreadWhy ?? [])
    pastDayUnreadWhy = whys.isEmpty ? nil : Set(whys).sorted()
    reports += earlier.reports
    duplicateReports += earlier.duplicateReports
    unreadable += earlier.unreadable
    releasesUnread += earlier.releasesUnread
    appBinariesLeftOut += earlier.appBinariesLeftOut
    deviceTextsCut += earlier.deviceTextsCut
    attributesLeftOut += earlier.attributesLeftOut
    debugIDsLeftOut += earlier.debugIDsLeftOut
    session = session || earlier.session
    deploy = deploy ?? earlier.deploy
  }

  enum CodingKeys: String, CodingKey {
    case msg, project, batch, lines, operations, reports, unreadable, session, deploy, calls
    case pastKeep = "past_keep"
    case pastDay = "past_day"
    case pastDayUnread = "past_day_unread"
    case pastDayUnreadWhy = "past_day_unread_why"
    case duplicateReports = "duplicate_reports"
    case releasesUnread = "releases_unread"
    case appBinariesLeftOut = "app_binaries_left_out"
    case deviceTextsCut = "device_texts_cut"
    case attributesLeftOut = "attributes_left_out"
    case debugIDsLeftOut = "debug_ids_left_out"
  }
}

/// Says of a batch each bound of its project's day that it reached, which the batches after it do not.
func journalDayReached(_ rooms: [DayRoom], project: Project, service: String, batch: String) {
  for room in rooms {
    journal(DayFull(project: project.slug, service: service, batch: batch, stores: room))
  }
}

/// A batch reached a bound of what its project stores in a day: one line for each bound a day.
struct DayFull: JournalEvent {
  var level: JournalLevel { .notice }
  var msg = "ingest: day full"
  var project: String
  /// The batch that reached it, with its service, which need not be the one that sent the most.
  var service: String
  var batch: String
  /// What the day stores from the next batch on, until it is over (UTC).
  var stores: DayRoom
  var detail =
    "lines are not counted, nor is a report that cannot be read; all else is; vigil status says who sent the most of the "
    + "day and what lowers it"
}

/// A settings call answered: the release it named, whether its environment counts (a production call counts its
/// install among the release's), and the deploy that install made.
struct SettingsAnswered: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "settings: answered"
  var project: String
  var service: String
  var version: CallersText
  var build: CallersText
  var counts: Bool
  /// The deploy it made, or the newest that one of them made.
  var deploy: Int64?
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
    deploy = deploy ?? earlier.deploy
  }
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
