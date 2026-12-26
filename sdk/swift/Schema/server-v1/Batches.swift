// The API a server's SDK sends to: OneRPC reads this folder as syntax and writes VigilServerWire's API.generated.swift and
// VigilServerWireServer's API.server.generated.swift from it (checks/'s GenerateAPI). No target compiles it. It is apart
// from Schema/v1, the apps', as a released method freezes every type it holds, and no app needs these.
// Until the API is frozen (server/SPEC.md section 10, stage 27) it changes freely, as no server sends it; from then a
// released method takes no field more, a `T?` neither (`GenerateAPI` refuses it): a new kind of record is a case of
// `ServerRecord`, and any other change a method of another name.
import Foundation

/// A batch of one server process's records, sent with the project's `server` ingest key: answered once stored, or once
/// stored before (the same `batchID`).
enum SendServerRecords: SignedIn {
  struct Input {
    /// A lowercase UUID the SDK gives the batch when it seals it: a batch sent again is stored once.
    var batchID: String
    var process: ServerProcess
    var records: [ServerRecord]
  }

  /// The batch's id tells vigil's answer from a 200 of something in front of it. The settings come with every answer, so a
  /// rate set an hour ago is followed within one batch.
  struct Output {
    var batchID: String
    var settings: ServerSettings
  }
}

/// What a process is to send by, asked at its start and daily. A production process's call makes its release a deploy,
/// when none of its records came first.
enum GetServerSettings: SignedIn {
  struct Input {
    var process: ServerProcess
  }

  struct Output {
    var settings: ServerSettings
  }
}

/// The process that sends, as its SDK was configured.
struct ServerProcess {
  /// The service's name in the project, none of an app's platforms.
  var service: String
  /// The commit its release was built from.
  var version: String
  var environment: ServerEnvironment
  /// A lowercase UUID the SDK makes at each start.
  var instance: String
  /// The machine's host name, by which an agent tells a cluster's processes apart.
  var host: String
}

/// Only `production` counts.
enum ServerEnvironment: String {
  case debug, production
}

/// The service's settings, which `service set` writes, and the rates a carried trace may name.
struct ServerSettings {
  /// The share of the traces that begin at this service that send what is no problem, from 0.000001 (one in a
  /// million) to 1.
  var rate: Double
  /// A line at or above it is a logged error.
  var threshold: ServerSeverity
  /// By operation name, each once: a span that runs longer is a problem.
  var budgets: [ServerBudget]
  /// Of every service of the project, this one's too: a trace that names an origin and a rate held here is followed.
  var origins: [OriginRates]
}

struct ServerBudget {
  var operation: String
  var milliseconds: Int64
}

/// The rates vigil takes of a service now: its own, and those it replaced too lately for every client to know.
struct OriginRates {
  var service: String
  var rates: [Double]
}

enum ServerRecord {
  case trace(TracePart)
  case line(LooseLine)
  case counted(CountedProblems)
  /// A line of the SDK's own, what it dropped: sent whatever the sampling, and it stands for itself alone.
  case own(ServerLine)
}

/// A trace's spans and lines of this process, sent together when its local root ended, or when it was held too long, the
/// rest then in a part of its own. One sampling is decided for them, so it is said once.
struct TracePart {
  /// 32 lowercase hex digits.
  var traceID: String
  /// The service whose rate decided it: the one the trace began at, or this one, where it followed no carried rate.
  var origin: String
  /// The rate it was sampled at, which what is no problem weighs the inverse of; nil outside the sample, where the
  /// problems alone count and the rest is their context, and of a process that has no settings yet.
  var sampledAt: Double?
  /// In the order they began.
  var spans: [Span]
  var lines: [SpanLine]
}

/// A span, an operation to vigil.
struct Span {
  /// 16 lowercase hex digits.
  var spanID: String
  /// Nil where the trace begins at it. A span with none, or a remote one, is a root, a request answered or work the
  /// process began: the roots are the exposure.
  var parent: SpanParent?
  var name: String
  var start: Date
  var durationMicroseconds: Int64
  var outcome: SpanOutcome
  /// Why it failed: nil when it did not.
  var reason: String?
  /// It ran past the budget the process held for its name when it ended: vigil's may have changed since.
  var isPastBudget: Bool
  var attributes: [ServerAttribute]
}

enum SpanParent {
  /// A span of this process.
  case local(ParentSpan)
  /// A span of another process, carried by the request's `traceparent`.
  case remote(ParentSpan)
}

struct ParentSpan {
  /// 16 lowercase hex digits.
  var spanID: String
}

enum SpanOutcome: String {
  case ok, failed
}

/// A line written in a span of its part's trace.
struct SpanLine {
  var spanID: String
  var line: ServerLine
  /// Where it was logged, when it is a logged error: at or above the threshold the process held then.
  var errorSite: ServerSite?
}

/// A line written in no span, sampled by itself at this service's own rate.
struct LooseLine {
  var line: ServerLine
  /// As a span line's.
  var errorSite: ServerSite?
  /// The rate it was sampled at; nil of a logged error outside the sample.
  var sampledAt: Double?
  /// Of a logged error alone, sampled or not: the process's lines before it, oldest first, but those it sent as sampled,
  /// which are stored of themselves. One sent as another error's context is sent again, as it may go with that error.
  var before: [ContextLine]
}

/// A line sent as a logged error's context, which counts nothing.
struct ContextLine {
  var line: ServerLine
  /// Where it was written, nil in no span.
  var span: SpanPlace?
}

struct SpanPlace {
  var traceID: String
  var spanID: String
}

struct ServerLine {
  var at: Date
  var severity: ServerSeverity
  var message: String
  var attributes: [ServerAttribute]
}

enum ServerSeverity: String {
  case info, warn, error, fatal
}

struct ServerAttribute {
  var key: String
  var value: String
}

/// `#fileID`, `#function` and `#line` of the call to the logger.
struct ServerSite {
  var fileID: String
  var function: String
  var line: Int
}

/// Problems outside the sample, in a span or in none, past those a minute sends whole: how many more came, counted when
/// vigil takes the batch, as every record is, and stored as no row.
struct CountedProblems {
  var of: CountedSubject
  var count: Int
}

enum CountedSubject {
  case loggedError(CountedError)
  case operation(CountedOperation)
}

/// The same errors as a logged error's of this site and severity.
struct CountedError {
  var site: ServerSite
  var severity: ServerSeverity
  /// The first one's, which titles a group no error sent whole has made.
  var message: String
}

struct CountedOperation {
  var name: String
  /// As a trace part's: one count an origin.
  var origin: String
}

/// Every answer but a 200, on every route of the server: App Store Connect's error shape.
struct ErrorBody: Error {
  var errors: [ErrorEntry]
}

struct ErrorEntry {
  /// The HTTP status, as text.
  var status: String
  var code: String
  var title: String
  var detail: String
  var source: ErrorSource?
  var meta: ErrorMeta?
}

/// The parameter the error is about.
struct ErrorSource {
  var parameter: String
}

struct ErrorMeta {
  var retryAfterSeconds: Int

  enum CodingKeys: String, CodingKey {
    case retryAfterSeconds = "retry_after_seconds"
  }
}
