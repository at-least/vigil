// The API a server's SDK sends to: OneRPC reads this folder as syntax and writes VigilServerWire's API.generated.swift and
// VigilServerWireServer's API.server.generated.swift from it (checks/'s GenerateAPI). No target compiles it. It is apart
// from Schema/v1, the apps', as a released method freezes every type it holds, and no app needs these.
// Until the API is frozen (server/SPEC.md section 10, stage 27) it changes freely, as no server sends it; from then a
// released method takes no field more, a `T?` neither (`GenerateAPI` refuses it): a new kind of record is a case of
// `ServerSent`, and any other change a method of another name.
import Foundation

/// A batch of one server process's records, sent with the project's `server` ingest key: answered once stored, or once
/// stored before (the same `batchID`). A process sends all that it has.
enum SendServerBatch: SignedIn {
  struct Input {
    /// A lowercase UUID the SDK gives the batch when it seals it: a batch sent again is stored once.
    var batchID: String
    /// The sender's clock as it sends, set anew at each try: what the clock is wrong by is taken off every time in the batch.
    var sentAt: Date
    var process: ServerProcessRun
    /// Empty is a sign of life, sent where nothing else was for 5 minutes.
    var records: [ServerSent]
  }

  /// What tells vigil's answer from a 200 of something in front of it.
  struct Output {
    /// The stored batch's.
    var batchID: String
  }
}

/// Only `production` counts.
enum ServerEnvironment: String {
  case debug, production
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

/// The process that sends, as its SDK was configured, and when it started.
struct ServerProcessRun {
  /// The service's name in the project, none of an app's platforms.
  var service: String
  /// The commit its release was built from.
  var version: String
  var environment: ServerEnvironment
  /// A lowercase UUID the SDK makes at each start.
  var instance: String
  /// The machine's host name.
  var host: String
  var startedAt: Date
}

/// One of a server's records. One that cannot be read, or that is of more than 7 days before its batch arrives, is left
/// out and counted, and never costs its batch.
enum ServerSent {
  case operation(ServerOperation)
  case loggedError(ServerError)
  /// The same error more often than a minute sends whole: how many more came.
  case moreErrors(MoreErrors)
  /// What the code says of a flow: before the first run of that flow in this process, and again with a later run until a
  /// batch that holds it is stored.
  case flow(FlowRule)
  /// The process ends as it was told to: its last record.
  case stopped(Stopped)
  case dropped(Dropped)
}

struct ServerOperation {
  var kind: OperationKind
  var name: String
  /// Which kind of the flow this run was (a way to sign in), of an enum of its code: it is counted.
  var part: String?
  /// 32 lowercase hex digits.
  var traceID: String
  /// 16 lowercase hex digits.
  var spanID: String
  var parentSpanID: String?
  var start: Date
  var durationMicroseconds: Int64
  var outcome: Outcome
  /// Nil of an `ok` that has no kinds, and of nothing else.
  var word: String?
  /// A short word of no enum (a country, another service's code): on the row alone, counted by nothing.
  var detail: String?
  var caller: Caller?
  /// What the run was about (an order's number), by which one flow is joined to another.
  var subject: String?
  /// The request's id in the server's own log.
  var requestID: String?
  /// The time in which at least one database call ran, and that in which a call to another service ran and no database call:
  /// the two and the rest make the duration.
  var databaseMicroseconds: Int64
  var outsideMicroseconds: Int64
  /// The three that took most, longest first.
  var calls: [CallsMade]
  var callsLeftOut: Int
}

/// `request`: one answered by the server's framework. `flow`: a piece of a user's business, or a job. `work`: any other span
/// that the process began.
enum OperationKind: String {
  case request, flow, work
}

/// `ok`: who asked got what they asked for. `refused`: a rule said no. `failed`: we, or a service we need, could not.
enum Outcome: String {
  case ok, refused, failed
}

/// Never a person's data: a device's id, a browser's mark, or a keyed hash of what is neither.
struct Caller {
  var kind: CallerKind
  var id: String
}

enum CallerKind: String {
  case device, browser, hash
}

/// The calls of one name that a run made.
struct CallsMade {
  var to: CallTarget
  var name: String
  var count: Int
  var microseconds: Int64
}

enum CallTarget: String {
  case database, outside
}

struct ServerError {
  var at: Date
  var severity: ErrorSeverity
  var message: String
  var attributes: [ServerAttribute]
  var site: ServerSite
  var traceID: String?
  var spanID: String?
  var requestID: String?
  /// Of the same request; of the process, where the error is of none.
  var before: [LineBefore]
}

enum ErrorSeverity: String {
  case warn, error, fatal
}

/// A line that counts nothing: it is there for who reads the problem. At most 20 come with one, the newest.
struct LineBefore {
  var at: Date
  var severity: ServerSeverity
  var message: String
  var attributes: [ServerAttribute]
}

struct MoreErrors {
  /// Of the last of them: the hour they are counted in.
  var at: Date
  var site: ServerSite
  var severity: ErrorSeverity
  /// That of the first of those counted here, which titles a group no error sent whole has made.
  var message: String
  var count: Int
}

struct Stopped {
  var at: Date
}

struct FlowRule {
  var name: String
  /// Words of a refusal that are a fault at their first time.
  var faults: [String]
  /// How often one caller is refused within 10 minutes until it is a problem.
  var repeatedAfter: Int
  /// How long the flow may have no `ok`; nil where its code gives none, and then silence is no problem.
  var longestSilenceSeconds: Int64?
  var followedBy: [FollowRule]
}

/// After an `ok` of the flow with this word, `flow` has an `ok` of the same subject within the time.
struct FollowRule {
  var word: String?
  var flow: String
  var withinSeconds: Int64
}

/// What the SDK threw away, by what it was: a queue that was full.
struct Dropped {
  var at: Date
  var what: DroppedKind
  var count: Int
}

enum DroppedKind: String {
  case batches, records, lines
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
