import Foundation
import Hummingbird
import Logging
import NIOCore
import Tracing
import VigilServer

/// A server as a user's is, set up as DESIGN.md says: Hummingbird, its spans and log lines vigil's by the servers' SDK. The
/// acceptance tests run it beside vigil. Four things of it are for those tests alone, and a server needs none of them: the
/// context `RequestOfACaller`, by which Hummingbird records each caller's address, in whose place `Router()` does;
/// `recordedHeaders`, which its two middlewares are told to record; the routes of what a test reads or needs done, `/caller`,
/// `/tracestate` and `/exit`; and `onServerRunning`, which prints the port that the tests' harness waits for.
@main
struct TracedServer {
  static func main() async throws {
    let environment = ProcessInfo.processInfo.environment
    func setting(_ name: String) -> String {
      if let value = environment[name] { return value }
      refuse("\(name) is not set: TracedServer reads VIGIL_URL, VIGIL_KEY and SERVICE")
    }
    let (address, key, service) = (setting("VIGIL_URL"), setting("VIGIL_KEY"), setting("SERVICE"))
    guard let url = URL(string: address) else { refuse("VIGIL_URL is no URL: \(address)") }
    let configuration = Vigil.Configuration(
      url: url, key: key, service: service, version: "1f0e", environment: .production)
    try await Vigil.run(configuration) { vigil in
      LoggingSystem.bootstrap { label in
        MultiplexLogHandler([
          StreamLogHandler.standardError(label: label), vigil.logHandler,
        ])
      }
      InstrumentationSystem.bootstrap(vigil.tracer)
      let router = Router(context: RequestOfACaller.self)
      router.add(middleware: TracingMiddleware(recordingHeaders: recordedHeaders))
      // what a request of this server's would carry on: none until it holds its settings
      router.get("/tracestate") { _, _ in
        var tracestate = ""
        InstrumentationSystem.instrument.inject(
          ServiceContext.current ?? .topLevel, into: &tracestate, using: Tracestate())
        return tracestate
      }
      // the caller as the middleware puts it on the request's span: its address, then its port; and headers of an answer
      // that a server's sign-in would write. This route's requests alone are logged by Hummingbird too, so that the tests
      // of the others count the server's own lines
      let logged = router.group().add(
        middleware: LogRequestsMiddleware(.info, includeHeaders: .some(recordedHeaders)))
      logged.get("/caller") { _, context in
        let caller = context.remoteAddress
        var headers = HTTPFields()
        headers[.cacheControl] = "no-store"
        headers[values: .setCookie] = ["session=s3cret-answered", "theme=s3cret-answered-too"]
        return EditedResponse(
          headers: headers,
          response: "\(caller?.ipAddress ?? "none") \(caller?.port ?? 0)")
      }
      // an end that no stop asked for, once the server serves
      router.get("/exit") { _, _ -> String in
        FileHandle.standardError.write(Data("ended by /exit\n".utf8))
        exit(3)
      }
      router.get("/cart") { _, context in
        context.logger.info("cart.read items=3")
        return "3"
      }
      router.get("/orders") { _, _ in "[]" }
      router.post("/orders") { _, context in
        try withSpan("stock.reserve") { _ in
          context.logger.error("orders.place_fail reason=no_stock")
          throw HTTPError(.internalServerError, message: "no stock")
        }
        return ""
      }
      let app = Application(
        router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)),
        onServerRunning: { channel in
          // the line the harness reads of vigil's own journal
          print(
            #"{"msg":"serve: listening","port":\#(channel.localAddress?.port ?? 0)}"#)
          fflush(nil)
        }, logger: Logger(label: "traced-server"))
      // a SIGTERM ends it, and the run around it sends what is left
      try await app.runService()
    }
  }
}

private func refuse(_ why: String) -> Never {
  FileHandle.standardError.write(Data("\(why)\n".utf8))
  exit(2)
}

/// The three headers that the SDK never sends, and one that it does. Their type is named by way of `HTTPFields`, which
/// Hummingbird exports: it exports no `HTTPField`, and the gate refuses an import of HTTPTypes here.
private let recordedHeaders: [HTTPFields.Element.Name] = [
  .authorization, .cookie, .setCookie, .cacheControl,
]

/// A request with its caller's address, which Hummingbird's middleware puts on the request's span where the context holds
/// one: the SDK sends none of it, which a test of vigil's asks here.
private struct RequestOfACaller: RemoteAddressRequestContext {
  var coreContext: CoreRequestContextStorage
  let remoteAddress: SocketAddress?

  init(source: Source) {
    coreContext = .init(source: source)
    remoteAddress = source.channel.remoteAddress
  }
}

/// The one header of a request.
private struct Tracestate: Injector {
  func inject(_ value: String, forKey key: String, into carrier: inout String) {
    if key == "tracestate" {
      carrier = value
    }
  }
}
