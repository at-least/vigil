import AgentAnswers
import Domain
import Testing

private let start = Timestamp(rawValue: 1_797_940_800_000_000)

private func line(_ message: String, at milliseconds: Int64 = 0, trace: String? = nil)
  -> QueriedLine
{
  QueriedLine(
    at: start.adding(milliseconds * 1_000),
    from: QueriedInstance(
      service: "ios", version: "2.0", build: "212", instance: "i-1", host: nil, counts: true),
    severity: .warn, message: message, attributes: [Attribute(key: "cart", value: "7")],
    traceID: trace, spanID: nil)
}

private func logs(
  _ lines: [QueriedLine], limit: Int = 50, skipped: Int = 0, instance: String? = nil,
  fullDays: [ProjectDay] = []
) -> String {
  LogsAnswer(
    of: ServiceWindow(
      project: "shop", service: "ios", kind: .app,
      window: Window(from: start, to: start.adding(1_000_000), keptFrom: nil)),
    severity: .warn, instance: instance, attribute: Attribute(key: "cart", value: "7"),
    holds: "stock", skipped: skipped, limit: limit, lines: lines, skippedAtItsFirst: skipped,
    fullDays: fullDays
  ).text
}

@Test func aPageOfLinesNamesEachInstanceAndTraceOnce() {
  #expect(
    logs([
      line("no stock", trace: "0a"), line("no stock left", at: 12, trace: "0a"),
      line("stock", at: 13),
    ]) == """
      logs project=shop service=ios from=2026-12-22T12:00:00Z to=2026-12-22T12:00:01Z severity=warn \
      attr(untrusted)="cart=7" text(untrusted)="stock" limit=50
      releases: r release(untrusted)
      1 "2.0 (212)"
      instances: i r instance
      1 1 i-1
      traces: t trace
      1 0a
      lines: at severity i t message(untrusted) attributes(untrusted)
      2026-12-22T12:00:00Z warn 1 1 "no stock" "cart"="7"
      2026-12-22T12:00:00.012Z warn 1 1 "no stock left" "cart"="7"
      2026-12-22T12:00:00.013Z warn 1 - "stock" "cart"="7"
      """)
}

/// A service whose lines end at noon as its project's day was full is not taken for one that went quiet; a day that was full
/// only after the window is not said where lines are shown, though a phone may have sent some of the window's on it.
@Test func aPageOfLinesSaysThatTheDayWasFull() {
  func said(secondsAfter seconds: Int64) -> String {
    let since = start.adding(seconds * 1_000_000)
    let full = ProjectDay(
      day: since.day, rows: 0, bytes: 0, problemsAloneSince: since, countsAloneSince: nil)
    return logs([line("a")], fullDays: [full])
  }
  #expect(
    said(secondsAfter: 0).contains(
      "; from 2026-12-22T12:00:00Z the project's day was full, so later lines may be missing\n"))
  #expect(!said(secondsAfter: 1).contains("full"))
}

/// The next page starts at the first line this one left out, past those at its time that were read: where this page
/// began in the middle of a time and ends in it, the ones before it too. It says each of the three whatever this call
/// was given: left out, `--to` is a later time by then, and the `--skip` this call had would leave out lines.
@Test func aPageOfLinesNamesWhereTheNextBegins() {
  func next(_ answer: String) -> String? {
    answer.split(separator: "\n").last.map(String.init)
  }
  let end = "2026-12-22T12:00:01Z"
  let first = logs([line("a"), line("b", at: 5), line("c", at: 5)], limit: 2)
  #expect(first.contains("; cut: the first 2 lines shown\n"), "\(first)")
  #expect(
    next(first) == "next: the same call with --from 2026-12-22T12:00:00.005Z --to \(end) --skip 1")
  let within = logs([line("a"), line("b"), line("c")], limit: 2, skipped: 40)
  #expect(
    next(within) == "next: the same call with --from 2026-12-22T12:00:00Z --to \(end) --skip 42")
  let past = logs([line("a"), line("b"), line("c", at: 7)], limit: 2, skipped: 40)
  #expect(
    next(past) == "next: the same call with --from 2026-12-22T12:00:00.007Z --to \(end) --skip 0")
  // cut by its bytes, it goes on from the first line that did not fit
  let long = String(repeating: "a", count: maxLineBytes)
  let bound = logs((0..<100).map { line(long, at: $0) }, limit: 100)
  let shown = bound.split(separator: "\n").count { $0.contains(" warn 1 - ") }
  #expect((1..<100).contains(shown))
  #expect(
    next(bound)
      == "next: the same call with --from \(shownTime(Int64(shown))) --to \(end) --skip 0",
    "\(bound.suffix(200))")
}

private func shownTime(_ milliseconds: Int64) -> String {
  shown(start.adding(milliseconds * 1_000))
}

@Test func aLongLineIsShownWholerAlone() {
  let long = String(repeating: "a", count: maxLoneLineBytes)
  let many = logs([line(long), line("b")])
  #expect(many.contains("\"+\(maxLoneLineBytes - maxLineBytes)_bytes"), "\(many)")
  #expect(
    many.contains("; a message past \(maxLineBytes) bytes is cut: the same call with --limit 1, "))
  let lone = logs([line(long)], limit: 1)
  #expect(lone.contains("\"\(long)\" "))
  #expect(!lone.contains("is cut: "))
}

/// A page's instances and traces are those of its own lines, so many of them leave out lines and never every one, whose
/// next call would be the same call.
@Test func aPageHoldsALineHoweverManyInstancesItsLinesHave() throws {
  let lines = (0..<200).map { place in
    var one = line("a", at: Int64(place), trace: "\(place)" + String(repeating: "0", count: 29))
    one.from.instance = "\(place)" + String(repeating: "f", count: 33)
    return one
  }
  let page = logs(lines, limit: 200)
  #expect(page.utf8.count <= maxAnswerBytes)
  let shown = page.split(separator: "\n").count { $0.contains(" warn ") }
  #expect((20..<200).contains(shown))
  #expect(page.contains("\n\(shown) 1 \(shown - 1)f"), "\(page.prefix(600))")
  #expect(!page.contains("\n\(shown + 1) 1 "), "an instance no line shown names")
  #expect(!page.contains(" instances shown"))
}

/// A line of which every byte is written as two fits its answer, shown to its bound.
@Test func aLoneLineOfEscapedBytesFitsItsAnswer() {
  let quotes = String(repeating: "\"", count: 2 * maxLoneLineBytes)
  var one = line(quotes)
  one.attributes = (0..<9).map { _ in Attribute(key: quotes, value: quotes) }
  one.from.host = quotes
  one.from.version = quotes
  let answer = logs([one], limit: 1)
  #expect(answer.utf8.count <= maxAnswerBytes)
  #expect(
    answer.contains(
      " \"" + String(repeating: "\\\"", count: maxLoneLineBytes) + "\"+\(maxLoneLineBytes)_bytes "),
    "\(answer.prefix(600))")
}

/// Those skipped are stored lines, so an answer past the last of them does not say that none is.
@Test func aPageOfLinesPastTheLastSaysSoAndNotThatNoneIsStored() {
  let past = logs([], skipped: 3)
  #expect(past.contains("; no data past the lines skipped"), "\(past)")
  #expect(!past.contains("no such line is stored"), "\(past)")
}
