public import Domain
import Foundation
import Hummingbird
import HummingbirdCore
import Journal
import Logging
import NIOCore
public import Service

/// Serves the API on `host`:`port` (0 for any free port) until SIGTERM or SIGINT, saying the bound port in the
/// journal once it listens, and calling `listening` then; `reportsStored` is called after a batch stores a report, and
/// `clock` says the time. `stopping` is called at the signal: the requests under way are then answered before this returns,
/// one whose body still comes once that has ended, for which it has `bodyStretch`. `callerAddressHeader` names the address that a call
/// with an app's key counts for; without one the journal says that calls are counted by project alone. An address it cannot listen on throws `ListenFailure`.
public func serve(
  _ service: Service, host: String, port: Int, version: String,
  callerAddressHeader: CallerAddressHeader?, clock: @escaping @Sendable () -> Timestamp,
  reportsStored: @escaping @Sendable () -> Void,
  listening: @escaping @Sendable () -> Void, stopping: @escaping @Sendable () -> Void
) async throws {
  let api = Routes(
    service: service, version: version, callerAddressHeader: callerAddressHeader,
    reportsStored: reportsStored, clock: clock)
  if callerAddressHeader == nil {
    journal(CallsCountedByProjectAlone())
  }
  try await serve(api, host: host, port: port, listening: listening, stopping: stopping)
}

/// Serves `api`, and runs beside it what it does each second, until SIGTERM or SIGINT or until its task is cancelled.
func serve(
  _ api: Routes, host: String, port: Int, listening: @escaping @Sendable () -> Void,
  stopping: @escaping @Sendable () -> Void
) async throws {
  // both are cancelled as this function ends
  async let _: Void = api.callersLines.keepSaying()
  async let _: Void = api.limiter.keepForgetting(clock: api.clock)
  do {
    try await listen(
      host: host, port: port, most: maxConnections, idleTimeout: idleTimeout, clock: api.clock,
      answering: { request, connection in await api.respond(to: request, on: connection) },
      listening: { channel in
        journal(Listening(host: host, port: channel.localAddress?.port, version: api.version))
        callAtTheSignal {
          stopping()
          Task { await api.uploads.stop() }
        }
        listening()
      })
    await api.callersLines.sayAll()
  } catch let error as IOError where error.errnoCode == EADDRINUSE {
    throw ListenFailure.addressInUse
  } catch let error as IOError where error.errnoCode == EADDRNOTAVAIL {
    throw ListenFailure.noSuchAddress("\(error)")
  } catch let error as SocketAddressError.UnknownHost {
    throw ListenFailure.noSuchAddress("\(error)")
  } catch let error as SocketAddressError {
    throw ListenFailure.noSuchAddress("\(error)")
  } catch let error as IOError {
    throw ListenFailure.other("\(error)")
  }
}

/// Listens on `host`:`port` until SIGTERM or SIGINT, or until its task is cancelled, and answers each request by `answering`: at
/// most `most` connections are open, and one on which nothing comes for `idleTimeout` is closed. `listening` is called with the listening socket.
func listen(
  host: String, port: Int, most: Int, idleTimeout: TimeAmount,
  clock: @escaping @Sendable () -> Timestamp,
  answering: @escaping @Sendable (Request, CallersConnection) async -> Response,
  listening: @escaping @Sendable (any Channel) async -> Void
) async throws {
  let connections = OpenConnections(most: most, clock: clock)
  let application = Application(
    responder: CallbackResponder { (request: Request, context: CallersContext) in
      await answering(request, await connections.callers(context.channel))
    },
    server: HTTPServerBuilder { responder in
      WatchedHTTP1(
        http: HTTP1Channel(
          responder: responder, configuration: channelConfiguration(idleTimeout: idleTimeout)),
        connections: connections)
    },
    configuration: ApplicationConfiguration(
      address: .hostname(host, port: port),
      availableConnectionsDelegate: ConnectionsTaken(most: most, clock: clock)),
    onServerRunning: listening, logger: Logger(label: "hummingbird"))
  // it is cancelled as this function ends
  async let _: Void = connections.keepPlaces()
  try await application.runService()
}

/// What Hummingbird hands on with each request.
struct CallersContext: RequestContext {
  var coreContext: CoreRequestContextStorage
  let channel: any Channel

  init(source: ApplicationRequestContextSource) {
    coreContext = CoreRequestContextStorage(source: source)
    channel = source.channel
  }
}

/// Calls `stopping` at the first SIGTERM or SIGINT, which `runService` hears too and tells nobody of. It is begun once
/// `runService` hears them: a signal heard here alone would stop no server.
private func callAtTheSignal(_ stopping: @escaping @Sendable () -> Void) {
  for signal in [SIGTERM, SIGINT] {
    let source = DispatchSource.makeSignalSource(signal: signal)
    // the handler holds the source, which hears nothing once nobody does
    source.setEventHandler {
      stopping()
      source.cancel()
    }
    source.resume()
  }
}

/// Why serve could not listen on its address, in values the entry words: NIO's errors stay in this target.
public enum ListenFailure: Error {
  case addressInUse
  /// The host resolves to nothing, or to an address no interface of this machine has.
  case noSuchAddress(String)
  case other(String)
}

struct Listening: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "serve: listening"
  var host: String
  var port: Int?
  var version: String
}
