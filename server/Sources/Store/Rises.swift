public import Domain
import Foundation
import OneSQLite

/// A share of a service that rose, or a name that became slower, as an hour's look found it and before it is known whether it is a
/// thing of its own.
public struct Suspect: Equatable, Sendable {
  public var cause: Cause
  public var title: SentText
  public var service: StoredService
  public var facts: ProblemFacts
  public var release: ReleaseID
  /// How often an unchanged rate would have it so.
  public var chance: Double
  /// The causes of what ran inside the most of its runs.
  public var inside: [Cause] = []
  /// Whether the most of its runs are told of already: by an error of theirs that has a problem, or by a server that was silent.
  public var isToldOf = false
}

/// What an hour's look asked of a part of a service: how many shares, and which of them are suspects.
public struct Asked: Equatable, Sendable {
  public var shares = 0
  public var suspects: [Suspect] = []

  public init() {}
}

/// The most rows of an end that say how often one caller had it, the newest of the releases since a rise and of those before it, each the
/// half of it, and of how many of them it is asked what ran inside.
/// Guesses, measured on no app.
let maxRowsOfASuspect = 5_000
let runsLookedInto = 40

/// The most hosts whose silence may tell of a failure of an app, those that fell silent last. A guess, measured on no app.
private let maxSilencesLookedAt = 100

/// A name of an operation, as the hour's look goes through them.
public struct AskedName: Equatable, Sendable {
  public var id: RunNameID
  public var name: String
}

extension ReadTx {
  /// Production's names of the service, but `otherRuns`, whose runs are of any number of names.
  public func namesAsked(of service: ServiceID) throws -> [AskedName] {
    try db.rows(
      """
      SELECT id, name FROM run_names WHERE service_id = \(service.rawValue) AND counts AND name <> \(otherRuns) ORDER BY id
      """
    ).map { AskedName(id: try $0.raw("id"), name: try $0["name"]) }
  }

  /// Asks of a name whether the share of any of its refused and failed ends rose, or it became slower.
  public func askOf(
    _ name: AskedName, of service: StoredService, releases: [LiveRelease], in counted: CountedIn
  ) throws -> Asked {
    var asked = Asked()
    let runs = try runs(of: name.id, in: counted)
    // lookup: the name's runs of a release, found by the release
    var wholes: [ReleaseID: Int] = [:]
    for one in runs { wholes[one.release, default: 0] += one.runs }
    var ends: [(outcome: RunOutcome, word: String)] = []
    for one in runs where one.outcome != .ok && one.word != otherRuns {
      if ends.last.map({ $0 == (one.outcome, one.word) }) != true {
        ends.append((one.outcome, one.word))
      }
    }
    for (outcome, word) in ends {
      let cause = Cause.end(name.id, outcome, word: SentText(word))
      // a stop, or a caller who left, is no fault
      guard outcome == .refused || word != cancelledWord else { continue }
      asked.shares += 1
      // lookup: the end's runs of a release, found by the release
      var counts: [ReleaseID: Int] = [:]
      for one in runs where one.outcome == outcome && one.word == word {
        counts[one.release, default: 0] += one.runs
      }
      let shares = releases.map {
        (release: $0.id, share: Share(counts[$0.id] ?? 0, of: wholes[$0.id] ?? 0))
      }
      guard let found = risen(shares) else { continue }
      let rows = try rowsOfAnEnd(
        of: name.id, outcome: outcome, word: word, slowerThan: nil, roseIn: found.release,
        in: counted)
      guard let risen = ofCallers(found, rows) else { continue }
      asked.suspects.append(
        try suspect(
          cause, name.name, of: service,
          facts: .more(.init(since: risen.since, before: risen.before)),
          release: risen.release, chance: risen.chance, rows: rows))
    }
    asked.shares += 1
    let durations = try durations(of: name.id, in: counted)
    if let slowed = slowed(
      releases.map { (release: $0.id, durations: durations[$0.id] ?? RunDurations()) })
    {
      let rows = try rowsOfAnEnd(
        of: name.id, outcome: .ok, word: nil,
        slowerThan: slowed.facts.p95Before,
        roseIn: slowed.release, in: counted)
      let found = Risen(
        since: slowed.facts.longer, before: slowed.facts.longerBefore, release: slowed.release,
        chance: slowed.chance)
      if let risen = ofCallers(found, rows) {
        var facts = slowed.facts
        (facts.longer, facts.longerBefore) = (risen.since, risen.before)
        asked.suspects.append(
          try suspect(
            .slow(name.id), name.name, of: service, facts: .slower(facts),
            release: slowed.release, chance: risen.chance, rows: rows))
      }
    }
    return asked
  }

