import Foundation
public import Logging
import Tracing
import VigilServerWire

/// Records each logger call at `logLevel` or above: `Vigil.logHandler`, which goes beside the handler the server
/// already logs to, in a `MultiplexLogHandler`.
public struct VigilLogHandler: LogHandler {
  let recorder: Recorder

  /// Set by the logger that holds the handler: `info` until then, as swift-log's own handlers are.
  public var logLevel: Logger.Level = .info
  public var metadata: Logger.Metadata = [:]
  public var metadataProvider: Logger.MetadataProvider?

  init(recorder: Recorder) {
    self.recorder = recorder
  }

  public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  public func log(event: LogEvent) {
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
    let line = LoggedLine(
      line: API.ServerLine(
        at: Date(), severity: severity(of: event.level),
        message: cutBytes(event.message.description, to: maxMessageBytes),
        attributes: attributes(of: pairs.map { ($0.key, $0.value.description) })),
      site: API.ServerSite(
        fileID: event.file, function: event.function, line: Int(clamping: event.line)),
      span: ServiceContext.current?.localSpan)
    recorder.with { $0.log(line, at: $1) }
  }
}

/// swift-log's levels as vigil's four severities: its `notice` is a normal event worth noting, not a warning.
private func severity(of level: Logger.Level) -> API.ServerSeverity {
  switch level {
  case .trace, .debug, .info, .notice: .info
  case .warning: .warn
  case .error: .error
  case .critical: .fatal
  }
}
