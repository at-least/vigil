import Domain
import Foundation
import VigilWire

@testable import Ingest

/// The install that sends `appBatch`.
let install = "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f"

private let sent = Date(timeIntervalSince1970: 1_765_400_000)

/// A time as the wire holds it.
func date(_ time: Timestamp) -> Date {
  Date(timeIntervalSince1970: Double(time.rawValue) / 1_000_000)
}

/// A batch of an Android app's, as its plan, unless another platform is named.
func appBatch(
  _ records: [API.AppRecord], id: String = UUID().uuidString, version: String = "2",
  environment: API.Environment = .production,
  platform: API.Platform = .android(API.AndroidBuild()), launchStart: Bool = false,
  from installID: String = install,
  at time: Timestamp = Timestamp(rawValue: 1_765_400_000_000_000)
) throws -> PlannedBatch {
  try plan(
    API.SendBatch.Input(
      batchID: id, sentAt: date(time),
      launch: API.AppLaunch(
        installID: installID, version: version, build: "1", environment: environment,
        osVersion: "16", deviceModel: "Pixel 10", platform: platform, startedAt: date(time)),
      launchStart: launchStart, records: records), arrival: time)
}

/// The record of an exit: a crash at `method` of a build that R8 did not process, whose group needs no file, unless `file`,
/// another reason or a whole stack is given. `release` is the version that it names itself.
func exit(
  _ pid: Int, of release: String? = nil, reason: Int = 4, file: String = "Cart.kt",
  method: String = "save", stack: String? = nil, before: [API.LineBefore] = [], at time: Date = sent
) -> API.AppRecord {
  let stack =
    stack ?? "java.lang.IllegalStateException: gone\n\tat app.shop.Cart.\(method)(\(file):8)\n"
  return .androidExit(
    API.AppExit(
      exit: API.AndroidExit(
        releaseVersion: release, releaseBuild: release.map { _ in "1" }, reason: reason, status: 0,
        importance: 100, pssKB: 0, rssKB: 0, at: time, processName: "p", pid: pid,
        javaStackTrace: reason == 4 ? stack : nil),
      before: before))
}

func appRun(
  _ name: String, _ outcome: API.Outcome = .ok, before: [API.LineBefore] = [], at time: Date = sent
) -> API.AppRecord {
  .operation(
    API.AppOperation(
      name: name, traceID: String(repeating: "a", count: 32), spanID: "b7ad6b7169203331",
      start: time, durationMicroseconds: 1, outcome: outcome,
      word: outcome == .ok ? nil : "declined",
      before: before))
}

func lineBefore(_ message: String, at time: Date = sent) -> API.LineBefore {
  API.LineBefore(at: time, severity: .info, message: message, attributes: [])
}
