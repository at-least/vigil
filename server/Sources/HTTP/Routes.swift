import Domain
import Foundation
import Hummingbird
import Journal
import Service
import Tools

/// The routes: each request turned into a call of Service's with the server's own values, and its result into a
/// response.
struct Routes: Sendable {
  let service: Service
  let limiter = IngestLimiter()
  let bodies = Bodies()
  let uploads = Uploads()
  let strangersCalls = StrangersCalls()
  let healthAnswers = HealthAnswers()
  let version: String
  let reportsStored: @Sendable () -> Void
  /// The time now: main reads the clock and hands it here.
  let clock: @Sendable () -> Timestamp

  /// The routes of one fixed path, the tools' apart, which the table holds: another method on one is answered 405.
  static let routes: [(method: HTTPRequest.Method, path: String)] = [
    (.get, "/health"), (.post, sendRecordsPath), (.post, getSettingsPath),
    (.post, sendServerRecordsPath), (.post, getServerSettingsPath), (.post, "/mcp"),
    (.post, symbolsPath),
    (.post, "/api/v1/releases"), (.post, oldFormatPath),
  ]

  /// A HEAD is answered as the GET of its path without the body, so a probe that sends one reads the status a
  /// GET would and is no refusal in the journal.
  func respond(to request: Request, on connection: CallersConnection) async -> Response {
    guard request.method == .head else { return await respondWithBody(to: request, on: connection) }
    var head = request.head
    head.method = .get
    // of no route that a GET takes is the body read
    return await respondWithBody(
      to: Request(head: head, body: RequestBody(buffer: ByteBuffer())), on: connection
    )
    .createHeadResponse()
  }

  private func respondWithBody(to request: Request, on connection: CallersConnection) async
    -> Response
  {
    let path = request.uri.path
    do {
      switch (request.method, path) {
      case (.get, "/health"):
        return try await health()
      case (.post, sendRecordsPath), (.post, getSettingsPath):
        return try await ingest(request, on: connection)
      case (.post, sendServerRecordsPath), (.post, getServerSettingsPath):
        return try await ingestServer(request, on: connection)
      case (.post, oldFormatPath):
        return await refuseOldFormat(request, on: connection)
      case (.post, "/mcp"):
        let token = try await token(request, scope: .agent)
        return try await naming(token: token) {
          try await mcp(request, on: connection, token: token)
        }
      case (.post, symbolsPath):
        let token = try await token(request, scope: .ci)
        return try await naming(token: token) { try await uploadSymbolFile(request) }
      case (.post, "/api/v1/releases"):
        let token = try await token(request, scope: .ci)
        return try await naming(token: token) { try await register(request, on: connection) }
      default:
        if let tool = tools.first(where: { $0.path == path }),
          request.method.rawValue == tool.method.rawValue
        {
          let token = try await token(request, scope: .agent)
          let answer = try await naming(token: token) {
            try await withArguments(of: tool, in: request, on: connection) {
              await call(tool, $0, token: token)
            }
          }
          return response(
            answer.status, contentType: answer.contentType, answer.body,
            retryAfterSeconds: answer.retryAfterSeconds)
        }
        throw unrouted(request.method, path)
      }
    } catch {
      let refusal = APIError(of: error)
      await refused(request, refusal)
      return refusal.response
    }
  }

  /// A 405 for a path another method serves, else a 404.
  func unrouted(_ method: HTTPRequest.Method, _ path: String) -> APIError {
    let paths =
      Routes.routes
      + tools.map { (method: $0.method == .post ? HTTPRequest.Method.post : .get, path: $0.path) }
    let taken = paths.filter { $0.path == path }.map(\.method.rawValue)
    if !taken.isEmpty {
      return APIError(
        status: .methodNotAllowed, code: .methodNotAllowed,
        detail: "\(path) takes \(taken.joined(separator: " or ")), not \(method.rawValue)",
        isAStrangers: true)
    }
    return APIError(
      status: .notFound, code: .notFound,
      detail:
        "nothing at \(method.rawValue) \(shownArgument(path)): `vigil help` lists the commands, as MCP's "
        + "tools/list does", isAStrangers: true)
  }

  /// The token a request's `Authorization: Bearer` names, if it has `scope`.
  func token(_ request: Request, scope: TokenScope) async throws -> APIToken {
    let create =
      scope == .agent
      ? "vigil-admin token create <name>" : "vigil-admin token create <name> --scope ci"
    guard let secret = bearer(request) else {
      throw APIError(
        status: .unauthorized, code: .notAuthorized,
        detail: "send a \(scope.rawValue) token as Authorization: Bearer <token> (\(create))",
        isAStrangers: true)
    }
    guard let token = try await service.token(secret: secret) else {
      throw APIError(
        status: .unauthorized, code: .notAuthorized,
        detail: "the token is not one vigil knows: vigil-admin token list names the tokens",
        isAStrangers: true)
    }
    guard token.scope == scope else {
      throw APIError(
        status: .forbidden, code: .forbidden,
        detail:
          "the token \(token.name.rawValue) has scope \(token.scope.rawValue); \(request.uri.path) takes "
          + "a \(scope.rawValue) token (\(create))", token: token.name.rawValue)
    }
    return token
  }

