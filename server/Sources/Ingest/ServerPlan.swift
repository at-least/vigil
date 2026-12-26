public import Domain
public import Foundation
public import Reports
public import VigilServerWire

/// What storing a server's batch writes, decided from the batch alone. Whether an origin holds the rate a part names the
/// store decides, as it holds the settings.
public struct ServerPlan: Equatable, Sendable {
  public var batchID: String
  public var process: PlannedProcess
  public var parts: [PlannedPart]
  public var looseLines: [PlannedLooseLine]
  public var counted: [PlannedCount]
  /// The SDK's own lines, each standing for itself.
  public var ownLines: [Line]
  /// The lines left out, which the batch's journal line counts: those of a severity this build does not know, and the
  /// logged errors past `maxErrorsPerServerBatch` with the lines before them.
  public var unreadable: Int
  /// The attributes of its lines and spans past `maxAttributes` of each.
  public var attributesLeftOut: Int
}

/// The process a server's batch or settings call is of.
public struct PlannedProcess: Equatable, Sendable {
  public var service: String
  /// Its build is empty: a server's release is its commit.
  public var release: ReleaseName
  /// Only `production` counts toward deploys, exposure and rules.
  public var counts: Bool
  public var instance: String
  public var host: String

  public init(service: String, release: ReleaseName, counts: Bool, instance: String, host: String) {
    self.service = service
    self.release = release
    self.counts = counts
    self.instance = instance
    self.host = host
  }
}

/// A trace's records of one process, under the one sampling it says: the store holds the rate against the origin's
/// settings.
public struct PlannedPart: Equatable, Sendable {
  public var traceID: String
  /// The name of the service whose rate decided it, which the store looks up and never makes.
  public var origin: String
  /// Nil outside the sample.
  public var sampledAt: SamplingRate?
  public var spans: [PlannedSpan]
  /// In time order, each with its span.
  public var lines: [PlannedServerLine]

  public var holdsAProblem: Bool {
    spans.contains(where: \.isProblem) || lines.contains { $0.error != nil }
  }
}

/// How a trace's part or a line in no span is taken.
public enum Taken: Equatable, Sendable {
  case sampled(SamplingRate)
  /// Its problems count whole, and the rest is their context.
  case outsideTheSample
  /// Outside the sample with no problem: it would be the context of nothing.
  case leftOut

  public var sampledAt: SamplingRate? {
    if case .sampled(let rate) = self { rate } else { nil }
  }
}

/// A part sampled at a rate its origin does not hold, or by an origin the project does not have (nil), is outside the
/// sample: a forged rate would be a forged weight, and a process cut off from vigil cannot know its rate was changed.
public func taken(
  sampledAt sent: SamplingRate?, by origin: ServiceSettings?, holdsAProblem: Bool, at now: Timestamp
) -> Taken {
  if let sent, let origin, origin.holds(sent, at: now) {
    return .sampled(sent)
  }
  return holdsAProblem ? .outsideTheSample : .leftOut
}

/// A server's span's or line's weight, set once at ingest (server/SPEC.md 6.1): 1 for a problem, the inverse of the rate it was
/// sampled at for what is none, and 0 outside the sample, where it is a problem's context.
public func serverWeight(isProblem: Bool, sampledAt rate: SamplingRate?) -> Estimated {
  isProblem ? Estimated(weight: 1) : rate.map(Estimated.init(sampledAt:)) ?? Estimated(weight: 0)
}

public struct PlannedSpan: Equatable, Sendable {
  public var operation: PlannedOperation
  /// It has no parent in its process: the roots are a server's exposure.
  public var isRoot: Bool
  /// By the budget its process held.
  public var isPastBudget: Bool

  /// Told by the span alone: outside the sample, one that is no problem is a problem's context, where an app's install
  /// sends none.
  public var isProblem: Bool { operation.outcome == .failed || isPastBudget }
}

public struct PlannedServerLine: Equatable, Sendable {
  public var line: Line
  /// Of a line at or above its process's threshold, the report of it.
  public var error: PlannedLoggedError?
}

