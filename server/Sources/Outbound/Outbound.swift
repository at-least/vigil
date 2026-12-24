import AsyncHTTPClient
public import Foundation
import NIOCore
import NIOHTTP1

/// One HTTP request vigil sends: the CLI's to its server and the harness's.
public struct OutboundRequest: Sendable {
  public enum Method: String, Sendable {
    case get = "GET"
    case head = "HEAD"
    case post = "POST"
  }

  public var method: Method
  public var url: URL
  public var headers: [(name: String, value: String)]
  public var body: Data?

  public init(
    method: Method, url: URL, headers: [(name: String, value: String)] = [], body: Data? = nil
  ) {
    self.method = method
    self.url = url
    self.headers = headers
    self.body = body
  }
}

public struct OutboundResponse: Sendable {
  public var status: Int
  public var headers: [(name: String, value: String)]
  public var body: Data

  /// The first value of a header, its name in any case.
  public func header(_ name: String) -> String? {
    headers.first { $0.name.lowercased() == name.lowercased() }?.value
  }
}

/// A URL's text without its query, which holds a call's every argument, a text to search for too: what is said of an
/// address names it alone.
public func withoutQuery(_ url: String) -> String {
  String(url.prefix { $0 != "?" && $0 != "#" })
}

public enum OutboundError: Error, Sendable, CustomStringConvertible {
  /// No answer came: the address refused, the name did not resolve, the connection broke.
  case unreachable(URL, reason: String)
  case timedOut(URL, after: Duration)
  case answerTooLarge(URL, limit: Int)

  public var description: String {
    switch self {
    case .unreachable(let url, let reason):
      "\(withoutQuery(url.absoluteString)) did not answer: \(reason)"
    case .timedOut(let url, let after):
      "\(withoutQuery(url.absoluteString)) did not answer within \(after)"
    case .answerTooLarge(let url, let limit):
      "\(withoutQuery(url.absoluteString)) answered more than \(limit) bytes"
    }
  }
}

/// The one client, for the process's life. It follows no redirect: an answer is the status the address gave, which a
/// caller reads, and no POST of the CLI's is sent on as a GET elsewhere.
private let client: HTTPClient = {
  var configuration = HTTPClient.Configuration.singletonConfiguration
  configuration.redirectConfiguration = .disallow
  // `send` bounds the whole call, a silence in it too
  configuration.timeout.read = nil
  return HTTPClient(eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: configuration)
}()

/// Sends `request` and reads its whole answer, at most `answerLimit` bytes, all of it within `timeout`; a redirect is an
/// answer, never followed.
public func send(
  _ request: OutboundRequest, timeout: Duration = .seconds(30), answerLimit: Int = 64 << 20
) async throws(OutboundError) -> OutboundResponse {
  var outgoing = HTTPClientRequest(url: request.url.absoluteString)
  outgoing.method = .init(rawValue: request.method.rawValue)
  for header in request.headers {
    outgoing.headers.add(name: header.name, value: header.value)
  }
  if let body = request.body {
    outgoing.body = .bytes(body)
  }
  let sent = outgoing
  do {
    return try await withThrowingTaskGroup(of: OutboundResponse.self) { group in
      group.addTask { try await wholeAnswer(to: sent, at: request.url, limit: answerLimit) }
      // AsyncHTTPClient's own deadline ends once the answer's head has come
      group.addTask {
        try await Task.sleep(for: timeout)
        throw OutboundError.timedOut(request.url, after: timeout)
      }
      defer { group.cancelAll() }
      guard let first = try await group.next() else {
        fatalError("the call's two tasks ended with neither an answer nor an error")
      }
      return first
    }
  } catch let error as OutboundError {
    throw error
  } catch {
    throw .unreachable(request.url, reason: String(describing: error))
  }
}

/// The answer to `request`, which is waited for until the task is cancelled.
private func wholeAnswer(
  to request: HTTPClientRequest, at url: URL, limit: Int
) async throws -> OutboundResponse {
  let response = try await client.execute(request, deadline: .distantFuture)
  var body = Data()
  for try await chunk in response.body {
    body.append(contentsOf: chunk.readableBytesView)
    if body.count > limit { throw OutboundError.answerTooLarge(url, limit: limit) }
  }
  return OutboundResponse(
    status: Int(response.status.code),
    headers: response.headers.map { (name: $0.name, value: $0.value) }, body: body)
}
