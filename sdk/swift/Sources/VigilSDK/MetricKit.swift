import Foundation
import MetricKit

/// A diagnostic payload of MetricKit's, as the recorder takes it.
struct DiagnosticPayload: Sendable {
  /// Apple's own JSON of it.
  let json: Data
  /// Where the time that it tells of ends: a line logged later came after what it holds.
  let end: Date
}

/// Passes MetricKit's diagnostic payloads (crashes, hangs) on to vigil as Apple's own JSON: vigil keeps the
/// platform's report and maps it into no shape of its own. A diagnostic arrives at a launch after the one it is of,
/// and names its own app version and build. MetricKit calls a subscriber on a device only, never in a simulator.
final class MetricKitSubscriber: NSObject, MXMetricManagerSubscriber, Sendable {
  private let recorder: Recorder

  init(recorder: Recorder) {
    self.recorder = recorder
  }

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    recorder.report(
      diagnostics: payloads.map {
        DiagnosticPayload(json: $0.jsonRepresentation(), end: $0.timeStampEnd)
      })
  }
}
