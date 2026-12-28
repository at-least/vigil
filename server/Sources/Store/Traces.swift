public import Domain
public import Foundation
import OneSQLite

/// A run of a trace, as the rules ask what ran inside what.
public struct RunOfATrace: Equatable, Sendable {
  public var name: RunNameID
  public var service: ServiceID
  public var kind: RunKind
  public var outcome: RunOutcome
  public var word: String
  public var span: Data
  public var parent: Data?
  /// As the code of its flow says it of the words of a refusal.
  public var isAFault: Bool

  public var cause: Cause { .end(name, outcome, word: SentText(word)) }

  /// Whether it opens a problem by itself: a flow that ended `failed`, but by a stop or a caller who left, or with a fault's word.
  public var hasFailed: Bool {
    guard kind == .flow else { return false }
    switch outcome {
    case .ok: return false
    case .failed: return word != cancelledWord
    case .refused: return isAFault
    }
  }
}

extension ServiceKind {
  /// Whose runs and errors tell by what a run of this kind failed. An app's key is in every copy of the app, and whoever runs one
  /// chooses the trace that their request brings to the server: what an app sends says nothing of a server's run, while an app may
  /// have failed by the server's fault.
  public var toldBy: [ServiceKind] {
    switch self {
    case .server: [.server]
    case .app: [.server, .app]
    }
  }

  /// Whose ends an error of this kind tells of.
  var tellsOf: [ServiceKind] { ServiceKind.allCases.filter { $0.toldBy.contains(self) } }
}

/// The most runs of a trace, and the most groups of its errors, that a rule looks at, of the project's servers and of its apps each: a
/// trace has some ten, and whoever has an app's key can write any number into one. A guess, measured on no app.
let maxLookedAtOfATrace = 200

extension ReadTx {
  /// Production's runs of the trace in the project's services of `kinds`, `maxLookedAtOfATrace` of each kind at the most.
  public func runs(ofTrace trace: String, in project: ProjectID, of kinds: [ServiceKind]) throws
    -> [RunOfATrace]
  {
    guard let bytes = bytes(ofHex: trace).map({ Data($0) }) else { return [] }
    return try kinds.flatMap { kind in
      try db.rows(
        """
        SELECT run_ends.name_id, made.service_id, run_names.kind, run_names.rule, run_ends.outcome, run_ends.word,
        made.span_id, made.parent_span_id FROM (SELECT end_id, service_id, span_id, parent_span_id FROM runs
        WHERE trace_id = \(bytes) AND service_id IN (\(sql: servicesOf(project, kind))) AND counts = 1
        LIMIT \(maxLookedAtOfATrace)) AS made
        CROSS JOIN run_ends ON run_ends.id = made.end_id CROSS JOIN run_names ON run_names.id = run_ends.name_id
        """)
    }.map { row in
      let word: String = try row["word"]
      let rule: FlowRule? = try row.jsonIfAny("rule")
      return RunOfATrace(
        name: try row.raw("name_id"), service: try row.raw("service_id"), kind: try row.raw("kind"),
        outcome: try row.raw("outcome"), word: word, span: try row["span_id"],
        parent: try row["parent_span_id"], isAFault: rule?.faults.contains(word) ?? false)
    }
  }

  /// Whether an error of the trace, in the project's services of `kinds`, is of a group with a problem, whatever became of it. A
  /// `warn` says that nothing failed, so its problem tells of no failure. Each group is asked for once, the next by the index, so one
  /// that was met any number of times is read once.
  public func hasAnErrorWithAProblem(
    trace: String, in project: ProjectID, of kinds: [ServiceKind]
  ) throws -> Bool {
    func groups(of service: SQL, after passed: SQL) -> SQL {
      """
      (SELECT MIN(group_id) FROM reports WHERE trace_id = \(trace) AND service_id = \(sql: service)
      AND group_id > \(sql: passed)) AS group_id
      """
    }
    return try kinds.contains { kind in
      try db.row(
        """
        WITH RECURSIVE met AS (
        SELECT id AS service_id, \(sql: groups(of: "services.id", after: "0")) FROM services
        WHERE id IN (\(sql: servicesOf(project, kind)))
        UNION ALL SELECT met.service_id, \(sql: groups(of: "met.service_id", after: "met.group_id")) FROM met
        WHERE met.group_id IS NOT NULL LIMIT \(maxLookedAtOfATrace))
        SELECT 1 FROM met CROSS JOIN groups ON groups.id = met.group_id AND NOT groups.is_warning
        CROSS JOIN problems ON problems.group_id = met.group_id LIMIT 1
        """) != nil
    }
  }
}

/// Those of `runs` that ran inside the one of the span, however deep.
public func ranInside(_ span: Data, among runs: [RunOfATrace]) -> [RunOfATrace] {
  var inside: [RunOfATrace] = []
  var left = runs.filter { $0.span != span }
  // lookup: whether a span is one of them
  var spans: Set<Data> = [span]
  while !spans.isEmpty {
    let next = left.filter { $0.parent.map(spans.contains) ?? false }
    inside += next
    // lookup: as of the first ones
    spans = Set(next.map(\.span))
    // each once, so a ring of parents ends
    left.removeAll { spans.contains($0.span) }
  }
  return inside
}
