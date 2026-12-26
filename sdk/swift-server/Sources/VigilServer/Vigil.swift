import AsyncHTTPClient
public import Foundation
public import Logging
public import Tracing
// holds nothing: it is compiled before this module, and says which trait is off where a server's Package.swift forgot it
import VigilServerTrait
import VigilServerWire

/// vigil in a server's process: what it logs through swift-log and the spans swift-distributed-tracing's libraries make
/// are recorded and sent, by one call at the server's entry (DESIGN.md).
public struct Vigil: Sendable {
  /// What the server's process is, and where it sends.
  public struct Configuration: Sendable {
    public enum Environment: Sendable {
      /// Its records count.
      case production
      /// Its records are stored, and counted by nothing.
      case debug
    }

    /// vigil's address.
    public var url: URL
    /// The project's `server` ingest key (`vigil-admin key create <project> --kind server`).
    public var key: String
    /// The service's name in the project: a lower-case letter, then lower-case letters, digits and hyphens.
    public var service: String
    /// The commit the server was built from, which its deploy step registers.
    public var version: String
    public var environment: Environment
    /// The machine's name, by which an agent tells a cluster's processes apart: the system's host name unless given.
    public var host: String

    public init(
      url: URL, key: String, service: String, version: String, environment: Environment,
      host: String = ProcessInfo.processInfo.hostName
    ) {
      self.url = url
      self.key = key
      self.service = service
      self.version = version
      self.environment = environment
      self.host = host
    }
  }

  /// The longest that `run` still sends once its body has returned or thrown. What ends the process, a deploy step or a
  /// service manager, waits longer than this and the server's own stop together, or the last records are lost.
  public static let stopTimeout: Duration = .seconds(10)

  let recorder: Recorder

  /// For `InstrumentationSystem.bootstrap`.
  public var tracer: some Tracer {
    recorder.with { recording, _ in recording.give(for: .tracing) }
    return VigilTracer(recorder: recorder)
  }

  /// For `LoggingSystem.bootstrap`, beside the handler the server logs to.
  public var logHandler: some LogHandler {
    recorder.with { recording, _ in recording.give(for: .logging) }
    return VigilLogHandler(recorder: recorder)
  }

  /// Runs `body`, the whole of the server's life: it bootstraps logging and tracing with what it is given, and serves.
  /// What is recorded is sent every few seconds, and once more when `body` has returned or thrown, which may take
  /// `Vigil.stopTimeout`. That `body` returned is told to vigil as a stop that somebody asked for, and that it threw is
  /// not, by which vigil tells a process that was stopped from one that died: a server returns from `body` when it is
  /// told to stop. It throws what `body` throws, and `SetUpRefusal` before it calls `body` where vigil would
  /// refuse what the process sends. Where nothing was recorded and `body` did not bootstrap logging or tracing with
  /// what it is given, a line on standard error says so, a minute after the start and when `body` has returned. To learn
  /// whether logging was bootstrapped, `run` may make a Logger then, by the factory the server gave
  /// `LoggingSystem.bootstrap`, which is so called with the label `vigil`: nothing is logged to that Logger. What the
  /// SDK cannot do while it runs fails nothing of the server's: it is a line on standard error, or a count in vigil of what
  /// was thrown away.
  ///
  /// It changes how the process takes one signal, SIGPIPE, which a write to a pipe or a socket whose reader has gone
  /// raises, and whose default is to end the process. On Linux the whole process ignores it from the call on, after `run`
  /// has returned too, in place of what the server had set, so such a write fails with EPIPE: swift-nio does the same at
  /// the first socket a process makes with it. A program the server starts begins with the signal ignored too, as
  /// Foundation's `Process` does not set it back: one that counts on the signal to end it, as the first of a shell's pipe
  /// does, meets a failed write instead. A server that sets the signal otherwise in `body` can be ended by a line or a
  /// send of the SDK's. On macOS the process's signals stay as they are: at each line of its own the SDK turns the signal
  /// off for the open file that standard error is then, so for standard output too where both are one pipe, and for each
  /// program that shares it.
  public static func run<Result: Sendable>(
    _ configuration: Configuration, _ body: @Sendable (Vigil) async throws -> Result
  ) async throws -> Result {
    let process = try configuration.process(startedAt: Date())
    #if !canImport(Darwin)
      // here, as a send can fail, and be said on standard error, before swift-nio makes a socket; and at every call, as
      // swift-nio does it once in a process, and the server may have set the signal back since
      signal(SIGPIPE, SIG_IGN)
    #endif
    let client = HTTPClient(
      eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: clientConfiguration())
    let recorder = Recorder(say: sayOnStandardError)
    let sender = Sender(
      recorder: recorder, process: process, address: configuration.url.absoluteString,
      transport: HTTPTransport(client: client, base: configuration.url, key: configuration.key),
      say: sayOnStandardError)
    let outcome = await withTaskGroup(of: Void.self) { group in
      group.addTask { await sender.run() }
      let outcome: Swift.Result<Result, any Error>
      do {
        outcome = .success(try await body(Vigil(recorder: recorder)))
      } catch {
        outcome = .failure(error)
      }
      group.cancelAll()
      return outcome
    }
    // in a task of its own: a server is stopped by cancelling the task this runs in, and a cancelled one sends nothing
    await Task {
      let hasReturned = if case .success = outcome { true } else { false }
      // a body that threw may have ended before it came to its calls
      if hasReturned {
        await sender.sayMissingBootstraps()
      }
      await sender.finish(isAskedFor: hasReturned)
      do {
        try await client.shutdown()
      } catch {
        sayOnStandardError("its HTTP client did not shut down: \(error)")
      }
    }.value
    return try outcome.get()
  }

