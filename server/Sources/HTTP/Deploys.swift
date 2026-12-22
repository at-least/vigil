import Domain
import Foundation
import Hummingbird
import Journal
import NIOCore
import Service
import Tools

/// A registration's body: one SHA a line, as `git log --format=%H` prints a release's commits.
let registrationLimitBytes = 4 << 20

extension Routes {
  func register(_ request: Request) async throws -> Response {
    func required(_ name: String) throws(APIError) -> String {
      guard let value = request.uri.queryParameters[Substring(name)].map(String.init),
        !value.isEmpty
      else {
        throw .parameter(
          .required, name,
          "\(name) is required: POST "
            + "/api/v1/releases?project=<slug>&service=<service>&version=<version>&build=<build> (a server's "
            + "without build) with the release's commits, newest first, one a line")
      }
      return value
    }
    let slug = try required("project")
    let serviceName = try required("service")
    let version: String
    let build: String
    switch ServiceKind(named: serviceName) {
    case .app:
      version = try required("version")
      build = try required("build")
    case .server:
      guard isName(serviceName) else {
        throw APIError.parameter(
          .invalid, "service",
          "service is \(serviceName): an app's release is registered as "
            + AppPlatform.allCases.map(\.rawValue).joined(separator: " or ")
            + ", and a server's by the name its SDK is configured with: a lower-case letter, then lower-case letters, "
            + "digits and hyphens, at most \(maxNameLength)")
      }
      version = try required("version")
      if let build = request.uri.queryParameters["build"] {
        throw APIError.parameter(
          .invalid, "build",
          "build is \(build.isEmpty ? "empty" : String(build)), and \(serviceName) is a server's service, whose release is its version alone: leave "
            + "build out, or register an app's release as "
            + AppPlatform.allCases.map(\.rawValue).joined(separator: " or "))
      }
      build = ""
    }
    let body: String
    do {
      body = String(
        decoding: try await request.body.collect(upTo: registrationLimitBytes).readableBytesView,
        as: UTF8.self)
    } catch is NIOTooManyBytesError {
      throw APIError(
        status: .badRequest, code: .invalid,
        detail: "a registration is at most \(registrationLimitBytes) bytes of commits")
    }
    let commits: [CommitSHA]
    do {
      commits = try await service.register(
        slug: slug, service: serviceName, version: version, build: build, commits: body,
        now: clock())
    } catch {
      throw words(error)
    }
    journal(
      Registered(
        project: slug, service: serviceName, version: version, build: build, commits: commits.count)
    )
    return jsonResponse(.ok, encoded(RegistrationAnswer(commits: commits.count)))
  }

  func words(_ refusal: RegistrationRefusal) -> APIError {
    switch refusal {
    case .noProject(let slug):
      APIError(
        status: .notFound, code: .notFound,
        detail: "no project is named \(slug): vigil-admin project create \(slug) creates it",
        parameter: "project")
    case .notACommit(let line, let text):
      APIError(
        status: .badRequest, code: .invalid,
        detail:
          "line \(line) of the body, \(text), is no commit's SHA: send git log --format=%H, one SHA a line"
      )
    case .noCommits:
      APIError(
        status: .badRequest, code: .invalid,
        detail: "the body holds no commit: send git log --format=%H -n 1000")
    case .storage(let error):
      .unexpected(cause: error)
    }
  }

  func deploys(_ arguments: Arguments, now: Timestamp) async throws -> Data {
    // a deploy's row holds its verdict and evidence and is never swept
    let asked = try askedWindow(arguments, kept: nil, now: now)
    let rows: [DeployRow]
    do {
      rows = try await service.deploys(
        slug: arguments["project"] ?? "", window: asked, limit: maxDeployRows)
    } catch {
      throw words(error)
    }
    return encoded(
      DeploysJSON(
        about: About(window: asked, noData: rows.isEmpty), rows: rows.map(DeployJSON.init)))
  }
}

struct Registered: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "releases: registered"
  var project: String
  var service: String
  var version: String
  var build: String
  var commits: Int
}

struct RegistrationAnswer: Encodable {
  var commits: Int
}

struct DeploysJSON: Encodable {
  var about: About
  var rows: [DeployJSON]
}

struct DeployJSON: Encodable {
  struct Range: Encodable {
    var commits: [String]?
    /// Why the commits are unknown: baseline, notRegistered or previousCommitMissing.
    var unknown: String?
  }
  struct Rose: Encodable {
    /// newError, errorReturned, errorRate, crashRate, failureRate, duration or volume.
    var rule: String
    var group: Int64?
    /// The app's own name of the operation that failed more, slowed or ran less.
    var untrustedOperation: String?
    /// Counts, but of a duration its p95s in microseconds.
    var before: Int
    var after: Int
    var expected: Double

    enum CodingKeys: String, CodingKey {
      case rule, group, before, after, expected
      case untrustedOperation = "untrusted_operation"
    }
  }
  struct Unsymbolicated: Encodable {
    struct Missing: Encodable {
      /// r8Mapping, machO or elf.
      var kind: String
      var debugID: String

