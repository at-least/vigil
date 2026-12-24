public import Domain

/// The operations, and the lines, one `trace` answer shows at most: a guess, measured on no app.
public let maxTraceAnswerRows = 50
/// The errors one `trace` answer names at most: a guess, measured on no app.
public let maxTraceErrorRows = 10

/// An operation in the tree its trace is.
public struct TreeOperation: Equatable, Sendable {
  public var operation: TracedOperation
  /// Its place in the tree read from the top, from 1.
  public var number: Int
  public enum Parent: Equatable, Sendable {
    /// It names none: the trace begins at it.
    case none
    /// It names one that is not among the operations.
    case missing
    /// It names one that began in it itself, or in what did: a client's mistake. The first by time of those that name each
    /// other so.
    case ring
    /// By its number.
    case operation(Int)
  }
  public var parent: Parent
}

/// The operations as the tree they are, each before those that began in it, and those by when they started: one whose
/// parent is not here stands at the top. Every one is in it once, whatever parents a client named.
public func tree(_ operations: [TracedOperation]) -> [TreeOperation] {
  let places = operations.indices.sorted {
    (operations[$0].startedAt, $0) < (operations[$1].startedAt, $1)
  }
  // lookup: read by a span's id alone
  var placeOf: [String: Int] = [:]
  for place in places where placeOf[operations[place].spanID] == nil {
    placeOf[operations[place].spanID] = place
  }
  let parents = operations.map { $0.parentSpanID.flatMap { placeOf[$0] } }
  var children = Array(repeating: [Int](), count: operations.count)
  for place in places {
    if let parent = parents[place] {
      children[parent].append(place)
    }
  }
  var numbers = Array(repeating: 0, count: operations.count)
  var read: [TreeOperation] = []
  func readDown(from top: Int) {
    var waiting = [top]
    while let place = waiting.popLast() {
      guard numbers[place] == 0 else { continue }
      numbers[place] = read.count + 1
      let parent: TreeOperation.Parent =
        if place != top, let parent = parents[place] {
          .operation(numbers[parent])
        } else if parents[place] != nil {
          .ring
        } else {
          operations[place].parentSpanID == nil ? .none : .missing
        }
      read.append(
        TreeOperation(operation: operations[place], number: read.count + 1, parent: parent))
      waiting += children[place].reversed()
    }
  }
  for place in places where parents[place] == nil {
    readDown(from: place)
  }
  // what is left hangs off a ring, or is in it: followed up by its own parents, each comes round to an operation of one
  for place in places where numbers[place] == 0 {
    // lookup: each is asked whether it was passed
    var passed: Set<Int> = []
    var above = place
    while passed.insert(above).inserted, let parent = parents[above] {
      above = parent
    }
    var ring = [above]
    while let parent = parents[ring[ring.count - 1]], parent != above {
      ring.append(parent)
    }
    readDown(
      from: ring.min {
        (operations[$0].startedAt, $0) < (operations[$1].startedAt, $1)
      } ?? above)
  }
  return read
}

/// Of a tree the operations an answer shows, at most `limit`, in the tree's order: each problem with those it ran in as
/// far up as there is room, then the first of the others. The one of the span `asked` for comes before any.
public func shownOperations(
  _ tree: [TreeOperation], limit: Int, asked: String? = nil
) -> [TreeOperation] {
  guard tree.count > limit else { return tree }
  var isShown = Array(repeating: false, count: tree.count)
  var left = limit
  func show(_ index: Int) {
    guard !isShown[index], left > 0 else { return }
    isShown[index] = true
    left -= 1
  }
  let own = tree.indices.filter { tree[$0].operation.spanID == asked }.prefix(1)
  for index in own + tree.indices.filter({ tree[$0].operation.isProblem }) where left > 0 {
    show(index)
    var above = tree[index].parent
    // a parent stands before what began in it, so this ends
    while left > 0, case .operation(let number) = above {
      show(number - 1)
      above = tree[number - 1].parent
    }
  }
  for index in tree.indices {
    show(index)
  }
  return tree.indices.filter { isShown[$0] }.map { tree[$0] }
}

/// The lines by when they were written, those of one moment as they arrived.
public func inTimeOrder(_ lines: [QueriedLine]) -> [QueriedLine] {
  lines.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }
    .map(\.element)
}

/// Of the lines by time those an answer shows, at most `limit`: those of warn and above first, then the first others.
public func shownLines(_ lines: [QueriedLine], limit: Int) -> [QueriedLine] {
  guard lines.count > limit else { return lines }
  let grave = lines.indices.filter { lines[$0].severity >= .warn }.prefix(limit)
  let others = lines.indices.filter { lines[$0].severity < .warn }.prefix(limit - grave.count)
  return (grave + others).sorted().map { lines[$0] }
}