  private func suspect(
    _ cause: Cause, _ title: String, of service: StoredService, facts: ProblemFacts,
    release: ReleaseID, chance: Double, rows: [RowOfAnEnd]
  ) throws -> Suspect {
    var suspect = Suspect(
      cause: cause, title: SentText(title), service: service, facts: facts, release: release,
      chance: chance)
    let looked = rows.lazy.filter { $0.release.rawValue >= release.rawValue }.prefix(runsLookedInto)
    guard !looked.isEmpty else { return suspect }
    let isSlow = facts.rule == .slower
    let silences = service.kind == .app && !isSlow ? try silences(in: service.project) : []
    let toldBy = service.kind.toldBy
    var told = 0
    // lookup: how many of the runs had something of the cause inside them, found by the cause
    var inside: [Cause: Int] = [:]
    for row in looked {
      let trace = lowercaseHex(row.trace)
      let ran = ranInside(
        row.span, among: try runs(ofTrace: trace, in: service.project, of: toldBy))
      let isOfASilence =
        !ran.contains { $0.service != service.id }
        && silences.contains { $0.from <= row.at && row.at <= $0.to }
      if try !isSlow
        && (isOfASilence || hasAnErrorWithAProblem(trace: trace, in: service.project, of: toldBy))
      {
        told += 1
      }
      let causes = ran.filter { ($0.outcome == .ok) == isSlow }.map {
        isSlow ? Cause.slow($0.name) : $0.cause
      }
      // lookup: each cause of a run once
      for cause in Set(causes) { inside[cause, default: 0] += 1 }
    }
    suspect.isToldOf = told * 2 > looked.count
    suspect.inside = inside.filter { $0.value * 2 > looked.count }.map(\.key)
    return suspect
  }

  /// When a server of the project was silent, as far as the newest problems of its hosts tell of it: from the last sign of a process until
  /// the next start of one of its service, on whichever host, as one that is taken away for good leaves the others to serve.
  private func silences(in project: ProjectID) throws -> [Absence] {
    try db.rows(
      """
      SELECT cause, facts FROM problems WHERE project_id = \(project.rawValue) AND (cause BETWEEN '{"restarted"' AND '{"restarted#'
      OR cause BETWEEN '{"silent"' AND '{"silent#') ORDER BY found_at DESC LIMIT \(maxSilencesLookedAt)
      """
    ).compactMap { row in
      let service: ServiceID
      switch try row.json("cause") as Cause {
      case .silent(let of, _), .restarted(let of, _): service = of
      case .group, .end, .slow, .silentFlow, .notFollowed: return nil
      }
      let lastSign: Timestamp
      switch try row.json("facts") as ProblemFacts {
      case .silentProcess(let silent): lastSign = silent.lastSign
      case .restarted(let restart): lastSign = restart.lastSign
      default: return nil
      }
      let next: Timestamp? = try db.row(
        """
        SELECT MIN(started_at) AS started_at FROM instances INDEXED BY instances_by_life
        WHERE service_id = \(service.rawValue) AND last_at > \(lastSign.rawValue) AND started_at > \(lastSign.rawValue) AND counts
        """)?.rawIfAny("started_at")
      return Absence(from: lastSign, to: next ?? Timestamp(rawValue: .max))
    }
  }

  /// The share of a problem's cause in the releases of `counted`, with each caller counted once a day, as the share was that the
  /// problem was opened by. The events of a group say no caller.
  func shareByCaller(_ share: Share, of cause: Cause, longerThan place: Int?, in counted: CountedIn)
    throws -> Share
  {
    guard let first = counted.releases.first else { return share }
    switch cause {
    case .end(let name, let outcome, let word):
      return onceACaller(
        share,
        try rowsOfAnEnd(
          of: name, outcome: outcome, word: word.rawValue, slowerThan: nil, roseIn: first,
          in: counted))
    case .slow(let name):
      return onceACaller(
        share,
        try rowsOfAnEnd(
          of: name, outcome: .ok, word: nil, slowerThan: place, roseIn: first, in: counted))
    case .group, .restarted, .silent, .silentFlow, .notFollowed: return share
    }
  }