  init(recorder: Recorder) {
    self.recorder = recorder
  }

  static func clientConfiguration() -> HTTPClient.Configuration {
    var configuration = HTTPClient.Configuration()
    // else it takes the tracer the process has by now, and each send is a span of the server's: none where the server sets
    // its tracer up in the body `run` is given, which runs after this, but one that was set up before `run`, or in the body
    // of another `run`
    configuration.tracing.tracer = nil
    configuration.redirectConfiguration = .disallow
    // a connection that is refused, or whose name does not resolve, is the sender's to try again, after its own wait: else
    // it takes all of `requestTimeout`, and the sender is told that the time was over and not what refused it. By the first
    // the client makes no new try of its own. The second is of macOS alone, whose client is Network.framework's and within
    // one try waits for the network to change: AsyncHTTPClient recommends that wait, which serves a caller that does not
    // try again by itself
    configuration.connectionPool.retryConnectionEstablishment = false
    configuration.networkFrameworkWaitForConnectivity = false
    return configuration
  }
}

/// Every text of it leaves the key out, and a url that holds a user or a password, as a server may log what it was set up
/// with, and a line goes to vigil too.
extension Vigil.Configuration: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  public var description: String {
    "Vigil.Configuration(url: \(shownURL), key: not shown, service: \(service), version: \(version), "
      + "environment: \(environment), host: \(host))"
  }

  public var debugDescription: String { description }

  /// What `dump` prints.
  // lookup: a Mirror takes KeyValuePairs, which keep the order they are written in
  public var customMirror: Mirror {
    Mirror(
      self,
      children: [
        "url": shownURL, "key": "not shown", "service": service, "version": version,
        "environment": environment, "host": host,
      ], displayStyle: .struct)
  }
}

/// Writes a line where the server's operator reads it, or drops it where the write fails (a full disk): it is the last
/// place the SDK can say anything, so nothing is left to say that in, and the server goes on. FileHandle's `write(_:)`
/// stops the process on the same failure.
///
/// Where standard error is a pipe whose reader has gone, the write fails too, and raises no SIGPIPE, which would end the
/// server: on Linux `Vigil.run` has the process ignore the signal, and on macOS it is turned off for what standard error is
/// at this line, as the server may have put another file in its place, and not for the process. Each is what swift-nio does
/// for its sockets there.
@Sendable func sayOnStandardError(_ line: String) {
  #if canImport(Darwin)
    // refused where standard error is closed, or a socket whose reader has gone: the line is dropped. By its number, as
    // FileHandle's `fileDescriptor` ends the process where the server closed that handle: it raises an Objective-C
    // exception, which Swift cannot catch
    guard fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1) != -1 else { return }
  #endif
  do {
    try FileHandle.standardError.write(contentsOf: Data("vigil: \(line)\n".utf8))
  } catch {
    // dropped, as the doc comment says
  }
}

