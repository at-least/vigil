public import Domain
import Findings

/// What the findings tool answers: a page of findings, and with the one that ends them each project's setup item.
public struct WorkAnswer: Sendable {
  public struct Finding: Sendable {
    public var id: FindingID
    public var project: String
    public var service: String
    public var evidence: FindingEvidence
    public var state: FindingState
    /// Its group's title or its operation's name, nil of a crash rate.
    public var title: String?
    public var openedAt: Timestamp

    public init(
      id: FindingID, project: String, service: String, evidence: FindingEvidence,
      state: FindingState, title: String?, openedAt: Timestamp
    ) {
      self.id = id
      self.project = project
      self.service = service
      self.evidence = evidence
      self.state = state
      self.title = title
      self.openedAt = openedAt
    }
  }
  /// Every finding was asked for, and not the open ones alone.
  public var isOfAll: Bool
  /// The finding the page begins after, nil of the first page.
  public var after: FindingID?
  /// How many status lines stand.
  public var statusLines: Int
  public var findings: [Finding]
  /// More findings follow the page.
  public var isCut: Bool
  /// A project's setup item.
  public struct SetupItem: Equatable, Sendable {
    public var project: String
    /// How many gaps its release steps left, or where `isAtLeast` the least that can be: 0 where one of its releases holds as
    /// many debug ids as one may, so that a file may be missing that is in no gap.
    public var gaps: Int
    public var isAtLeast: Bool

    public init(project: String, gaps: Int, isAtLeast: Bool) {
      self.project = project
      self.gaps = gaps
      self.isAtLeast = isAtLeast
    }
  }
  public var setup: [SetupItem]
  /// How many releases were not read for a gap, past the `maxReleasesRead` newest of each kind of a service.
  public var releasesUnread: Int

  public init(
    isOfAll: Bool, after: FindingID?, statusLines: Int, findings: [Finding], isCut: Bool,
    setup: [SetupItem], releasesUnread: Int
  ) {
    self.isOfAll = isOfAll
    self.after = after
    self.statusLines = statusLines
    self.findings = findings
    self.isCut = isCut
    self.setup = setup
    self.releasesUnread = releasesUnread
  }

  public var text: String {
    let (page, all) = (findings, isOfAll ? " --all" : "")
    var answer = Answer(
      "findings",
      (isOfAll ? [.own("all", "true")] : [])
        + (after.map { [.own("cursor", String($0.rawValue))] } ?? []))
    answer.remark(
      statusLines == 0
        ? "no status line stands"
        : "status lines that stand: \(statusLines), which vigil status reads"
    )
    if !isCut, let words = unreadReleasesWords(releasesUnread) {
      answer.remark(words)
    }
    if setup.contains(where: { $0.gaps == 0 }) {
      answer.remark(
        "a setup item of 0 gaps has a release that holds as many debug ids as vigil keeps, so a file may be missing that is "
          + "in no gap: its tooManyDebugIDs line in vigil status names the release")
    }
    if findings.isEmpty, setup.contains(where: \.isAtLeast) {
      answer.remark(atLeastLegend)
    }
    if findings.isEmpty {
      let none = "no finding" + (after.map { " after \($0.rawValue)" } ?? "")
      let words =
        "\(none) \(isOfAll ? "exists" : "is open")"
        + (setup.isEmpty
          ? " and no release step\(releasesUnread > 0 ? " of the releases read" : "") left a gap"
          : "")
        + (after == nil ? "" : ": vigil findings\(all) reads from the first")
      if setup.isEmpty {
        answer.remark("no data: \(words)")
      } else if after != nil {
        answer.remark(words)
      }
    } else {
      answer.remark(rateLegend(findings.map(\.evidence)))
      answer.remark(atLeastLegend)
    }
    var columns: [Column<Finding>] = [
      .own("id") { String($0.id.rawValue) }, .own("project") { $0.project },
      .own("service") { $0.service }, .own("rule") { ruleWord($0.evidence.subject) },
      .own("opened") { shown($0.openedAt) }, .own("rate") { rateWords($0.evidence) },
    ]
    if isOfAll {
      columns.append(.own("state") { word(of: $0.state) })
    }
    columns.append(.untrusted("title") { $0.title })
    answer.add("findings", findings, columns, isCut: isCut) { shown in
      "\(shown) findings shown"
    } next: { shown in
      "vigil findings\(all) --cursor \(page[max(shown, 1) - 1].id.rawValue)"
    }
    // a page the findings end on names its last one, after which the setup items alone are left
    let last = findings.last?.id.rawValue
    let items = setup.count
    answer.add(
      "setup", setup,
      [
        .own("id") { setupPrefix + $0.project }, .own("project") { $0.project },
        .own("gaps") { atLeast(String($0.gaps), $0.isAtLeast) },
      ]
    ) {
      "\($0) of \(items) setup items shown"
        + (last == nil ? ": vigil status has a setupGap or a tooManyDebugIDs line of each" : "")
    } next: { _ in
      last.map { "vigil findings\(all) --cursor \($0)" } ?? "vigil status"
    }
    return answer.text(atMost: maxAnswerBytes)
  }
}

