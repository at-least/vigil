import Domain
import Hummingbird
import Ingest
import Journal
import MarkRuns
import Service

/// A registration's body: one SHA a line, as `git log --format=%H` prints a release's commits.
let registrationLimitBytes = 4 << 20

extension Routes {
  func register(_ request: Request, on connection: CallersConnection) async throws -> Response {
    func required(_ name: String) throws(APIError) -> String {
      guard let value = request.parameter(name), !value.isEmpty else {
        throw .parameter(
          .required, name,
          "\(name) is required: POST "
            + "/api/v1/releases?project=<slug>&service=<service>&version=<version>&build=<build> (a server's "
            + "without build) with the release's commits, newest first, one a line")
      }
      return value
    }
    func ofRelease(_ name: String) throws(APIError) -> String {
      let value = try required(name)
      do {
        return try releaseText(value, parameter: name)
      } catch {
        throw APIError(error)
      }
    }
    let slug = try required("project")
    let serviceName = try required("service")
    let version: String
    let build: String
    switch ServiceKind(named: serviceName) {
    case .app:
      version = try ofRelease("version")
      build = try ofRelease("build")
    case .server:
      guard isName(serviceName) else {
        throw APIError.parameter(
          .invalid, "service",
          "service is \(shownArgument(serviceName)): an app's release is registered as "
            + AppPlatform.allCases.map(\.rawValue).joined(separator: " or ")
            + ", and a server's by the name its SDK is configured with: a lower-case letter, then lower-case letters, "
            + "digits and hyphens, at most \(maxNameLength)")
      }
      version = try ofRelease("version")
      if let build = request.parameter("build") {
        throw APIError.parameter(
          .invalid, "build",
          "build is \(build.isEmpty ? "empty" : shownArgument(build)), and \(serviceName) is a server's service, whose release is its version alone: leave "
            + "build out, or register an app's release as "
            + AppPlatform.allCases.map(\.rawValue).joined(separator: " or "))
      }
      build = ""
    }
    let registered = try await withBody(
      of: request, on: connection, upTo: registrationLimitBytes, owner: .keyed,
      pastLimit:
        "the body is past the \(registrationLimitBytes) bytes a registration holds: send \(gitLogOfARelease), the newest first"
    ) { body in
      do throws(RegistrationRefusal) {
        return try await service.register(
          slug: slug, service: serviceName, version: version, build: build,
          commits: String(decoding: withoutLongMarkRuns(inText: body), as: UTF8.self), now: clock())
      } catch {
        throw words(error)
      }
    }
    await callersLines.say(
      Registered(
        project: slug, service: serviceName, version: CallersText(version),
        build: CallersText(build),
        commits: registered.commits.count, deploy: registered.deploy?.rawValue),
      of: .ofProject(slug))
    return jsonResponse(
      .ok,
      encoded(
        RegistrationAnswer(
          commits: registered.commits.count, deploy: registered.deploy?.rawValue)))
  }

  func words(_ refusal: RegistrationRefusal) -> APIError {
    switch refusal {
    case .noProject(let slug):
      APIError(
        status: .notFound, code: .notFound,
        detail: "no project is named \(shownArgument(slug)): \(creating(slug))",
        parameter: "project")
    case .notACommit(let line, let text):
      APIError(
        status: .badRequest, code: .invalid,
        detail:
          "line \(line) of the body, \(shownArgument(text)), is no commit's SHA: send \(gitLogOfARelease), one SHA a line"
      )
    case .noCommits:
      APIError(
        status: .badRequest, code: .invalid,
        detail: "the body holds no commit: send \(gitLogOfARelease)")
    case .databaseLost(let lost):
      APIError(lost)
    case .storage(let error):
      .unexpected(cause: error)
    }
  }
}

struct Registered: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "releases: registered"
  var project: String
  var service: String
  var version: CallersText
  var build: CallersText
  var commits: Int
  /// The deploy it made of an app's release that enough installs ran already, or the newest that one of them made.
  var deploy: Int64?
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
    commits += earlier.commits
    deploy = deploy ?? earlier.deploy
  }
}

struct RegistrationAnswer: Encodable {
  var commits: Int
  /// The deploy it made, as `Registered` says it.
  var deploy: Int64?
}
