public import Ingest
public import VigilWire

/// Decodes the MetricKit payloads that the apps' batches bring, one at a time: the decoder holds `bytesPerJSONByteDecoded`
/// times a payload's bytes meanwhile, so all that the apps have room for (HTTP's `appBytesHeld`) would take half a gigabyte
/// together. That room bounds the wait too, some 1.9 s a payload of 5 MiB at its dearest, and as long again on a day that
/// stores counts alone, as a report is then read twice: for its release, and to be counted.
actor PayloadDecoder {
  func alone<Value: Sendable, Failure: Error>(
    _ decode: @Sendable () throws(Failure) -> Value
  ) throws(Failure) -> Value {
    try decode()
  }
}

extension Service {
  /// Plans an app's batch, one that brings a payload once those before it are decoded. The others wait for none.
  public func plan(_ batch: API.SendRecords.Input) async throws(IngestRefusal) -> IngestPlan {
    let bringsAPayload = batch.records.contains {
      if case .metricKitDiagnostic = $0 { true } else { false }
    }
    guard bringsAPayload else { return try Ingest.plan(batch) }
    return try await payloads.alone { () throws(IngestRefusal) in try Ingest.plan(batch) }
  }
}
