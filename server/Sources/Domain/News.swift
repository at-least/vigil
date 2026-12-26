/// What became of a problem, for whoever says it: the journal's line is of ids and vigil's own words.
public struct ProblemNews: Equatable, Sendable {
  public enum What: String, Equatable, Sendable, Codable, CaseIterable {
    case opened, joined, back, gone, quiet, takenOver, toldByAnother, moreOften
    /// The day of the project's apps has opened as many as it may, and this one was not. Said once a day.
    case dayFull
  }
  public var what: What
  public var problem: ProblemID?
  public var project: ProjectID
  public var service: ServiceID
  public var rule: Rule

  public init(
    _ what: What, problem: ProblemID?, project: ProjectID, service: ServiceID, rule: Rule
  ) {
    self.what = what
    self.problem = problem
    self.project = project
    self.service = service
    self.rule = rule
  }
}