public struct PlannedLoggedError: Equatable, Sendable {
  public var error: LoggedError
  /// Its instance, its batch and its place there: an error is its own however alike another is.
  public var dedupeKey: String
}

extension LoggedError {
  /// The body it is stored and read as, as an app's is.
  public var body: Data { encoded(self) }
}

/// The most logged errors of a server's batch that are kept, the first it lists: each is a report, grouped while the writer
/// is held. The servers' SDK counts no line of a batch as less than 512 bytes (its `frameBytes`), so it puts fewer into
/// one of `batchLimitBytes`.
public let maxErrorsPerServerBatch = 10_240

/// The most problems the count records of one batch say together: what a row of counts holds, as one record of more would
/// be cut there. It is far past what a process can meet in the minutes they count. However many such batches come, a row
/// stays at `maxStoredCount`, a group's events in one release among them, which are kept as long as both.
let maxCountedProblems = maxStoredCount

/// A line written in no span.
public struct PlannedLooseLine: Equatable, Sendable {
  public var line: PlannedServerLine
  /// Nil outside the sample.
  public var sampledAt: SamplingRate?
  /// The process's lines before a logged error, oldest first: its context, which counts nothing.
  public var before: [Line]
}

/// Problems past those a minute sends whole: how many more came.
public struct PlannedCount: Equatable, Sendable {
  public enum Subject: Equatable, Sendable {
    /// What its errors are grouped by, as one sent whole is.
    case loggedError(LoggedError)
    case operation(String, origin: String)
  }
  public var subject: Subject
  public var count: Int

  public init(subject: Subject, count: Int) {
    self.subject = subject
    self.count = count
  }
}

