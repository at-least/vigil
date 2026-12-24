import Logging

/// The two calls by which what a server logs and traces reaches vigil, each made once in a process, in the body that
/// `Vigil.run` is given. A server that makes neither compiles and runs, and sends nothing.
enum Bootstrap: CaseIterable {
  case logging, tracing

  /// What is known where it was not made. Not that it was not: a server's own bootstrap may give vigil's handler to
  /// Loggers of some labels alone, of which it made none yet.
  var fact: String {
    switch self {
    case .logging: "no Logger was given vigil.logHandler"
    case .tracing: "nothing took vigil.tracer"
    }
  }

  /// As the server writes it.
  var call: String {
    switch self {
    case .logging:
      "LoggingSystem.bootstrap { label in MultiplexLogHandler([StreamLogHandler.standardError(label: label), "
        + "vigil.logHandler]) }"
    case .tracing: "InstrumentationSystem.bootstrap(vigil.tracer)"
    }
  }

  /// What becomes of the one that the server makes already for itself.
  var change: String {
    switch self {
    case .logging:
      "its LoggingSystem.bootstrap to the one given, with its own handler in the place of StreamLogHandler.standardError"
    case .tracing: "its InstrumentationSystem.bootstrap to the one given"
    }
  }
}

extension Recorder {
  /// The calls that the server is not seen to have made, none where a line or a span was recorded.
  ///
  /// One that is quiet and set up right is told from one that forgot by what it asked its `Vigil` for: each call hands the
  /// system `vigil.logHandler` or `vigil.tracer`, which is in `Recording.given` from then on. `LoggingSystem` asks for the
  /// handler at each Logger made and not at its bootstrap, so a server that made none since is not known to have called it:
  /// a Logger is made here, by which its own set-up asks. A server that took one of the two and handed it to nothing is not
  /// told.
  func missingBootstraps() -> [Bootstrap] {
    if !with({ recording, _ in recording.hasRecorded || recording.given.contains(.logging) }) {
      // not under the lock, which the handler's asking takes
      _ = Logger(label: "vigil")
    }
    return with { recording, _ in
      recording.hasRecorded ? [] : Bootstrap.allCases.filter { !recording.given.contains($0) }
    }
  }
}