  /// The newest rows of the runs of a name that ended so, or that took longer than those of the bucket of `durationBuckets`, of what its share was counted in
  /// alone: of each of its ends a page of the releases since the one that rose, and one of those before it. Neither takes the other's
  /// place, nor does a version that is not live, or an hour whose counts are not whole. Each release says its newest of an end by the index.
  private func rowsOfAnEnd(
    of name: RunNameID, outcome: RunOutcome, word: String?, slowerThan place: Int?,
    roseIn rose: ReleaseID, in counted: CountedIn
  ) throws -> [RowOfAnEnd] {
    let bound = place.map { durationBuckets[min($0, durationBuckets.count - 1)] } ?? -1
    let ofWord: SQL = word.map { " AND word = \($0)" } ?? ""
    let ends: [Int64] = try db.values(
      """
      SELECT id FROM run_ends WHERE name_id = \(name.rawValue) AND outcome = \(outcome.rawValue)\(sql: ofWord) ORDER BY id
      """)
    let since = counted.releases.filter { $0.rawValue >= rose.rawValue }
    let before = counted.releases.filter { $0.rawValue < rose.rawValue }
    let whole = try storedJSON(counted.wholeTimes)
    let most = maxRowsOfASuspect / 2
    return try ends.flatMap { end in
      try [since, before].flatMap { releases in
        try db.rows(
          """
          SELECT release_id, at, caller, trace_id, span_id FROM (SELECT taken.id FROM json_each(\(try storedJSON(releases.map(\.rawValue))))
          AS made CROSS JOIN json_each(\(whole)) AS whole CROSS JOIN runs AS taken ON taken.id IN (SELECT id FROM runs
          WHERE end_id = \(end) AND release_id = made.value AND at >= whole.value ->> 0 AND at < whole.value ->> 1 AND counts
          ORDER BY at DESC LIMIT \(most)) ORDER BY taken.at DESC LIMIT \(most)) AS newest
          CROSS JOIN runs ON runs.id = newest.id WHERE duration_us > \(bound)
          """)
      }.map {
        RowOfAnEnd(
          release: try $0.raw("release_id"), at: try $0.raw("at"), caller: try $0["caller"],
          trace: try $0["trace_id"], span: try $0["span_id"])
      }
    }.sorted { $0.at > $1.at }
  }

