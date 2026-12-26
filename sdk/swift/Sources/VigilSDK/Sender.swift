import Foundation
import VigilWire

/// What vigil said to a batch.
enum Sent: Equatable {
  /// Stored, now or before.
  case stored
  /// A 400 with vigil's error body: vigil never stores this batch, which is deleted.
  case refused(String)
  /// Every other answer (a 401, a 429, a 503, and whatever does not read as vigil's or is longer than is read of one, a 200
  /// and a 400 among them) and the network: the same batch, later. `after` is the time to wait that a 429 or a 503 named, nil
  /// where none did.
  case later(String, after: Duration? = nil)
}

protocol Sender: Sendable {
  /// Sends `batch`, and answers what vigil said to it.
  func send(_ batch: API.SendBatch.Input) async -> Sent
}

/// The most bytes of a reason a line carries: a proxy's page is said as it is, cut short. Of bytes, as one Character may be a
/// letter with any number of marks.
private let maxReasonBytes = 200

/// The most bytes of an answer that are read: vigil's own is far under it, and whatever else answers at its address would be
/// held whole in the app's memory.
private let maxAnswerBytes = 64 << 10

/// Sends a batch with the API's `sendBatch` over URLSession, plain: Foundation deflates and has no gzip frame.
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

  func send(_ batch: API.SendBatch.Input) async -> Sent {
    let transport = Transport(base: url, key: key, session: session)
    do {
      let stored = try await transport.sendBatch(batch).batchID
      // by bytes, as the name is as long as the answer's writer made it, and one of marks takes a comparison of Strings long
      return stored.utf8.elementsEqual(batch.batchID.utf8)
        ? .stored : .later("http 200: not vigil's answer: it names another batch")
    } catch {
      switch error {
      case .sendFailed(_, .cutAnswer(let status, let beginning)):
        let said = cutBytes(beginning, to: maxReasonBytes)
        return .later(
          "http \(status): not vigil's answer, as it is longer than \(maxAnswerBytes) bytes: \(said)",
          after: Self.timeToWait(namedBy: status, head: await transport.retryAfter))
      case .sendFailed(_, .noAnswer(let why)):
        // among them a call that broke as what answered closed before it had read the body: no other call asks for its
        // answer, as all it could tell is the time to wait that a 429 names
        return .later(why)
      case .unwritableInput(_, let why):
        // a batch JSON cannot hold is one it never will
        return .refused(why.description)
      case .refused(_, let status, let error):
        let first = error.errors.first
        let detail = first?.detail ?? ""
        let said = detail.isEmpty ? "no detail" : cutBytes(detail, to: maxReasonBytes)
        return status == 400
          ? .refused(said)
          : .later(
            "http \(status): \(said)",
            after: Self.timeToWait(
              namedBy: status, head: await transport.retryAfter,
              body: first?.meta?.retryAfterSeconds))
      case .unreadableAnswer(_, let response, _):
        // a proxy's or a captive portal's, whose 200 stored no batch and whose 400 refused none: taken for vigil's, it
        // would delete the whole queue in one tick
        let page = String(decoding: response.body, as: UTF8.self)
        let said = page.isEmpty ? "an empty body" : cutBytes(page, to: maxReasonBytes)
        return .later(
          "http \(response.status): not vigil's answer: \(said)",
          after: Self.timeToWait(namedBy: response.status, head: await transport.retryAfter))
      }
    }
  }

  /// The time that a `status` which means later names, in its `head` or else in its `body`: the first of the two numbers of
  /// seconds that is a time to wait, nil where neither is. One longer than any backoff is cut to one by who waits.
  private static func timeToWait(namedBy status: Int, head: Int?, body: Int? = nil) -> Duration? {
    // too many requests, and unavailable
    guard status == 429 || status == 503,
      let seconds = [head, body].compactMap(\.self).first(where: { $0 > 0 })
    else { return nil }
    return .seconds(seconds)
  }
}

/// One call of the API, POSTed to the server at `base` with the ingest key as a bearer. An actor, as it keeps what the
/// answer's head says, which the API's client gives on to nobody.
private actor Transport: OneRPCSignedInTransport {
  private let base: URL
  private let key: String
  private let session: URLSession
  /// What the answer's `Retry-After` says, where it is a number of seconds.
  private(set) var retryAfter: Int?

  init(base: URL, key: String, session: URLSession) {
    self.base = base
    self.key = key
    self.session = session
  }

  enum Failure: Error {
    /// No whole answer came, and why.
    case noAnswer(String)
    /// An answer of more than `maxAnswerBytes`, whose `beginning` is what was read.
    case cutAnswer(status: Int, beginning: String)
  }

  func send(_ request: OneRPCRequest) async throws(Failure) -> OneRPCResponse {
    var http = URLRequest(url: base.appendingPathComponent(request.path))
    http.httpMethod = request.verb.rawValue
    http.setValue("application/json", forHTTPHeaderField: "Content-Type")
    http.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    http.httpBody = request.body
    do {
      let (bytes, answer) = try await session.bytes(for: http, delegate: NoRedirects())
      guard let response = answer as? HTTPURLResponse else {
        throw Failure.noAnswer("no HTTP response")
      }
      retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap {
        Int($0.trimmingCharacters(in: .whitespaces))
      }
      var body = Data()
      for try await byte in bytes {
        guard body.count < maxAnswerBytes else {
          bytes.task.cancel()
          // thrown before the API's client reads it: up to the cut it may be JSON of vigil's
          throw Failure.cutAnswer(
            status: response.statusCode, beginning: String(decoding: body, as: UTF8.self))
        }
        body.append(byte)
      }
      return OneRPCResponse(status: response.statusCode, body: body)
    } catch let failure as Failure {
      throw failure
    } catch {
      throw .noAnswer(error.localizedDescription)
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