/// The full days that `whyNotStored` names; the later ones it counts.
private let maxNamedFullDays = 3

/// Why a row that was sent may not be stored, as each query that answers of single rows says it: the keep rule, and the
/// project's days, those it may have arrived on, that did not store everything.
func whyNotStored(_ fullDays: [ProjectDay]) -> String {
  let since = fullDays.compactMap(\.problemsAloneSince).sorted()
  let named = since.prefix(maxNamedFullDays).map { "from \(shown($0)) until 24:00 UTC" }
  return "or it came with a problem past those that vigil keeps, which is counted and not stored"
    + (named.isEmpty
      ? "" : ", or it arrived when the project's day was full: \(named.joined(separator: ", "))")
    + (since.count > named.count
      ? " and on \(counted(since.count - named.count, "later day"))" : "")
}

/// What `trace` answers: a trace's operations as a tree, its errors and its lines, across the services it reached.
public struct TraceAnswer: Sendable {
  public var project: String
  public var id: String
  public var trace: QueriedTrace
  /// Every kept day of the project that did not store everything.
  public var fullDays: [ProjectDay]

  public init(project: String, id: String, trace: QueriedTrace, fullDays: [ProjectDay]) {
    self.project = project
    self.id = id
    self.trace = trace
    self.fullDays = fullDays
  }

  public var text: String {
    let tree = tree(trace.operations)
    let lines = inTimeOrder(trace.lines)
    // fewer rows are chosen anew until they fit, so what is left out is never what the choice puts first: of the lines
    // before the operations, as `logs` has those and no call lists these; one of each fits whatever a client named it
    let limits = sequence(first: maxTraceAnswerRows) { $0 > 1 ? $0 / 2 : nil }
    for operations in limits {
      for shownLines in limits {
        let text = answer(tree, lines, atMost: (operations, shownLines)).text(atMost: .max)
        if text.utf8.count <= maxAnswerBytes { return text }
      }
    }
    return answer(tree, lines, atMost: (1, 1)).text(atMost: maxAnswerBytes)
  }