public func plan(_ batch: API.SendServerRecords.Input) throws(IngestRefusal) -> ServerPlan {
  let batchID = try lowercaseUUID(batch.batchID, parameter: "batchID")
  let process = try planned(batch.process)
  var plan = ServerPlan(
    batchID: batchID, process: process, parts: [], looseLines: [], counted: [], ownLines: [],
    unreadable: 0, attributesLeftOut: 0)
  var errors = 0
  // a line of a severity this build does not know is left out, and the batch's others kept
  func read(_ sent: API.ServerLine, span: SpanRef?, parameter: String) throws(IngestRefusal)
    -> Line?
  {
    let at = try timestamp(sent.at, parameter: "\(parameter).at")
    guard let severity: Severity = known(sent.severity.rawValue) else {
      plan.unreadable += 1
      return nil
    }
    plan.attributesLeftOut += max(0, sent.attributes.count - maxAttributes)
    return Line(
      at: at, severity: severity, message: bounded(sent.message, to: maxMessageBytes),
      attributes: sent.attributes.prefix(maxAttributes).map {
        bounded(key: $0.key, value: $0.value)
      }, span: span)
  }
  // but a logged error of one is refused, as a problem is never left out in silence
  func read(
    _ sent: API.ServerLine, errorSite: API.ServerSite?, span: SpanRef?, place: String,
    parameter: String
  ) throws(IngestRefusal) -> PlannedServerLine? {
    guard let errorSite else {
      return try read(sent, span: span, parameter: parameter)
        .map { PlannedServerLine(line: $0, error: nil) }
    }
    let _: Severity = try severity(sent.severity, parameter: "\(parameter).severity")
    guard errors < maxErrorsPerServerBatch else {
      plan.unreadable += 1
      return nil
    }
    errors += 1
    return try read(sent, span: span, parameter: parameter).map { line in
      PlannedServerLine(
        line: line,
        error: PlannedLoggedError(
          error: LoggedError(
            atMilliseconds: line.at.rawValue / 1_000, severity: line.severity,
            message: line.message, count: 1, site: .swift(frame(errorSite))),
          dedupeKey: "logged:\(process.instance):\(batchID):\(place)"))
    }
  }
  for (place, record) in batch.records.enumerated() {
    switch record {
    case .trace(let part):
      let parameter = "records[\(place)].trace"
      let traceID = try hexID(
        part.traceID, digits: traceIDDigits, parameter: "\(parameter).traceID")
      guard !part.origin.isEmpty else { throw .empty(parameter: "\(parameter).origin") }
      var spans: [PlannedSpan] = []
      for (index, span) in part.spans.enumerated() {
        spans.append(
          try planned(span, traceID: traceID, parameter: "\(parameter).spans[\(index)]"))
        plan.attributesLeftOut += max(0, span.attributes.count - maxAttributes)
      }
      var lines: [PlannedServerLine] = []
      for (index, written) in part.lines.enumerated() {
        let parameter = "\(parameter).lines[\(index)]"
        let spanID = try hexID(
          written.spanID, digits: spanIDDigits, parameter: "\(parameter).spanID")
        if let line = try read(
          written.line, errorSite: written.errorSite,
          span: SpanRef(traceID: traceID, spanID: spanID), place: "\(place):\(index)",
          parameter: "\(parameter).line")
        {
          lines.append(line)
        }
      }
      plan.parts.append(
        PlannedPart(
          traceID: traceID, origin: originName(part.origin),
          sampledAt: try rate(part.sampledAt, parameter: "\(parameter).sampledAt"), spans: spans,
          lines: lines.enumerated().sorted {
            ($0.element.line.at, $0.offset) < ($1.element.line.at, $1.offset)
          }.map(\.element)))
    case .line(let loose):
      let parameter = "records[\(place)].line"
      // before the line is read, as one left out for its severity is refused for its rate all the same
      let sampledAt = try rate(loose.sampledAt, parameter: "\(parameter).sampledAt")
      guard loose.sampledAt != nil || loose.errorSite != nil else {
        throw .looseLineOutsideTheSample(parameter: parameter)
      }
      guard loose.errorSite != nil || loose.before.isEmpty else {
        throw .contextOfNoError(parameter: "\(parameter).before")
      }
      var before: [Line] = []
      for (index, earlier) in loose.before.enumerated() {
        let parameter = "\(parameter).before[\(index)]"
        let span = try earlier.span.map { span throws(IngestRefusal) in
          SpanRef(
            traceID: try hexID(
              span.traceID, digits: traceIDDigits, parameter: "\(parameter).span.traceID"),
            spanID: try hexID(
              span.spanID, digits: spanIDDigits, parameter: "\(parameter).span.spanID"))
        }
        if let line = try read(earlier.line, span: span, parameter: "\(parameter).line") {
          before.append(line)
        }
      }
      if let line = try read(
        loose.line, errorSite: loose.errorSite, span: nil, place: "\(place)",
        parameter: "\(parameter).line")
      {
        plan.looseLines.append(
          PlannedLooseLine(line: line, sampledAt: sampledAt, before: before))
      } else {
        plan.unreadable += before.count
      }
    case .counted(let problems):
      plan.counted.append(try planned(problems, parameter: "records[\(place)].counted"))
    case .own(let line):
      if let line = try read(line, span: nil, parameter: "records[\(place)].own") {
        plan.ownLines.append(line)
      }
    }
  }
  // each is held to the same, so their sum is far under an Int64's most
  let counted = plan.counted.reduce(0) { $0 + $1.count }
  guard counted <= maxCountedProblems else {
    throw .tooManyCounted(together: counted, most: maxCountedProblems)
  }
  return plan
}

/// What a settings call writes: the process's release and instance, when production.
public func plan(_ call: API.GetServerSettings.Input) throws(IngestRefusal) -> PlannedProcess {
  try planned(call.process)
}

private func planned(_ process: API.ServerProcess) throws(IngestRefusal) -> PlannedProcess {
  guard isName(process.service), ServiceKind(named: process.service) == .server else {
    throw .notAServersName(parameter: "process.service", value: process.service)
  }
  return PlannedProcess(
    service: process.service,
    release: ReleaseName(
      version: try releaseText(process.version, parameter: "process.version"), build: ""),
    counts: isProduction(process.environment.rawValue),
    instance: try lowercaseUUID(process.instance, parameter: "process.instance"),
    host: try releaseText(process.host, parameter: "process.host"))
}