      enum CodingKeys: String, CodingKey {
        case kind
        case debugID = "debug_id"
      }
    }
    var errors: Int
    var missing: [Missing]
  }
  struct Verification: Encodable {
    /// watching or decided.
    var state: String
    var nextLookAtMs: Int64?
    /// The fixed findings its verdict is held back for: its sessions are enough to decide it, and too few yet to
    /// judge these fixes on.
    var waitsForFixes: [Int64]?
    /// pass, regressed or inconclusive.
    var verdict: String?
    /// Why it is inconclusive: baseline, noData, deadline, tooFewBefore or unsymbolicated.
    var reason: String?
    var lookedAtMs: Int64?
    var before: ExposureJSON?
    var after: ExposureJSON?
    /// Of an app.
    var sessionsToDecide: Int?
    /// Of a server.
    var rootOperationsToPass: Int?
    /// Of a server: whether its window was a whole day its release served, on which alone volume is judged.
    var holdsAWholeDay: Bool?
    var regressions: [Rose]?
    /// The release's errors in the window that made no group, when it had any, and the symbol files they lacked.
    var unsymbolicated: Unsymbolicated?
    /// The release's production reports in the window still to be read at the verdict, when there were any.
    var pendingReports: Int?

    enum CodingKeys: String, CodingKey {
      case state, verdict, reason, before, after, regressions, unsymbolicated
      case nextLookAtMs = "next_look_at_ms"
      case waitsForFixes = "waits_for_fixes"
      case lookedAtMs = "looked_at_ms"
      case sessionsToDecide = "sessions_sampled_to_decide"
      case rootOperationsToPass = "root_operations_sampled_to_pass"
      case holdsAWholeDay = "holds_a_whole_day"
      case pendingReports = "pending_reports"
    }
  }

  var id: Int64
  /// A server's service is named by its SDK's configuration, client text as a version is.
  var service: String
  var version: String
  var build: String
  var atMs: Int64
  var range: Range
  var verification: Verification
  var findings: [Int64]

  enum CodingKeys: String, CodingKey {
    case id, range, verification, findings
    case service = "untrusted_service"
    case version = "untrusted_version"
    case build = "untrusted_build"
    case atMs = "at_ms"
  }

  init(_ row: DeployRow) {
    id = row.id.rawValue
    service = row.service
    version = row.version
    build = row.build
    atMs = row.at.milliseconds
    findings = row.findings.map(\.rawValue)
    switch row.range {
    case .known(let commits): range = Range(commits: commits.map(\.rawValue))
    case .unknown(let reason): range = Range(unknown: reason.rawValue)
    }
    switch row.verification {
    case .watching(let next, let waitsFor):
      verification = Verification(
        state: "watching", nextLookAtMs: next.milliseconds,
        waitsForFixes: waitsFor.isEmpty ? nil : waitsFor.map(\.rawValue))
    case .decided(let verdict, let evidence):
      var decided = Verification(state: "decided")
      switch verdict {
      case .pass: decided.verdict = "pass"
      case .regressed: decided.verdict = "regressed"
      case .inconclusive(let reason):
        decided.verdict = "inconclusive"
        decided.reason = reason.rawValue
      }
      decided.lookedAtMs = evidence.lookedAt.milliseconds
      decided.before = ExposureJSON(evidence.before, of: evidence.service.kind)
      decided.after = ExposureJSON(evidence.after, of: evidence.service.kind)
      switch evidence.service {
      case .app:
        decided.sessionsToDecide = evidence.unitsToDecide.records
      case .server(let day):
        decided.rootOperationsToPass = evidence.unitsToDecide.records
        decided.holdsAWholeDay = day == .wholeDay
      }
      decided.regressions = evidence.regressions.map { regression in
        let (rule, group, operation) = named(regression.subject)
        return Rose(
          rule: rule, group: group, untrustedOperation: operation, before: regression.before,
          after: regression.after, expected: regression.expected)
      }
      if evidence.unsymbolicated.errors > 0 {
        decided.unsymbolicated = Unsymbolicated(
          errors: evidence.unsymbolicated.errors,
          missing: evidence.unsymbolicated.missing.map {
            Unsymbolicated.Missing(kind: $0.kind.rawValue, debugID: $0.id)
          })
      }
      if evidence.pendingReports > 0 {
        decided.pendingReports = evidence.pendingReports
      }
      verification = decided
    }
  }
}

/// An app's sessions and crashed sessions, or a server's root operations, estimated, with those sampled beside them: a
/// server sends no crash.
enum ExposureJSON: Encodable {
  case app(Exposure)
  case server(Exposure)

  enum CodingKeys: String, CodingKey {
    case sessions, crashed
    case sessionsSampled = "sessions_sampled"
    case crashedSampled = "crashed_sampled"
    case rootOperations = "root_operations"
    case rootOperationsSampled = "root_operations_sampled"
  }

  init(_ exposure: Exposure, of kind: ServiceKind) {
    self =
      switch kind {
      case .app: .app(exposure)
      case .server: .server(exposure)
      }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .app(let exposure):
      try container.encode(exposure.units.estimated.weight, forKey: .sessions)
      try container.encode(exposure.units.sampled.records, forKey: .sessionsSampled)
      try container.encode(exposure.crashed.estimated.weight, forKey: .crashed)
      try container.encode(exposure.crashed.sampled.records, forKey: .crashedSampled)
    case .server(let exposure):
      try container.encode(exposure.units.estimated.weight, forKey: .rootOperations)
      try container.encode(exposure.units.sampled.records, forKey: .rootOperationsSampled)
    }
  }
}
