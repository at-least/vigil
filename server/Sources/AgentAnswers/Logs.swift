public import Domain

/// The most bytes shown of a line's message where an answer holds many: a guess, measured on no app.
public let maxLineBytes = 300
/// Those shown of the one line asked for: a guess, measured on no app.
public let maxLoneLineBytes = 4 << 10

/// What `logs` answers: a page of a service's lines, oldest first.
public struct LogsAnswer: Sendable {
  public var of: ServiceWindow
  public var severity: Severity?
  public var instance: String?
  public var attribute: Attribute?
  public var holds: String?
  /// How many lines were left out before the given ones.
  public var skipped: Int
  /// How many lines a page holds at most.
  public var limit: Int
  /// One more than the page holds, where more follow it.
  public var lines: [QueriedLine]
  /// How many of the lines left out before these are at the first one's time.
  public var skippedAtItsFirst: Int
  /// The project's days from the window's first on that did not store everything: a phone sends a line days after its time.
  public var fullDays: [ProjectDay]

  public init(
    of: ServiceWindow, severity: Severity?, instance: String?, attribute: Attribute?,
    holds: String?, skipped: Int, limit: Int, lines: [QueriedLine], skippedAtItsFirst: Int,
    fullDays: [ProjectDay]
  ) {
    self.of = of
    self.severity = severity
    self.instance = instance
    self.attribute = attribute
    self.holds = holds
    self.skipped = skipped
    self.limit = limit
    self.lines = lines
    self.skippedAtItsFirst = skippedAtItsFirst
    self.fullDays = fullDays
  }

  public var text: String {
    fitting(min(lines.count, limit)) { answer(Array(lines.prefix($0))) }
  }

  private func answer(_ page: [QueriedLine]) -> Answer {
    var asked: [Asked] = []
    if let severity { asked.append(.own("severity", severity.rawValue)) }
    if let instance { asked.append(.untrusted("instance", instance)) }
    if let attribute {
      asked.append(.untrusted("attr", "\(attribute.key)=\(attribute.value)"))
    }
    if let holds { asked.append(.untrusted("text", holds)) }
    if skipped > 0 { asked.append(.own("skip", String(skipped))) }
    asked.append(.own("limit", String(limit)))
    // a line's time is its instance's clock's, and the kept days bound its arrival by the server's
    var answer = Answer("logs", of, asked) {
      "a line is kept \(keptDays) days from its arrival, so one at a time before \(shown($0)) is here only where its "
        + "instance's clock was behind"
    }
    if lines.isEmpty, skipped > 0 {
      answer.remark("no data past the lines skipped")
    } else if lines.isEmpty {
      answer.remark(
        "no data: no such line is stored at a time of the window by its instance's clock: none was sent, "
          + whyNotStored(fullDays))
    } else if let since = fullDays.compactMap(\.problemsAloneSince).min(), since < of.window.to {
      answer.remark(
        "from \(shown(since)) the project's day was full, so later lines may be missing")
    }
    // the one line asked for is shown whole, as far as an answer holds it
    let isLone = limit == 1
    let bytes = isLone ? maxLoneLineBytes : maxLineBytes
    if !isLone, page.contains(where: { $0.message.utf8.count > bytes }) {
      answer.remark(
        "a message past \(bytes) bytes is cut: the same call with --limit 1, --from <its at> and --skip <how many lines "
          + "at that time come before it> shows \(maxLoneLineBytes)"
      )
    }
    var instances: [QueriedInstance] = []
    var traces: [String] = []
    for line in page {
      if !instances.contains(line.from) { instances.append(line.from) }
      if let trace = line.traceID, !traces.contains(trace) { traces.append(trace) }
    }
    let (places, traceIDs) = (instances, traces)
    answer.addInstances(places, withService: false)
    answer.add(
      "traces", Array(traceIDs.enumerated()),
      [.own("t") { String($0.offset + 1) }, .own("trace") { $0.element }]
    ) { "\($0) of \(traceIDs.count) traces shown" }
    let (rows, skipped, end) = (lines, skippedAtItsFirst, shown(of.window.to))
    answer.add(
      "lines", page,
      [
        .own("at") { shown($0.at) }, .own("severity") { $0.severity.rawValue },
        .own("i") { line in places.firstIndex(of: line.from).map { String($0 + 1) } },
        .own("t") { line in
          line.traceID.flatMap { traceIDs.firstIndex(of: $0) }.map { String($0 + 1) }
        },
        .untrusted("message", atMost: bytes) { $0.message },
        .untrusted(
          "attributes", attributes: \.attributes, atMost: isLone ? bytes / 2 : maxFieldBytes,
          eachAtMost: isLone ? bytes / 2 : maxFieldBytes),
      ], isCut: lines.count > page.count
    ) {
      "the first \($0) lines shown"
    } next: { shownRows in
      // the first line not shown, and how many at its time come before it
      let next = rows[shownRows]
      let before =
        rows.prefix(shownRows).count { $0.at == next.at } + (next.at == rows[0].at ? skipped : 0)
      // each said whatever this call was given: a --to left out is another time by then, and a --skip kept leaves out
      // lines no page showed
      return "the same call with --from \(shown(next.at)) --to \(end) --skip \(before)"
    }
    return answer
  }
}
