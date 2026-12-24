import Foundation
import VigilWire

/// What vigil said to a batch, or to a call for the settings.
enum Sent: Equatable {
  /// Stored, or answered: the service's settings, which every answer carries.
  case stored(API.Settings)
  /// 400: vigil never stores this batch, which is deleted; or never answers this settings call, asked again at the
  /// next launch.
  case refused(String)
  /// Every other answer (401, 429, 503, a 200 that is not vigil's) and the network: the same batch, later.
  case later(String)
}

protocol Sender: Sendable {
  /// Sends `batch`, a sealed batch as LogQueue read it back, and answers what vigil said to it.
  func send(_ batch: API.SendRecords.Input) async -> Sent

  /// Asks for the install's settings, naming the release it runs.
  func ask(_ call: API.GetSettings.Input) async -> Sent
}

/// Sends a batch with the API's `sendRecords`, and asks for the settings with its `getSettings`, over URLSession,
/// plain: Foundation deflates and has no gzip frame.
struct HTTPSender: Sender {
  let url: URL
  let key: String
  let session: URLSession

  /// How long a call may take, its answer's last byte among it: a guess, measured on no app, which leaves a batch at its
  /// limit the time a slow network needs.
  static let callTimeout: TimeInterval = 5 * 60

  /// The session an app sends by. A call ends by `timeout`: URLSession's own wait begins anew at each byte and its limit
  /// of the whole is seven days, so an answer that trickles would hold up every send of the launch.
  static func session(timeout: TimeInterval = callTimeout) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForResource = timeout
    return URLSession(configuration: configuration)
  }

  /// The most of a reason a line carries: a proxy's page is said as it is, cut short.
  private static let maxReasonCharacters = 200

  func send(_ batch: API.SendRecords.Input) async -> Sent {
    await answer { (transport) async throws(Call) in
      try await transport.sendRecords(batch).settings
    }
  }

  func ask(_ call: API.GetSettings.Input) async -> Sent {
    await answer { (transport) async throws(Call) in
      try await transport.getSettings(call).settings
    }
  }

  /// What a call of the API throws.
  private typealias Call = OneRPCCallError<Transport.Failure>

  /// What vigil said to `call`.
  private func answer(
    _ call: @Sendable (Transport) async throws(Call) -> API.Settings
  ) async -> Sent {
    do {
      return .stored(try await call(Transport(base: url, key: key, session: session)))
    } catch {
      switch error {
      case .sendFailed(_, let failure):
        return .later(failure.description)
      case .unwritableInput(_, let why):
        // a call JSON cannot hold is one it never will
        return .refused(why.description)
      case .refused(_, let status, let error):
        let detail = error.errors.first?.detail ?? ""
        return Self.answered(status, reason: detail.isEmpty ? "no detail" : detail)
      case .unreadableAnswer(_, let response, _):
        // a proxy's page is no error body, and its 200 no stored batch
        return Self.answered(
          response.status, reason: String(decoding: response.body, as: UTF8.self))
      }
    }
  }

  /// What an answer that stored nothing means for the call, its reason cut short.
  private static func answered(_ status: Int, reason: String) -> Sent {
    let reason = reason.isEmpty ? "an empty body" : String(reason.prefix(maxReasonCharacters))
    return switch status {
    case 200: .later("http 200: not vigil's answer: \(reason)")
    case 400: .refused(reason)
    default: .later("http \(status): \(reason)")
    }
  }
}

/// The API's requests, POSTed to the server at `base` with the ingest key as a bearer.
private struct Transport: OneRPCSignedInTransport {
  let base: URL
  let key: String
  let session: URLSession

  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  func send(_ request: OneRPCRequest) async throws(Failure) -> OneRPCResponse {
    var http = URLRequest(url: base.appendingPathComponent(request.path))
    http.httpMethod = request.verb.rawValue
    http.setValue("application/json", forHTTPHeaderField: "Content-Type")
    http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    http.httpBody = request.body
    let answer: (Data, URLResponse)
    do {
      answer = try await session.data(for: http, delegate: NoRedirects())
    } catch {
      throw Failure(description: error.localizedDescription)
    }
    guard let response = answer.1 as? HTTPURLResponse else {
      throw Failure(description: "no HTTP response")
    }
    return OneRPCResponse(status: response.statusCode, body: answer.0)
  }
}

/// Follows no redirect: what answers at vigil's address may name any other, which would be sent the device's lines, and
/// whose 400 would delete them. The redirect is then the call's answer, which stored nothing.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? {
    nil
  }
}