  private func answer(
    _ tree: [TreeOperation], _ lines: [QueriedLine], atMost limit: (operations: Int, lines: Int)
  ) -> Answer {
    var answer = Answer("trace", [.own("project", project), .own("id", id)])
    let starts = trace.operations.map(\.startedAt) + lines.map(\.at) + trace.errors.map(\.at)
    guard let start = starts.min() else {
      answer.remark(
        "no data: no operation, line or error of the trace is stored in the project; one that arrived is kept "
          + "\(keptDays) days, and of a trace outside the sample its problems alone are sent, \(whyNotStored(fullDays))"
      )
      return answer
    }
    let end =
      (trace.operations.map { $0.startedAt.adding($0.durationMicroseconds) } + starts).max()
      ?? start
    answer.remark(
      "at_ms counts from \(shown(start)), each row's by its own instance's clock")
    if trace.hasMore {
      answer.remark(
        "the trace holds more rows than were read, those of each service that arrived first")
    }
    let operations = shownOperations(tree, limit: limit.operations)
    let shownLines = shownLines(lines, limit: limit.lines)
    let errors = Array(
      trace.errors.sorted { ($0.at, $0.report.rawValue) < ($1.at, $1.report.rawValue) }
        .prefix(min(limit.operations, maxTraceErrorRows)))
    if operations.contains(where: { $0.parent == .missing }) {
      answer.remark(
        "parent ? is an operation not stored: still to arrive, or outside the sample and no problem, "
          + whyNotStored(fullDays.filter { $0.day >= start.day })
      )
    }
    if operations.contains(where: { $0.parent == .ring }) {
      answer.remark(
        "parent ring is an operation that its client says began in this one too, so the trace begins at neither"
      )
    }
    if !errors.isEmpty {
      answer.remark("vigil report --id <report> reads an error")
    }
    var instances: [QueriedInstance] = []
    for one in operations.map(\.operation.from) + errors.map(\.from) + shownLines.map(\.from)
    where !instances.contains(one) {
      instances.append(one)
    }
    let places = instances
    func place(_ from: QueriedInstance) -> String? {
      places.firstIndex(of: from).map { String($0 + 1) }
    }
    func offset(_ time: Timestamp) -> String {
      String(time.milliseconds - start.milliseconds)
    }
    answer.addInstances(places, withService: true)
    let problems = (
      shown: operations.count { $0.operation.isProblem }, all: tree.count { $0.operation.isProblem }
    )
    // an operation not read may have been a problem
    let areProblemsShown = !trace.hasMore && problems.shown == problems.all
    answer.add(
      "operations", operations,
      [
        .own("n") { String($0.number) },
        .own("parent") {
          switch $0.parent {
          case .none: nil
          case .missing: "?"
          case .ring: "ring"
          case .operation(let number): String(number)
          }
        },
        .own("at_ms") { offset($0.operation.startedAt) },
        .own("took") { shownMilliseconds($0.operation.durationMicroseconds) },
        .own("outcome") {
          problemWord($0.operation.outcome, isProblem: $0.operation.isProblem)
        },
        .own("i") { place($0.operation.from) },
        .untrusted("name") { $0.operation.name },
        .untrusted("reason") { $0.operation.reason },
        .untrusted(
          "attributes", attributes: { $0.operation.attributes }, atMost: maxFieldBytes),
      ], isCut: operations.count < tree.count
    ) {
      "\($0) of \(tree.count) operations shown, the problems and what they ran in first"
        + (areProblemsShown
          ? ": every other one ended ok"
          : problems.shown < problems.all
            ? ", \(problems.shown) of \(problems.all) problems among them" : "")
    }
    let errorCount = trace.errors.count
    answer.add(
      "errors", errors,
      [
        .own("report") { String($0.report.rawValue) }, .own("at_ms") { offset($0.at) },
        .own("i") { place($0.from) }, .own("group") { $0.group.map { String($0.rawValue) } },
        .untrusted("title") { $0.title },
      ], isCut: errors.count < errorCount
    ) { "the first \($0) of \(errorCount) errors shown" }
    // lookup: read by a span's id alone
    var numbers: [String: Int] = [:]
    for row in tree where numbers[row.operation.spanID] == nil {
      numbers[row.operation.spanID] = row.number
    }
    let numberOf = numbers
    let graveOut = lines.count { $0.severity >= .warn } - shownLines.count { $0.severity >= .warn }
    let project = project
    answer.add(
      "lines", shownLines,
      [
        .own("at_ms") { offset($0.at) }, .own("severity") { $0.severity.rawValue },
        .own("i") { place($0.from) },
        .own("n") { $0.spanID.flatMap { numberOf[$0] }.map(String.init) },
        .untrusted("message", atMost: maxLineBytes) { $0.message },
        .untrusted("attributes", attributes: \.attributes, atMost: maxFieldBytes),
      ], isCut: shownLines.count < lines.count
    ) {
      "\($0) of \(lines.count) lines shown, those of warn and above first"
        + (graveOut > 0 ? ", \(graveOut) of them among those left out" : "")
        + ": vigil logs --project \(project) "
        + "--service <service> --instance <instance> "
        // one instance's clock may be days off another's, and no window of logs then holds both
        + (end <= start.adding(maxLogsWindow)
          ? "--from \(shown(start)) --to \(shown(end)) has an instance's"
          : "has an instance's, --from and --to taken from its own rows' at_ms, as the instances' clocks are further "
            + "apart than its window")
    }
    return answer
  }
}

extension Answer {
  /// The instances the tables after it name by their places, from 1, and before them the releases these name so: a
  /// server's release is a commit's whole SHA, which each of its processes would repeat. A server's has its machine.
  mutating func addInstances(_ instances: [QueriedInstance], withService: Bool) {
    typealias Row = (offset: Int, element: QueriedInstance)
    func release(_ instance: QueriedInstance) -> String {
      releaseText(version: instance.version, build: instance.build)
    }
    var releases: [String] = []
    for one in instances.map(release) where !releases.contains(one) {
      releases.append(one)
    }
    let (names, count) = (releases, instances.count)
    add(
      "releases", Array(names.enumerated()),
      [.own("r") { String($0.offset + 1) }, .untrusted("release") { $0.element }]
    ) { "\($0) of \(names.count) releases shown" }
    var columns: [Column<Row>] = [.own("i") { String($0.offset + 1) }]
    if withService {
      columns.append(.own("service") { $0.element.service })
    }
    columns += [
      .own("r") { names.firstIndex(of: release($0.element)).map { String($0 + 1) } },
      .own("instance") { $0.element.instance },
    ]
    if instances.contains(where: { $0.host != nil }) {
      columns.append(.untrusted("host") { $0.element.host })
    }
    if instances.contains(where: { !$0.counts }) {
      remark("production no: of its rows no count, finding or deploy reads anything")
      columns.append(.own("production") { $0.element.counts ? "yes" : "no" })
    }
    add("instances", Array(instances.enumerated()), columns) {
      "\($0) of \(count) instances shown"
    }
  }
}
