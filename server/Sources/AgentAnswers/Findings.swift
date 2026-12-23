public import Domain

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
  /// How many status lines stand.
  public var statusLines: Int
  public var findings: [Finding]
  /// More findings follow the page.
  public var isCut: Bool
  /// The projects whose release steps left gaps, with how many.
  public var setup: [(project: String, gaps: Int)]

  public init(
    isOfAll: Bool, statusLines: Int, findings: [Finding], isCut: Bool,
    setup: [(project: String, gaps: Int)]
  ) {
    self.isOfAll = isOfAll
    self.statusLines = statusLines
    self.findings = findings
    self.isCut = isCut
    self.setup = setup
  }

  public var text: String {
    var answer = Answer("findings", isOfAll ? [.own("all", "true")] : [])
    answer.remark(
      statusLines == 0
        ? "no status line stands"
        : "status lines that stand: \(statusLines), which vigil status reads"
    )
    if findings.isEmpty, setup.isEmpty {
      answer.remark(
        "no data: no finding \(isOfAll ? "exists" : "is open") and no release step left a gap")
    }
    if !findings.isEmpty {
      answer.remark(
        "rate is expected>found by the deploy's look the finding stands for, one value alone the week's before the daily "
          + "pass that opened it")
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
    let (page, all) = (findings, isOfAll ? " --all" : "")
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
        .own("gaps") { String($0.gaps) },
      ]
    ) {
      "\($0) of \(items) setup items shown"
        + (last == nil ? ": vigil status has a setupGap line of each" : "")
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

/// The rate of a finding's evidence, `expected>found`: what the time before the deploy predicted and what the look found,
/// of the runs or units the rule counts over; of a duration the two p95s, of a volume the two counts of runs. The daily
/// pass compares with nothing, so its rate is alone.
func rateWords(_ evidence: FindingEvidence) -> String? {
  switch evidence {
  case .untracked(let week):
    let over = week.exposure.estimated.weight
    return over > 0 ? percent(Double(week.events) / over) : nil
  case .regression(let found, _):
    func rate(over: Double) -> String? {
      over > 0 ? "\(percent(found.unsmoothed / over))>\(percent(Double(found.after) / over))" : nil
    }
    switch found.subject {
    case .group:
      return rate(over: found.exposure.estimated.weight)
    case .crashRate, .operation(_, _, .failureRate), .operation(_, _, .untracked):
      return rate(over: found.exposure.sampled.amount)
    case .operation(_, _, .duration):
      return "\(shownMilliseconds(Int64(found.before)))>\(shownMilliseconds(Int64(found.after)))"
    case .operation(_, _, .volume):
      return "\(Int(found.expected.rounded()))>\(found.after)_runs"
    }
  }
}
