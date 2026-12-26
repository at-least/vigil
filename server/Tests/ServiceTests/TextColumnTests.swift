import Domain
import Foundation
import Reports
import Testing
import VigilWire

@testable import Grouping
@testable import Ingest
@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)
private let at = Date(timeIntervalSince1970: 1_765_400_000)

/// Far past every text's bound, and a tenth of what a body may be.
let long = String(repeating: "x", count: 500_000)
private let trace = "0af7651916cd43dd8448eb211c80319c"
private let install = "5d1c9e0a-3b2f-4c8d-9e7a-1f2b3c4d5e6f"

/// What a column may hold of what a batch says.
private enum Held {
  /// A caller's text, which the batches below fill: so many bytes at the most, and no fewer than a cut one has.
  case text(Int)
  /// JSON of callers' texts, in so many bytes at the most where none of them is escaped.
  case json(Int)
  /// The server's own word, an id or a number of a checked form, or JSON of those, which the batches below fill too.
  case checked
  /// Of a table that a person or an agent writes, or a look: no batch makes a row of it.
  case ofNoBatch
  /// Of a row that a batch makes, which leaves it NULL: a registration alone fills it.
  case ofARegistration
}

private let attributesJSON =
  (maxAttributes + 1) * (maxNameBytes + maxValueBytes + #"{"key":"","value":""},"#.utf8.count)

private let linesBeforeJSON = maxLinesBeforeOfApp * (maxMessageBytes + attributesJSON + 100)

private let columns: [(name: String, held: Held)] = [
  ("projects.slug", .ofNoBatch), ("ingest_keys.key", .ofNoBatch), ("ingest_keys.kind", .ofNoBatch),
  ("api_tokens.name", .ofNoBatch), ("api_tokens.scope", .ofNoBatch),
  ("services.name", .checked), ("services.kind", .checked), ("services.settings", .checked),
  ("releases.version", .text(maxReleaseTextBytes)), ("releases.build", .text(maxReleaseTextBytes)),
  ("releases.commits", .ofARegistration),
  ("releases.app_binaries", .json(2 + maxAppBinaries * (maxBinaryNameBytes + 3))),
  ("release_debug_ids.kind", .checked), ("release_debug_ids.debug_id", .checked),
  ("release_debug_ids.binary", .text(maxBinaryNameBytes)),
  ("instances.instance", .checked), ("instances.host", .text(maxReleaseTextBytes)),
  ("deploys.range", .checked), ("deploys.verification", .checked), ("batches.batch_id", .checked),
  (
    "batch_launches.launch",
    .json(200 + maxAppBinaries * (maxBinaryNameBytes + 3) + 2 * maxDeviceTextBytes)
  ),
  ("groups.fingerprint", .checked), ("groups.title", .text(maxTitleBytes)),
  ("groups.outcome", .checked),
  ("reports.instance", .checked), ("reports.kind", .checked), ("reports.dedupe_key", .checked),
  ("reports.trace_id", .checked), ("reports.blob_key", .checked),
  ("reports.symbolication", .json(maxReadReportBytes)),
  ("reports.span_id", .checked), ("reports.request_id", .text(maxNameBytes)),
  (
    "reports.logged",
    .json(200 + maxMessageBytes + maxSiteFrames * (3 * maxSourceNameBytes + 60))
  ),
  ("reports.attributes", .json(attributesJSON)), ("reports.before", .json(linesBeforeJSON)),
  ("run_names.name", .text(maxNameBytes)), ("run_names.kind", .checked),
  ("run_names.rule", .json(200 + maxNamedByARule * (3 * maxNameBytes + 60))),
  ("run_ends.part", .text(maxNameBytes)), ("run_ends.outcome", .checked),
  ("run_ends.word", .text(maxNameBytes)),
  ("runs.instance", .checked), ("runs.calls", .json(60 + maxCallsNamed * (maxNameBytes + 80))),
  ("runs.detail", .text(maxNameBytes)), ("runs.caller", .text("browser:".count + maxNameBytes)),
  ("runs.subject", .text(maxNameBytes)), ("runs.request_id", .text(maxNameBytes)),
  ("runs.before", .json(linesBeforeJSON)), ("run_hours.durations", .checked),
  ("sender_days.sender", .checked),
  // a crash's: the files of the native frames that decide its group, each with its binary's name
  (
    "unsymbolicated_minutes.missing",
    .json(40 + framesPerFingerprint * (maxBinaryNameBytes + 80))
  ),
  ("group_installs.instance", .checked),
  ("group_shares.dimension", .checked), ("group_shares.value", .text(maxDeviceTextBytes)),
  ("operations.instance", .checked), ("operations.trace_id", .checked),
  ("operations.span_id", .checked), ("operations.parent_span_id", .checked),
  ("operations.name", .text(maxNameBytes)), ("operations.outcome", .checked),
  ("operations.reason", .text(maxValueBytes)), ("operations.attributes", .json(attributesJSON)),
  ("operation_names.name", .text(maxNameBytes)), ("operation_minutes.name", .text(maxNameBytes)),
  ("operation_minutes.durations", .checked),
  ("lines.instance", .checked), ("lines.severity", .checked),
  ("lines.message", .text(maxMessageBytes)), ("lines.attributes", .json(attributesJSON)),
  ("lines.trace_id", .checked), ("lines.span_id", .checked),
  ("findings.subject", .ofNoBatch), ("findings.state", .ofNoBatch),
  ("findings.evidence", .ofNoBatch),
  ("finding_log.author", .ofNoBatch), ("finding_log.entry", .ofNoBatch),
  ("symbol_files.debug_id", .ofNoBatch), ("symbol_files.kind", .ofNoBatch),
  ("symbol_files.blob_key", .ofNoBatch),
  ("tool_days.tool", .ofNoBatch), ("tool_days.token", .ofNoBatch),
  ("symbolless_binaries.name", .ofNoBatch), ("symbolless_binaries.reason", .ofNoBatch),
]

/// The most bytes of a word, an id or JSON of a checked form.
private let mostOfAChecked = 1_024

private func launch(_ platform: API.Platform, version: String, build: String) -> API.Launch {
  // `withService` sets the rate of iOS, and Android's service has none set
  let rate = if case .ios = platform { 0.5 } else { 1.0 }
  return API.Launch(
    installID: install, version: version, build: build, environment: .production,
    osVersion: long, deviceModel: long, platform: platform, sampled: true, rate: rate,
    threshold: .error)
}

private let attributes = (0..<maxAttributes + 5).map {
  API.Attribute(key: "\($0)" + long.prefix(20_000), value: String(long.prefix(20_000)))
}

/// A batch of an app's whose every text is past its bound, but for the version and the build, which are at theirs.
private func appBatch(_ platform: API.Platform, _ reports: [API.BatchRecord]) throws -> IngestPlan {
  let release = String(repeating: "7", count: maxReleaseTextBytes)
  return try plan(
    API.SendRecords.Input(
      batchID: UUID().uuidString, launch: launch(platform, version: release, build: release),
      launchStart: true,
      records: [
        .line(
          API.LogLine(
            at: at, severity: .error, message: long, attributes: attributes, traceID: nil,
            spanID: nil, contextOf: nil)),
        .operation(
          API.Operation(
            name: long, traceID: trace, spanID: "b7ad6b7169203331",
            parentSpanID: "00f067aa0ba902b7", start: at,
            durationMs: 1, outcome: .failed, reason: long, attributes: attributes, count: 1)),
      ] + reports))
}

private func androidBatch() throws -> IngestPlan {
  let frame = "\n\tat " + long + ".b(C.kt:1)"
  // a thread dump of more than is kept of a read report
  let dump =
    "Subject: " + long + "\n\"main\" prio=5\n"
    + String(repeating: "  at \(long.prefix(2_000)).b(C.kt:1)\n", count: 800)
  return try appBatch(
    .android(API.AndroidBuild(r8MapID: String(repeating: "d", count: long.utf8.count))),
    [
      .loggedError(
        API.LoggedError(
          at: at, severity: .error, message: long, count: 1,
          site: .jvm(
            API.JVMSite(
              frames: (0..<maxSiteFrames + 3).map { _ in
                API.JVMFrame(className: long, method: long, file: long, line: 1)
              })))),
      .androidExit(
        API.AndroidExit(
          reason: 4, status: 0, importance: 100, pssKB: 0, rssKB: 0, at: at, description: long,
          processName: long, pid: 1, traceBase64: nil,
          javaStackTrace: String(long.prefix(60_000)) + ": " + long.prefix(60_000) + frame)),
      .androidExit(
        API.AndroidExit(
          reason: 6, status: 0, importance: 100, pssKB: 0, rssKB: 0, at: at, processName: long,
          pid: 2, traceBase64: Data(dump.utf8).base64EncodedString())),
    ])
}

/// An iPhone's crash of the most binaries and the most frames JSONDecoder reads, each of a binary of the app's own of the
/// longest name.
private func iosBatch() throws -> IngestPlan {
  let binaries = (0..<maxAppBinaries + 9).map {
    String("\($0)-" + long.prefix(maxBinaryNameBytes)).prefix(maxBinaryNameBytes)
  }.map(String.init)
  var stack = ""
  for name in binaries.prefix(200) {
    let root = stack.isEmpty ? "" : #","subFrames":[\#(stack)]"#
    stack =
      #"{"binaryUUID":"\#(name == binaries[0] ? long : UUID().uuidString)","binaryName":"\#(name)","offsetIntoBinaryTextSegment":7\#(root)}"#
  }
  let payload =
    #"{"crashDiagnostics":[{"diagnosticMetaData":{"terminationReason":"\#(long)"},"callStackTree":"#
    + #"{"callStacks":[{"threadAttributed":true,"callStackRootFrames":[\#(stack)]}]}}]}"#
  return try appBatch(
    .ios(API.IOSBuild(executableUUID: UUID().uuidString, appBinaries: binaries)),
    [
      .metricKitDiagnostic(API.MetricKitDiagnostic(payloadJSON: payload)),
      .loggedError(
        API.LoggedError(
          at: at, severity: .error, message: long, count: 1,
          site: .swift(API.SwiftSite(fileID: long, function: long, line: 1)))),
    ])
}

/// A timed batch of an app's: a failed run and an error, each with more lines before it than are kept.
private func timedAppBatch() throws -> TimedBatch {
  let line = API.LineBefore(at: at, severity: .error, message: long, attributes: attributes)
  let before = Array(repeating: line, count: maxLinesBeforeOfApp + 5)
  let release = String(repeating: "7", count: maxReleaseTextBytes)
  let frame = API.JVMFrame(className: long, method: long, file: long, line: 1)
  return try plan(
    API.SendBatch.Input(
      batchID: UUID().uuidString, sentAt: at,
      launch: API.AppLaunch(
        installID: install, version: release, build: release, environment: .production,
        osVersion: long, deviceModel: long, platform: .android(API.AndroidBuild()), startedAt: at),
      launchStart: true,
      records: [
        .operation(
          API.AppOperation(
            name: long, traceID: trace, spanID: "b7ad6b7169203331", start: at,
            durationMicroseconds: 1, outcome: .failed, word: long, before: before)),
        .loggedError(
          API.AppError(
            at: at, severity: .error, message: long, attributes: [], count: 1,
            site: .jvm(
              API.JVMSite(frames: Array(repeating: frame, count: maxSiteFrames + 3))),
            traceID: trace, spanID: "b7ad6b7169203331", before: before)),
      ]), arrival: now)
}

/// Every column that holds text is listed with what bounds it, so one added with none fails here; and each that holds a
/// caller's text is filled to its bound by batches of longer ones, so none is bounded in the list alone; and each that a
/// batch can fill is filled, so none is listed as what it is not.
@Test func everyTextOfABatchIsStoredInItsBound() async throws {
  try await withService { service, _, _ in
    let made = try await service.store.columns()
    let text = made.filter { ["TEXT", "JSONTEXT"].contains($0.declaredType) }
      .map { "\($0.table).\($0.name)" }
    #expect(text.sorted() == columns.map(\.name).sorted())
    /// The bytes of each row's text in a column, nil for NULL.
    func bytes(of name: String) async throws -> [Int?] {
      let parts = name.split(separator: ".").map(String.init)
      let first = try #require(made.first { $0.table == parts[0] }?.name)
      return try await service.store.storedRows(parts[0], [parts[1]], by: first).map {
        $0[0] == "NULL" ? nil : $0[0].utf8.count - "TEXT ".utf8.count
      }
    }
    var before: [[Int?]] = []
    for (name, _) in columns { before.append(try await bytes(of: name)) }
    for plan in [try androidBatch(), try iosBatch()] {
      #expect(plan.attributesLeftOut == 10)
      _ = try await service.ingest(plan, project: shop, now: now)
    }
    let ofServer = try longServerBatch()
    #expect(ofServer.attributesLeftOut == 25)
    _ = try await service.ingest(ofServer, project: shop, now: now)
    for timed in [try timedAppBatch(), try longTimedServerBatch(arrival: now)] {
      _ = try await service.ingest(timed, project: shop, now: now)
    }
    var framesLeftOut: [Int] = []
    var debugIDsLeftOut: [Int] = []
    while case .symbolicated(_, _, let kept)? = try await service.symbolicateNext(now: now) {
      framesLeftOut.append(kept.resolved.framesLeftOut)
      debugIDsLeftOut.append(kept.debugIDsLeftOut)
    }
    // of the stack the frame whose line its bound cut; of the dump, beside whose message there is room for 357 frames, each
    // its names of 1,029 bytes and `bytesPerFrame`, the others
    #expect(framesLeftOut == [0, 1, 443, 0, 0, 0])
    // of the crash alone, one of whose frames says an id as long as its other texts
    #expect(debugIDsLeftOut == [0, 0, 0, 1, 0, 0])
    for ((name, held), before) in zip(columns, before) {
      let after = try await bytes(of: name)
      let longest = after.compactMap(\.self).max() ?? 0
      switch held {
      case .text(let most):
        // a cut text is no more than the difference of two notes under its bound
        #expect((most - 7...most).contains(longest), "\(name) holds \(longest) bytes of \(most)")
      case .json(let most):
        #expect(
          (most / 2 + 1...most).contains(longest), "\(name) holds \(longest) bytes of \(most)")
      case .checked:
        #expect((1...mostOfAChecked).contains(longest), "\(name) holds \(longest) bytes")
      case .ofNoBatch:
        #expect(after == before, "a batch made a row of \(name)'s table")
      case .ofARegistration:
        #expect(after.count > before.count)
        let filled = after.compactMap(\.self)
        #expect(filled == [], "a batch filled \(name)")
      }
    }
  }
}