/// Why `Vigil.run` does not start: vigil would refuse every batch of such a process, or a full one, as its version and its
/// host go with each.
public enum SetUpRefusal: Error, Equatable, CustomStringConvertible {
  /// The settings refused when they are "", and the version and the host when they are longer than any real one.
  public enum Setting: Sendable {
    case key, version, host

    fileprivate var wanted: String {
      switch self {
      case .key:
        "the project's server key, which vigil-admin key create <project> --kind server prints"
      case .version: "the commit the server was built from, as its deploy step registers it"
      case .host: "the machine's name"
      }
    }
  }

  case notAURL(String)
  /// The url holds a user or a password: the refusal holds nothing of it, as this is printed.
  case namesAUser
  case notAServersName(String)
  /// The setting is "".
  case empty(Setting)
  /// The setting has `bytes`, more than the `most` that vigil's SDK takes of one: a file read by mistake, as a rule.
  case tooLong(Setting, bytes: Int, most: Int)
  /// The key is another text than vigil makes: the refusal holds nothing of it, as this is printed.
  case notAKey

  public var description: String {
    switch self {
    case .notAURL(let url):
      "vigil's url is \"\(url)\", which is no http or https URL with a host: give vigil's address, as https://vigil.example.com"
    case .namesAUser:
      "vigil's url holds a user or a password, before an @, and is not shown here for that: give vigil's address without "
        + "them, as https://vigil.example.com, as vigil knows a server by its key alone"
    case .notAServersName(let name):
      "vigil's service is \"\(name)\", which vigil refuses as a server's name: give a lower-case letter, then lower-case "
        + "letters, digits and hyphens, at most \(maxNameLength) in all, and no app's: "
        + AppPlatform.allCases.map(\.rawValue).joined(separator: " and ") + " name the apps"
    case .empty(let setting):
      "vigil's \(setting) is empty: give \(setting.wanted)"
    case .tooLong(let setting, let bytes, let most):
      "vigil's \(setting) has \(bytes) bytes, of \(most) at most: give \(setting.wanted), and not the text of a file that "
        + "holds more"
    case .notAKey:
      "vigil's key is no key of vigil's, and is not shown here: a key is \(keyLength) lower-case hex digits and nothing "
        + "else, no space and no line's end, which one read from a file or made with echo has: give "
        + SetUpRefusal.Setting.key.wanted
    }
  }
}

extension Vigil.Configuration {
  fileprivate var isHTTPWithAHost: Bool {
    ["http", "https"].contains(url.scheme?.lowercased()) && url.host()?.isEmpty == false
  }

  /// Whether the url holds a user or a password; of one that is no http URL with a host, as `user:password@vigil` reads,
  /// whether it holds the @ they stand before.
  fileprivate var holdsAUser: Bool {
    url.user() != nil || url.password() != nil
      || (!isHTTPWithAHost && url.absoluteString.contains("@"))
  }

  fileprivate var shownURL: String {
    holdsAUser ? "not shown, as it holds a user or a password" : url.absoluteString
  }

  /// The process as each batch names it, an instance of its own at each start.
  func process(startedAt: Date) throws(SetUpRefusal) -> API.ServerProcessRun {
    guard !holdsAUser else { throw .namesAUser }
    guard isHTTPWithAHost else { throw .notAURL(url.absoluteString) }
    guard isServersName(service) else { throw .notAServersName(service) }
    if key.isEmpty { throw .empty(.key) }
    guard isKey(key) else { throw .notAKey }
    let texts: [(SetUpRefusal.Setting, String)] = [(.version, version), (.host, host)]
    for (setting, text) in texts {
      if text.isEmpty { throw .empty(setting) }
      let bytes = text.utf8.count
      if bytes > maxSetUpBytes { throw .tooLong(setting, bytes: bytes, most: maxSetUpBytes) }
    }
    return API.ServerProcessRun(
      service: service, version: version,
      environment: environment == .production ? .production : .debug,
      instance: UUID().uuidString.lowercased(), host: host, startedAt: startedAt)
  }
}

/// The apps' services, by which vigil tells an app's name from a server's: its own `AppPlatform`.
private enum AppPlatform: String, CaseIterable {
  case ios, android
}

private func isServersName(_ text: String) -> Bool {
  isName(text) && AppPlatform(rawValue: text) == nil
}
