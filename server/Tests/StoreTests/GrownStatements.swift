import OneSQLite
import OneSQLiteTesting

/// A statement that took more steps, or ran more often, beside `KeptShops.many` of each thing that is kept than beside `KeptShops.few`.
struct GrownStatement: CustomStringConvertible, Sendable {
  /// As `asExcused` has it.
  let sql: String
  let steps: (few: Int, many: Int)
  let runs: (few: Int, many: Int)
  let plan: [String]

  /// Those of the statements of the one work, run beside few and beside many.
  static func among(few: [StatementThatRan], many: [StatementThatRan]) throws -> [GrownStatement] {
    // lookup: a statement's steps and runs beside few, found by its text
    let besideFew = Dictionary(uniqueKeysWithValues: few.map { ($0.sql, $0) })
    return try many.compactMap { statement in
      let before = besideFew[statement.sql]
      let steps = (few: before?.steps ?? 0, many: statement.steps)
      let runs = (few: before?.runs ?? 0, many: statement.runs)
      guard steps.many > steps.few || runs.many > runs.few else { return nil }
      return GrownStatement(
        sql: asExcused(statement.sql), steps: steps, runs: runs, plan: try statement.plan)
    }
  }

  var description: String {
    """
    `\(sql)`
      \(steps.few) steps in \(runs.few) runs beside \(KeptShops.few), \(steps.many) in \(runs.many) beside \(KeptShops.many), by
      \(plan.joined(separator: "\n  "))
    """
  }
}