  /// Runs `body`; a refusal or a failure of the server's it throws names `token` and `project` in the journal, so a
  /// dropped batch or a refused or failed release step is somebody's.
  func naming<T>(
    token: APIToken? = nil, project: String? = nil, _ body: () async throws -> T
  ) async throws -> T {
    do {
      return try await body()
    } catch {
      var refusal = APIError(of: error)
      refusal.token = refusal.token ?? token?.name.rawValue
      refusal.project = refusal.project ?? project
      throw refusal
    }
  }

  /// The journal's line of a body that was not read whole, of the project or the token it came with. One past its route's
  /// limit has none here: it is refused for what it is, as `Refused` says.
  func say(_ end: BodyEnd, path: String, project: String? = nil, token: String? = nil) async {
    let second = clock().rawValue / 1_000_000
    switch end {
    case .pastLimit:
      return
    case .cutOff(let read):
      guard let calls = await strangersCalls.count(.body(.cutOff), at: second) else { return }
      journal(BodyNotRead(msg: .cutOff, path: path, bytes: read, calls: calls))
    case .tooSlow(let read):
      guard let calls = await strangersCalls.count(.body(.tooSlow), at: second) else { return }
      journal(BodyNotRead(msg: .tooSlow, path: path, bytes: read, calls: calls))
    case .gaveWay(let read, let share, let isProjectAtItsHalf):
      guard let calls = await strangersCalls.count(.gaveWay(share), at: second) else { return }
      journal(
        BodyGaveWay(
          path: path, bytes: read, share: share, isProjectAtItsHalf: isProjectAtItsHalf,
          project: project, token: token, calls: calls))
    case .noRoom(let asked, let share, let isProjectAtItsHalf):
      guard let calls = await strangersCalls.count(.noRoom(share), at: second) else { return }
      journal(
        BodyNoRoom(
          path: path, bytes: asked, share: share, isProjectAtItsHalf: isProjectAtItsHalf,
          project: project, token: token, calls: calls))
    }
  }

  /// The journal's line of a refusal, but of one for a lost database, which `database: lost` says once. One that whoever
  /// likes makes as many of as they like has one a second at most, as journald drops every line of the unit past its rate,
  /// the server's own verdicts among them.
  func refused(_ request: Request, _ error: APIError) async {
    // every call that writes is refused so until vigil is started anew
    guard !error.isOfALostDatabase else { return }
    let path = request.uri.path
    if let end = error.bodyEnd {
      await say(end, path: path, project: error.project, token: error.token)
      return
    }
    let project = error.project ?? request.parameter("project")
    if let cause = error.cause {
      journal(
        Unexpected(
          method: request.method.rawValue, path: CallersText(path), error: cause,
          project: project.map(CallersText.init),
          token: error.token))
      return
    }
    // the rate limit's, which has a line of its own (`RateLimited`)
    if error.status == .tooManyRequests, ingestPaths.contains(path), !error.isAStrangers {
      return
    }
    var line = Refused(
      msg: ingestPaths.contains(path) ? .ingest : .api, method: request.method.rawValue,
      path: CallersText(path), status: Int(error.status.code), code: error.code,
      detail: error.detail,
      project: project.map(CallersText.init),
      token: error.token)
    if error.isAStrangers {
      guard
        let calls = await strangersCalls.count(
          .refused(
            line.msg, status: line.status, path: ownPaths.contains(path) ? path : nil,
            project: error.project), at: clock().rawValue / 1_000_000)
      else { return }
      line.calls = calls
    }
    journal(line)
  }
}

/// The methods an SDK calls, whichever of the two APIs they are of.
private let ingestPaths = [
  sendRecordsPath, getSettingsPath, sendServerRecordsPath, getServerSettingsPath,
]

/// The paths of vigil's own routes, the tools' among them.
private let ownPaths = Routes.routes.map(\.path) + tools.map(\.path)

struct Refused: JournalEvent {
  /// Whose call it was: an app's or a server's, or an agent's or CI's.
  enum Message: String, Encodable {
    case ingest = "ingest: refused"
    case api = "api: refused"
  }

  var level: JournalLevel { status >= 500 ? .error : .notice }
  var msg: Message
  var method: String
  var path: CallersText
  var status: Int
  var code: ErrorCode
  /// vigil's own words, each text of the caller's in them cut where it is quoted.
  var detail: String
  /// The project the key is of, or the one the request named.
  var project: CallersText?
  /// The token's name.
  var token: String?
  /// On the lines of a caller that may be anybody (`APIError.isAStrangers`): how many calls of one kind
  /// (`StrangersCalls.Kind.refused`) were refused since the line before this one, this one among them. The rest says the
  /// newest.
  var calls: Int?
}

struct Unexpected: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "api: unexpected"
  var method: String
  var path: CallersText
  var error: String
  /// As `Refused`'s: the project the key is of or the request named, and the token's name once it was read.
  var project: CallersText?
  var token: String?
}