/// The rate a record was sampled at, nil outside the sample.
private func rate(_ sent: Double?, parameter: String) throws(IngestRefusal) -> SamplingRate? {
  guard let sent else { return nil }
  guard let rate = SamplingRate(rawValue: sent) else {
    throw .notARate(parameter: parameter, value: sent)
  }
  return rate
}

private func severity(_ sent: API.ServerSeverity, parameter: String) throws(IngestRefusal)
  -> Severity
{
  try word(
    sent.rawValue, of: API.ServerSeverity.known.map(\.rawValue), parameter: parameter)
}

private func planned(_ span: API.Span, traceID: String, parameter: String) throws(IngestRefusal)
  -> PlannedSpan
{
  guard !span.name.isEmpty else { throw .empty(parameter: "\(parameter).name") }
  guard span.durationMicroseconds >= 0 else {
    throw .under(
      parameter: "\(parameter).durationMicroseconds", value: span.durationMicroseconds, least: 0)
  }
  let outcome: OperationOutcome = try word(
    span.outcome.rawValue, of: API.SpanOutcome.known.map(\.rawValue),
    parameter: "\(parameter).outcome")
  let parentSpanID: String?
  let isRoot: Bool
  switch span.parent {
  case nil:
    (parentSpanID, isRoot) = (nil, true)
  case .local(let parent)?:
    parentSpanID = try hexID(
      parent.spanID, digits: spanIDDigits, parameter: "\(parameter).parent.local.spanID")
    isRoot = false
  case .remote(let parent)?:
    parentSpanID = try hexID(
      parent.spanID, digits: spanIDDigits, parameter: "\(parameter).parent.remote.spanID")
    isRoot = true
  }
  return PlannedSpan(
    operation: PlannedOperation(
      name: bounded(span.name, to: maxNameBytes),
      span: SpanRef(
        traceID: traceID,
        spanID: try hexID(span.spanID, digits: spanIDDigits, parameter: "\(parameter).spanID")),
      parentSpanID: parentSpanID,
      startedAt: try timestamp(span.start, parameter: "\(parameter).start"),
      durationMicroseconds: span.durationMicroseconds, outcome: outcome,
      reason: outcome == .failed ? span.reason.map { bounded($0, to: maxValueBytes) } : nil,
      attributes: span.attributes.prefix(maxAttributes).map {
        bounded(key: $0.key, value: $0.value)
      }, count: 1),
    isRoot: isRoot, isPastBudget: span.isPastBudget)
}

private func planned(_ problems: API.CountedProblems, parameter: String) throws(IngestRefusal)
  -> PlannedCount
{
  guard problems.count >= 1 else {
    throw .under(parameter: "\(parameter).count", value: Int64(problems.count), least: 1)
  }
  guard problems.count <= maxCountedProblems else {
    throw .over(
      parameter: "\(parameter).count", value: problems.count, most: maxCountedProblems)
  }
  let subject: PlannedCount.Subject
  switch problems.of {
  case .loggedError(let error):
    subject = .loggedError(
      LoggedError(
        atMilliseconds: 0,
        severity: try severity(
          error.severity, parameter: "\(parameter).of.loggedError.severity"),
        message: bounded(error.message, to: maxMessageBytes), count: problems.count,
        site: .swift(frame(error.site))))
  case .operation(let operation):
    for (field, value) in [("name", operation.name), ("origin", operation.origin)]
    where value.isEmpty {
      throw .empty(parameter: "\(parameter).of.operation.\(field)")
    }
    subject = .operation(
      bounded(operation.name, to: maxNameBytes), origin: originName(operation.origin))
  }
  return PlannedCount(subject: subject, count: problems.count)
}

/// The service that sampled a part or a count, as it is looked for among the project's: one with a longer name than a service may
/// have is none of them, cut or not.
private func originName(_ sent: String) -> String { bounded(sent, to: maxNameBytes) }

func frame(_ site: API.ServerSite) -> SourceFrame {
  bounded(SourceFrame(fileID: site.fileID, function: site.function, line: site.line))
}
