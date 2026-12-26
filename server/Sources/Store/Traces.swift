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

/// The most runs of a trace, and the most of its errors, that a rule looks at: a trace has some ten, and whoever has an app's key can
/// write any number into one. A guess, measured on no app.
let maxLookedAtOfATrace = 200

extension ReadTx {
  /// The runs of the trace in the project's services, `maxLookedAtOfATrace` at the most.
  public func runs(ofTrace trace: String, in project: ProjectID) throws -> [RunOfATrace] {
    guard let bytes = bytes(ofHex: trace).map({ Data($0) }) else { return [] }
    return try db.rows(
      """
      SELECT run_ends.name_id, run_names.service_id, run_names.kind, run_names.rule, run_ends.outcome, run_ends.word,
      made.span_id, made.parent_span_id FROM (SELECT end_id, span_id, parent_span_id FROM runs
      WHERE trace_id = \(bytes) AND counts LIMIT \(maxLookedAtOfATrace)) AS made
      CROSS JOIN run_ends ON run_ends.id = made.end_id CROSS JOIN run_names ON run_names.id = run_ends.name_id
      CROSS JOIN services ON services.id = run_names.service_id AND services.project_id = \(project.rawValue)
      """
    ).map { row in
      let word: String = try row["word"]
      let rule: FlowRule? = try row.jsonIfAny("rule")
      return RunOfATrace(
        name: try row.raw("name_id"), service: try row.raw("service_id"), kind: try row.raw("kind"),
        outcome: try row.raw("outcome"), word: word, span: try row["span_id"],
        parent: try row["parent_span_id"], isAFault: rule?.faults.contains(word) ?? false)
    }
  }

  /// Whether an error of the trace is of a group with a problem in the project.
  public func hasAnErrorWithAProblem(trace: String, in project: ProjectID) throws -> Bool {
    try db.row(
      """
      SELECT 1 FROM (SELECT group_id FROM reports WHERE trace_id = \(trace) AND group_id IS NOT NULL
      LIMIT \(maxLookedAtOfATrace)) AS met CROSS JOIN problems ON problems.group_id = met.group_id
      AND problems.project_id = \(project.rawValue) LIMIT 1
      """) != nil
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