  /// Asks of the next groups past `passed` that were met lately. A group that no problem is of, as its release was not live or the
  /// apps' day was full, is one to open; so is one whose problem is marked with a fix that a live release holds and met it in, as that
  /// one was not live when it did; and one of a `warn` opens by a share that rose alone.
  // lookup: how many shares were asked of a service, found by the service
  public func askOfGroups(after passed: GroupID, limit: Int, at now: Timestamp) throws -> (
    last: GroupID?,
    shares: [ServiceID: Int], suspects: [Suspect], toOpen: [(group: GroupID, release: ReleaseID)]
  ) {
    let day = now.day - Int64(daysOfARise)
    let rows = try db.rows(
      """
      SELECT groups.id, groups.service_id, groups.title, groups.is_warning, groups.seen_day, groups.has_hours,
      problems.id AS problem, problems.state FROM groups LEFT JOIN problems ON problems.group_id = groups.id
      WHERE groups.id > \(passed.rawValue) ORDER BY groups.id LIMIT \(limit)
      """)
    // lookup: as of the answer
    var shares: [ServiceID: Int] = [:]
    var suspects: [Suspect] = []
    var toOpen: [(group: GroupID, release: ReleaseID)] = []
    // lookup: a service's counts, read once a page, found by the service
    var services: [ServiceID: (of: StoredService, in: CountedIn, wholes: [ReleaseID: Int])] = [:]
    for row in rows {
      let seen: Int64 = try row["seen_day"]
      guard seen >= day, try row["has_hours"] else { continue }
      let group: GroupID = try row.raw("id")
      let id: ServiceID = try row.raw("service_id")
      if services[id] == nil {
        let service = try service(id)
        let counted = try countedLately(of: service, at: now).in
        services[id] = (service, counted, try wholes(of: service, in: counted))
      }
      guard let (service, counted, wholes) = services[id] else { continue }
      let events = try events(of: group, in: counted)
      if try !row["is_warning"] {
        let problem: ProblemID? = try row.rawIfAny("problem")
        let state: ProblemState? = try row.rawIfAny("state")
        let first = try counted.releases.first { release in
          guard events[release] ?? 0 > 0 else { return false }
          guard let problem, let state else { return true }
          switch state {
          case .open, .dismissed: return false
          // of one that nobody marked no release holds a fix
          case .fixed, .gone, .quiet: return try holdsTheFix(release, of: problem)
          }
        }
        if let first { toOpen.append((group, first)) }
        continue
      }
      shares[id, default: 0] += 1
      guard
        let risen = risen(
          counted.releases.map { ($0, Share(events[$0] ?? 0, of: wholes[$0] ?? 0)) })
      else { continue }
      suspects.append(
        Suspect(
          cause: .group(group), title: SentText(try row["title"]), service: service,
          facts: .more(.init(since: risen.since, before: risen.before)), release: risen.release,
          chance: risen.chance))
    }
    return (try rows.last?.raw("id"), shares, suspects, toOpen)
  }
}

/// A run's row, as it is asked whose it is and what ran inside it.
private struct RowOfAnEnd {
  var release: ReleaseID
  var at: Timestamp
  var caller: String?
  var trace: Data
  var span: Data
}

private struct CallerOfADay: Hashable {
  var caller: String
  var day: Int64
}

/// The share with each caller counted once a day, by the rows that are there of its runs: who tries again and again would else say
/// of one person what is said of many. A run that says no caller is one of its own.
private func onceACaller(_ share: Share, _ rows: [RowOfAnEnd]) -> Share {
  guard !rows.isEmpty else { return share }
  // lookup: each caller of a day once
  let callers = Set(
    rows.compactMap { row in row.caller.map { CallerOfADay(caller: $0, day: row.at.day) } })
  let own = rows.count { $0.caller == nil }
  let part = Double(callers.count + own) / Double(rows.count)
  return Share(
    max(min(share.count, 1), Int(holding: (Double(share.count) * part).rounded())), of: share.of)
}

/// The rise with each caller counted once a day. Nil where it is none any more.
private func ofCallers(_ found: Risen, _ rows: [RowOfAnEnd]) -> Risen? {
  let since = onceACaller(
    found.since, rows.filter { $0.release.rawValue >= found.release.rawValue })
  let before = onceACaller(
    found.before, rows.filter { $0.release.rawValue < found.release.rawValue })
  guard let chance = since.chanceOfRise(over: before), chance < riseChance else { return nil }
  return Risen(since: since, before: before, release: found.release, chance: chance)
}

/// The suspects that are a thing of their own: not one whose runs are told of already, nor one of which the most runs held something
/// that is a suspect itself or has a problem that is not over (`hasAProblem`), as what ran innermost is where the fault is.
public func ofTheirOwn(_ suspects: [Suspect], hasAProblem: (Cause) throws -> Bool) rethrows
  -> [Suspect]
{
  var left = suspects.filter { !$0.isToldOf }
  // what a suspect's error or silence tells of tells of what it ran inside too
  // lookup: whether a cause is one of them
  var told: Set<Cause> = Set(suspects.filter(\.isToldOf).map(\.cause))
  var own: [Suspect] = []
  while !left.isEmpty {
    // lookup: whether a cause is one of them
    let causes = Set(left.map(\.cause))
    // one that holds no other suspect; where two hold each other, the first
    let next = left.firstIndex { $0.inside.allSatisfy { !causes.contains($0) } } ?? 0
    let suspect = left.remove(at: next)
    if try !suspect.inside.contains(where: { try told.contains($0) || hasAProblem($0) }) {
      own.append(suspect)
    }
    told.insert(suspect.cause)
  }
  return own
}