/// A finding's state as every answer names it.
public func word(of state: FindingState) -> String {
  switch state {
  case .open: "open"
  case .fixed: "fixed"
  case .verified: "verified"
  case .dismissed: "dismissed"
  }
}

/// The rule that found the subject, as every answer names it.
public func ruleWord(_ subject: FindingSubject) -> String {
  switch subject {
  case .group(_, let rule): rule.rawValue
  case .operation(_, _, let rule): rule.rawValue
  case .crashRate: "crashRate"
  }
}

/// What the rates of a page's findings are, of the rules that found them alone, each by the word its row has: the head
/// line says it to a reader that has seen no rule.
func rateLegend(_ evidence: [FindingEvidence]) -> String {
  // what each rule's rate is, two of `untracked`, which finds a group or an operation; the rules in the page's order
  var rules: [(rule: String, what: [String])] = []
  var isWeek = false
  var isLook = false
  for one in evidence {
    switch one {
    case .untracked: isWeek = true
    case .regression: isLook = true
    }
    let what =
      switch one.subject {
      case .group(_, .untracked): "a group's events per session or root operation"
      case .group: "the group's events per session or root operation"
      case .crashRate: "crashed sessions per sampled session"
      case .operation(_, _, .untracked): "an operation's problems per run"
      case .operation(_, _, .duration): "the operation's p95"
      case .operation(_, _, .volume): "the operation's runs sampled"
      case .operation(_, _, .failureRate):
        "the share of the operation's sampled runs that failed or passed their budget"
      }
    let rule = ruleWord(one.subject)
    if let place = rules.firstIndex(where: { $0.rule == rule }) {
      if !rules[place].what.contains(what) { rules[place].what.append(what) }
    } else {
      rules.append((rule, [what]))
    }
  }
  var kinds: [(rules: [String], what: String)] = []
  for (rule, what) in rules.map({ ($0.rule, $0.what.joined(separator: ", or ")) }) {
    if let place = kinds.firstIndex(where: { $0.what == what }) {
      kinds[place].rules.append(rule)
    } else {
      kinds.append(([rule], what))
    }
  }
  return "rate"
    + (isLook
      ? " a>b: b is what the deploy's look found after it, and a what the time before predicts for as long"
      : "")
    + (isWeek
      ? (isLook ? ", and one value alone" : "")
        + " is of the \(untrackedWeek / 86_400_000_000) days before the finding was opened"
      : "") + "; "
    + kinds.map { "\($0.rules.joined(separator: ", ")): \($0.what)" }.joined(separator: "; ")
}

/// The rate of a finding's evidence, `expected>found`: what the time before the deploy predicted and what the look found,
/// of the runs or units the rule counts over; of a duration the two p95s, of a volume the two counts of runs. The daily
/// pass compares with nothing, so its rate is alone.
func rateWords(_ evidence: FindingEvidence) -> String? {
  switch evidence {
  case .untracked(let week):
    let over = week.exposure.estimated.weight
    return over > 0 ? percent(Double(week.events) / over, ofProblems: week.events) : nil
  case .regression(let found, _):
    func rate<Count: RateCount>(
      _ opened: Count, over: Count.Population, before: Count, predicting: Expected<Count.Population>
    ) -> String? {
      guard over.amount > 0 else { return nil }
      return percent(predicting.count / over.amount, ofProblems: before.number) + ">"
        + percent(Double(opened.number) / over.amount, ofProblems: opened.number)
    }
    func rate<Count: RateCount>(_ risen: Risen<Count>) -> String? {
      rate(risen.after, over: risen.over, before: risen.before, predicting: risen.unsmoothed)
    }
    switch found {
    case .newError(_, let events, let over):
      return rate(events, over: over, before: .zero, predicting: Expected(count: 0))
    case .errorReturned(_, let before, let events, let over):
      return rate(events, over: over, before: before, predicting: Expected(count: 0))
    case .errorRate(_, let risen):
      return rate(risen)
    case .crashRate(_, let risen), .failureRate(_, let risen, _):
      return rate(risen)
    case .duration(_, let p95Before, let p95After, _):
      return "\(shownMilliseconds(p95Before))>\(shownMilliseconds(p95After))"
    case .volume(_, _, let after, let expected, _), .dailyVolume(_, _, let after, let expected, _):
      return "\(Int(holding: expected.count))>\(after.records)_runs"
    }
  }
}
