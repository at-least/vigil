public import Domain

/// What became of a problem: ids, a rule and vigil's own words alone, as its title is a client's. A problem that nobody marked
/// changes once a rule and a release, so what writes these lines is bounded by the problems.
public struct ProblemLine: JournalEvent {
  public enum Message: String, Encodable {
    case opened = "problem: opened"
    case joined = "problem: joined by another rule"
    case back = "problem: back"
    case moreOften = "problem: back as it comes more often"
    case gone = "problem: gone"
    case quiet = "problem: quiet"
    case takenOver = "problem: taken over by its error"
    case toldByAnother = "problem: told by another"
    case dayFull = "problem: the apps' day is full"
  }

  public var level: JournalLevel {
    switch msg {
    case .opened, .joined, .back, .moreOften, .gone, .quiet, .takenOver, .toldByAnother: .info
    case .dayFull: .notice
    }
  }
  public var msg: Message
  /// Nil of one that was not opened.
  public var problem: Int64?
  public var project: Int64
  public var service: Int64
  public var rule: String

  public init(_ news: ProblemNews) {
    msg =
      switch news.what {
      case .opened: .opened
      case .joined: .joined
      case .back: .back
      case .moreOften: .moreOften
      case .gone: .gone
      case .quiet: .quiet
      case .takenOver: .takenOver
      case .toldByAnother: .toldByAnother
      case .dayFull: .dayFull
      }
    problem = news.problem?.rawValue
    project = news.project.rawValue
    service = news.service.rawValue
    rule = news.rule.rawValue
  }
}
