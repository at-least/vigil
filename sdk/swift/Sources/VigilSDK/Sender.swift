import Foundation
import VigilWire

/// What vigil said to a batch, or to a call for the settings.
enum Sent: Equatable {
  /// Stored, or answered: the service's settings, which every answer carries.
  case stored(API.Settings)
  /// A 400 with vigil's error body: vigil never stores this batch, which is deleted; or never answers this settings
  /// call, asked again at the next launch.
  case refused(String)
  /// Every other answer (a 401, a 429, a 503, and whatever does not read as vigil's, a 200 and a 400 among them) and the
  /// network: the same batch, later.
  case later(String)
}

protocol Sender: Sendable {
  /// Sends `batch`, a sealed batch as LogQueue read it back, and answers what vigil said to it.
  func send(_ batch: API.SendRecords.Input) async -> Sent

  /// Asks for the install's settings, naming the release it runs.
  func ask(_ call: API.GetSettings.Input) async -> Sent
}

/// The most bytes of a reason a line carries: a proxy's page is said as it is, cut short. Of bytes, as one Character may be a
/// letter with any number of marks.
private let maxReasonBytes = 200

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
        let said = detail.isEmpty ? "no detail" : cutBytes(detail, to: maxReasonBytes)
        return status == 400 ? .refused(said) : .later("http \(status): \(said)")
      case .unreadableAnswer(_, let response, _):
        // a proxy's or a captive portal's, whose 200 stored no batch and whose 400 refused none: taken for vigil's, it
        // would delete the whole queue in one tick
        let page = String(decoding: response.body, as: UTF8.self)
        let said = page.isEmpty ? "an empty body" : cutBytes(page, to: maxReasonBytes)
        return .later("http \(response.status): not vigil's answer: \(said)")
      }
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

  /// The most bytes of an answer that are read: vigil's settings are far under it, and whatever else answers at its
  /// address would be held whole in the app's memory.
  private static let maxAnswerBytes = 64 << 10

  func send(_ request: OneRPCRequest) async throws(Failure) -> OneRPCResponse {
    var http = URLRequest(url: base.appendingPathComponent(request.path))
    http.httpMethod = request.verb.rawValue
    http.setValue("application/json", forHTTPHeaderField: "Content-Type")
    http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    http.httpBody = request.body
    do {
      let (bytes, answer) = try await session.bytes(for: http, delegate: NoRedirects())
      guard let response = answer as? HTTPURLResponse else {
        throw Failure(description: "no HTTP response")
      }
      var body = Data()
      for try await byte in bytes {
        guard body.count < Self.maxAnswerBytes else {
          bytes.task.cancel()
          throw Failure(
            description:
              "http \(response.statusCode): not vigil's answer: past \(Self.maxAnswerBytes) bytes")
        }
        body.append(byte)
      }
      return OneRPCResponse(status: response.statusCode, body: body)
    } catch let failure as Failure {
      throw failure
    } catch {
      throw Failure(description: error.localizedDescription)
    }
  }
}

/// Follows no redirect: what answers at vigil's address may name any other, which would be sent the device's lines
/// and the key. The redirect is then the call's answer, which stored nothing.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? {
    nil
  }
}
