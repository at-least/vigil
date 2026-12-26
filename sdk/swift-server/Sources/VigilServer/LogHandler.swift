import Foundation
import Logging
import Tracing
import VigilServerWire

/// Records each logger call at `logLevel` or above: `Vigil.logHandler`, which goes beside the handler the server
/// already logs to, in a `MultiplexLogHandler`. One at `warning` or above is an error; one below is held for an error that
/// may follow it, and sent with that alone.
struct VigilLogHandler: LogHandler {
  let recorder: Recorder

  /// Set by the logger that holds the handler: `info` until then, as swift-log's own handlers are.
  var logLevel: Logger.Level = .info
  var metadata: Logger.Metadata = [:]
  var metadataProvider: Logger.MetadataProvider?

  init(recorder: Recorder) {
    self.recorder = recorder
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    var pairs = metadata
    if let metadataProvider {
      pairs.merge(metadataProvider.get()) { $1 }
    }
    if let given = event.metadata {
      pairs.merge(given) { $1 }
    }
    if let error = event.error {
      // the names swift-log's own handler writes an error under
      pairs["error.message"] = "\(error)"
      pairs["error.type"] = "\(String(reflecting: type(of: error)))"
    }
    let (severity, errorSeverity) = severities(of: event.level)
    let line = LoggedLine(
      line: API.LineBefore(
        at: recorder.date(), severity: severity,
        message: sentText(event.message.description, to: maxMessageBytes),
        attributes: attributes(
          of: pairs.compactMap { key, value in
            sentValue(ofMetadata: value, under: key).map { (key, $0) }
          })),
      severity: event.file == flowLinesFile ? nil : errorSeverity,
      site: API.ServerSite(
        fileID: event.file, function: event.function, line: Int(clamping: event.line)),
      place: ServiceContext.current?.localSpan.map(LinePlace.init))
    recorder.log(line)
  }
}

/// What is sent of a line's metadata under `key`, nil where nothing is: the server's own words as they are, whatever the
/// key, but for the two that Hummingbird's `LogRequestsMiddleware` writes of each request: its whole URI, its query with
/// it, and the headers it is told to.
private func sentValue(ofMetadata value: Logger.Metadata.Value, under key: String) -> CutText? {
  switch key {
  case "hb.request.path": CutText(text: throughPath(value.description))
  case "hb.request.headers": loggedHeaders(value)
  default: words(of: value)
  }
}

/// swift-log's levels as vigil's severities of a line and of an error, which one below `warning` is not: its `notice` is a
/// normal event worth noting.
private func severities(of level: Logger.Level) -> (API.ServerSeverity, API.ErrorSeverity?) {
  switch level {
  case .trace, .debug, .info, .notice: (.info, nil)
  case .warning: (.warn, .warn)
  case .error: (.error, .error)
  case .critical: (.fatal, .fatal)
  }
}
