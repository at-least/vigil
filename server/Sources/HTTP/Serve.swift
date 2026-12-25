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
/// one whose body still comes once that has ended, for which it has `bodyStretch`. An address it cannot listen on throws `ListenFailure`.
public func serve(
  _ service: Service, host: String, port: Int, version: String,
  clock: @escaping @Sendable () -> Timestamp, reportsStored: @escaping @Sendable () -> Void,
  listening: @escaping @Sendable () -> Void, stopping: @escaping @Sendable () -> Void
) async throws {
  let api = Routes(
    service: service, version: version, reportsStored: reportsStored, clock: clock)
  let logger = Logger(label: "hummingbird")
  let application = Application(
    responder: CallbackResponder { (request: Request, context: CallersContext) in
      await api.respond(to: request, on: context.connection)
    },
    server: .http1(configuration: channelConfiguration()),
    configuration: ApplicationConfiguration(
      address: .hostname(host, port: port),
      availableConnectionsDelegate: OpenConnections(clock: clock)),
    onServerRunning: { channel in
      journal(Listening(host: host, port: channel.localAddress?.port, version: version))
      callAtTheSignal {
        stopping()
        Task { await api.uploads.stop() }
      }
      listening()
    }, logger: logger)
  do {
    try await application.runService()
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

/// What Hummingbird hands on with each request.
struct CallersContext: RequestContext {
  var coreContext: CoreRequestContextStorage
  let connection: CallersConnection

  init(source: ApplicationRequestContextSource) {
    coreContext = CoreRequestContextStorage(source: source)
    connection = CallersConnection(channel: source.channel)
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
