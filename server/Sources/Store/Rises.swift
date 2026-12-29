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

/// The suspects of a service that a look holds, `maxSuspectsOfAService` at the most, in the order in which they were found: past that the one
/// goes that chance explains best.
public struct HeldSuspects: Equatable, Sendable {
  public private(set) var suspects: [Suspect] = []
  public private(set) var leftOut = 0

  public init() {}

  public mutating func add(_ found: [Suspect]) {
    for suspect in found {
      suspects.append(suspect)
      guard suspects.count > maxSuspectsOfAService,
        let likeliest = suspects.indices.max(by: { suspects[$0].chance < suspects[$1].chance })
      else { continue }
      suspects.remove(at: likeliest)
      leftOut += 1
    }
  }
}

/// How far a look came through the groups, by the day on which each was met last and its id.
public struct GroupPlace: Equatable, Sendable {
  public var seenDay: Int64
  public var group: GroupID
}

/// A group of which the hour's look found that its problem is to open in the release.
public struct GroupToOpen: Equatable, Sendable {
  public var group: GroupID
  public var release: ReleaseID
  var project: ProjectID
  /// The problem that it had, as it was read.
  var problem: StoredProblem?
}

extension GroupToOpen: Judged {
  public var subject: (group: GroupID, project: ProjectID) { (group, project) }
  public var basis: StoredProblem? { problem }

  public static func basis(of asked: (group: GroupID, project: ProjectID), readBy tx: ReadTx)
    throws -> StoredProblem?
  {
    try tx.problem(of: .group(asked.group), in: asked.project)
  }

  public func write(by writer: inout WriterOfWhatStands) throws -> [ProblemNews] {
    try writer.tx.met(group, in: release, trace: nil, reading: &writer.wholes)
  }
}

/// What an hour's look asked of a part of a service: how many shares, and which of them are suspects.
public struct Asked: Equatable, Sendable {
  public var shares = 0
  public var suspects: [Suspect] = []

  public init() {}
}

/// The most rows of a rise that say how often one caller had it, the newest of each of its ends, and of a slowness of each bucket past its bound,
/// in the releases since it and in those before it, each side the half of it, and of how many of those since it, each caller of a day once, it is
/// asked what tells of them and what ran inside them.
/// Guesses, measured on no app.
let maxRowsOfASuspect = 5_000
let runsLookedInto = 40

/// The most suspects of a service that an hour's look holds until it knows which are a thing of their own: those that chance explains
/// least. A guess, measured on no app.
public let maxSuspectsOfAService = 200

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
        of: name.id, .ended(outcome, word: word), roseIn: found.release, in: counted)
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
        of: name.id, .slower(than: slowed.facts.p95Before), roseIn: slowed.release, in: counted)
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
    let looked = spreadOverARise(rows.filter { $0.release.rawValue >= release.rawValue })
    guard !looked.isEmpty else { return suspect }
    let isSlow = facts.rule == .slower
    let toldBy = service.kind.toldBy
    var told = 0
    // lookup: how many of the runs had something of the cause inside them, found by the cause
    var inside: [Cause: Int] = [:]
    for row in looked {
      let trace = lowercaseHex(row.trace)
      let ran = ranInside(
        row.span, among: try runs(ofTrace: trace, in: service.project, of: toldBy))
      let isOfASilence =
        try service.kind == .app && !isSlow && !ran.contains { $0.service != service.id }
        && isToldOfByASilence(ofAServerOf: service.project, at: row.at)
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

  /// Whether a silence of a server of the project tells of a run at `time`: one that a look has written (`silences`), that had not ended by then and
  /// had begun less than `silenceTellsFor` before. The newest silence of a service that began by then says it: an older one ended by the sign
  /// that the newer begins with.
  private func isToldOfByASilence(ofAServerOf project: ProjectID, at time: Timestamp) throws -> Bool
  {
    try db.row(
      """
      SELECT 1 FROM services CROSS JOIN silences ON silences.id = (SELECT id FROM silences WHERE service_id = services.id
      AND from_at > \(time.adding(-silenceTellsFor).rawValue) AND from_at <= \(time.rawValue) ORDER BY from_at DESC LIMIT 1)
      WHERE services.project_id = \(project.rawValue) AND (to_at IS NULL OR to_at >= \(time.rawValue)) LIMIT 1
      """) != nil
  }

  /// The share since each of the rises with each caller counted once a day, and how often chance would have it so over `before` and over
  /// what came earlier, counted so too. The rows are read once for all of them, and the events of a group say no
  /// caller. `durations` are those of a slow name by release, whose runs longer than `place` are the share.
  // lookup: as of `durations`
  func chancesByCaller(
    _ rises: [Risen], of cause: Cause, over before: Share, longerThan place: Int?,
    _ durations: [ReleaseID: RunDurations], in counted: CountedIn
  ) throws -> [RiseByCaller] {
    guard !rises.isEmpty, let first = counted.releases.first else { return [] }
    let rows: [RowOfAnEnd]
    switch cause {
    case .end(let name, let outcome, let word):
      rows = try rowsOfAnEnd(
        of: name, .ended(outcome, word: word.rawValue), roseIn: first, in: counted)
    case .slow(let name):
      guard let place else { fatalError("a slow name's rise was asked for with no p95 of before") }
      rows = try rowsOfAnEnd(of: name, .slower(than: place), roseIn: first, in: counted)
    case .group, .restarted, .silent, .silentFlow, .notFollowed:
      return rises.map { rise in
        RiseByCaller(
          since: rise.since,
          chance: rise.since.chanceOfRise(over: before, and: rise.before, holding: rise.since))
      }
    }
    return rises.map { rise in
      let rowsSince = rows.filter { $0.release.rawValue >= rise.release.rawValue }
      let rowsBefore = rows.filter { $0.release.rawValue < rise.release.rawValue }
      guard let since = onceACaller(rise.since, rowsSince),
        var earlier = onceACaller(rise.before, rowsBefore)
      else { return .notKnown }
      var later = since
      if let place, earlier.isUsual(beside: before) {
        let durationsSince = durations.sum { $0.rawValue >= rise.release.rawValue }
        let durationsBefore = durations.sum { $0.rawValue < rise.release.rawValue }
        // their own p95 with each caller counted once a day, where it is longer than the one before the problem
        var own = place
        while !earlier.isPastTheP95 {
          own += 1
          guard let longer = onceACaller(durationsBefore, longerThan: own, rowsBefore) else {
            return .notKnown
          }
          earlier = longer
        }
        if own > place {
          guard let longer = onceACaller(durationsSince, longerThan: own, rowsSince) else {
            return .notKnown
          }
          later = longer
        }
      }
      return RiseByCaller(
        since: since, chance: since.chanceOfRise(over: before, and: earlier, holding: later))
    }
  }

  /// The newest rows of the runs of a name that are asked for, of what its share was counted in alone: the half of `maxRowsOfASuspect` in the
  /// releases since the one that rose, and as many in those before it, however many ends the name has, and however many releases and breaks
  /// of the hours they lie in. The rows of a side are shared out over its parts: each end of each release, and of what is slower each bucket
  /// past the bound of these, so that no fast run is read. No part takes another's place: each has an even share of what is left when it is
  /// asked, the one with the fewest runs by the counts first, so that what one does not fill is the next ones'. Where there are more
  /// parts than rows to read, those with the most runs have one each.
  private func rowsOfAnEnd(
    of name: RunNameID, _ asked: RunsAsked, roseIn rose: ReleaseID, in counted: CountedIn
  ) throws -> [RowOfAnEnd] {
    let whole = counted.wholeTimes.reversed()
    var rows: [RowOfAnEnd] = []
    for isSince in [true, false] {
      var ofASide = counted
      ofASide.releases = counted.releases.filter { ($0.rawValue >= rose.rawValue) == isSince }
      var left = maxRowsOfASuspect / 2
      let parts = try partsOfAnEnd(of: name, asked, in: ofASide, atMost: left)
      for (asked, part) in parts.enumerated() {
        var ofIt = left / (parts.count - asked)
        var read: [RowOfAnEnd] = []
        for time in whole where ofIt > 0 {
          let before = read.count
          try db.forEachRow(
            """
            SELECT at, caller, trace_id, span_id FROM runs INDEXED BY runs_by_end_release_and_bucket WHERE end_id = \(part.end)
            AND release_id = \(part.release.rawValue) AND ok_duration_bucket IS \(part.bucket) AND at >= \(time[0]) AND at < \(time[1])
            AND counts ORDER BY at DESC LIMIT \(ofIt)
            """
          ) { row in
            read.append(
              RowOfAnEnd(
                bucket: part.bucket, release: part.release, at: try row.raw("at"),
                caller: try row["caller"], trace: try row["trace_id"], span: try row["span_id"]))
          }
          ofIt -= read.count - before
        }
        left -= read.count
        if part.bucket != nil {
          let runsForARow = Double(part.runs) / Double(read.count)
          for place in read.indices { read[place].standsFor = runsForARow }
        }
        rows += read
      }
    }
    return rows.sorted { $0.at > $1.at }
  }

  /// The parts of a side of a rise that have the most runs by the counts, the one with the fewest of these first: no more of them than there are
  /// rows to read, as each has one at the least.
  private func partsOfAnEnd(
    of name: RunNameID, _ asked: RunsAsked, in counted: CountedIn, atMost limit: Int
  ) throws -> [PartOfAnEnd] {
    let query: SQL =
      switch asked {
      case .ended(let outcome, let word):
        """
        SELECT end_id, release_id, NULL AS bucket, SUM(runs) AS runs FROM run_ends CROSS JOIN run_hours ON end_id = run_ends.id
        AND \(sql: try counted.holds())
        WHERE name_id = \(name.rawValue) AND outcome = \(outcome.rawValue) AND word = \(word)
        GROUP BY end_id, release_id ORDER BY 4 DESC, end_id, release_id LIMIT \(limit)
        """
      case .slower(let place):
        """
        SELECT end_id, release_id, held.value ->> 0 AS bucket, SUM(held.value ->> 1) AS runs FROM run_ends
        CROSS JOIN run_hours ON end_id = run_ends.id AND \(sql: try counted.holds())
        CROSS JOIN json_each(durations, '$.buckets') AS held
        WHERE name_id = \(name.rawValue) AND outcome = \(RunOutcome.ok.rawValue) AND held.value ->> 0 > \(place)
        GROUP BY end_id, release_id, bucket ORDER BY 4 DESC, end_id, release_id, bucket LIMIT \(limit)
        """
      }
    return try db.rows(query).map {
      PartOfAnEnd(
        end: try $0["end_id"], release: try $0.raw("release_id"), bucket: try $0["bucket"],
        runs: try $0["runs"])
    }.reversed()
  }

  /// Asks of the next groups after `passed` that were met in the last `daysOfARise` days, the newest first: one that is met again meanwhile
  /// is asked of once, by this look or by the next. A group that no problem is of, as its release was not live or the
  /// apps' day was full, is one to open; so is one whose problem is marked with a fix that a live release holds and met it in after the
  /// mark, as that one was not live when it did; and one of a `warn` opens by a share that rose alone.
  // lookup: how many shares were asked of a service, found by the service
  public func askOfGroups(after passed: GroupPlace?, limit: Int, at now: Timestamp) throws -> (
    last: GroupPlace?,
    shares: [ServiceID: Int], suspects: [Suspect], toOpen: [GroupToOpen]
  ) {
    let day = now.day - Int64(daysOfARise)
    let afterIt: SQL =
      passed.map { " AND (groups.seen_day, groups.id) < (\($0.seenDay), \($0.group.rawValue))" }
      ?? ""
    let rows = try db.rows(
      """
      SELECT groups.id, groups.service_id, groups.title, groups.is_warning, groups.seen_day
      FROM groups INDEXED BY groups_by_day
      WHERE groups.has_hours = 1 AND groups.seen_day >= \(day)\(sql: afterIt)
      ORDER BY groups.seen_day DESC, groups.id DESC LIMIT \(limit)
      """)
    // lookup: as of the answer
    var shares: [ServiceID: Int] = [:]
    var suspects: [Suspect] = []
    var toOpen: [GroupToOpen] = []
    // lookup: a service's counts, read once a page, found by the service
    var services:
      [ServiceID: (
        of: StoredService, live: [LiveRelease], in: CountedIn, wholes: [ReleaseID: Int]
      )] = [:]
    for row in rows {
      let group: GroupID = try row.raw("id")
      let id: ServiceID = try row.raw("service_id")
      if services[id] == nil {
        let service = try service(id)
        let (live, counted) = try countedLately(of: service, at: now)
        services[id] = (service, live, counted, try wholes(of: service, in: counted))
      }
      guard let (service, live, counted, wholes) = services[id] else { continue }
      let events = try events(of: group, in: counted)
      if try !row["is_warning"] {
        let problem = try GroupToOpen.basis(of: (group, service.project), readBy: self)
        // what stands is no thing to open, and is asked nothing
        if let problem, problem.state == .open || problem.state == .dismissed { continue }
        let metIt = live.filter { events[$0.id] ?? 0 > 0 }
        // lookup: whether a release is one of them
        let asked = Set(try releasesAsked(of: problem, among: metIt.map(\.id)))
        let first = try metIt.first { release in
          guard asked.contains(release.id) else { return false }
          guard let problem else { return true }
          return try met(group, in: release, afterTheMarkOf: problem, counted)
        }
        if let first {
          toOpen.append(
            GroupToOpen(
              group: group, release: first.id, project: service.project, problem: problem))
        }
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
    let last = try rows.last.map {
      GroupPlace(seenDay: try $0["seen_day"], group: try $0.raw("id"))
    }
    return (last, shares, suspects, toOpen)
  }

  /// Whether the release met the group after the problem was marked, by the counts of the hours: whoever marked it had seen what a live
  /// release met before. What one that was live met in the rest of the mark's hour opened the problem as it was counted; of one that was not live
  /// that hour is asked too, as nobody was told of it.
  private func met(
    _ group: GroupID, in release: LiveRelease, afterTheMarkOf problem: StoredProblem,
    _ counted: CountedIn
  ) throws -> Bool {
    guard case .fixed(let fix) = problem.mark else { return false }
    var since = counted
    since.releases = [release.id]
    since.from = max(counted.from, release.liveAt <= fix.at ? fix.at.hour + 1 : fix.at.hour)
    return try !events(of: group, in: since).isEmpty
  }
}

/// Which runs of a name a rise is made of.
private enum RunsAsked {
  case ended(RunOutcome, word: String)
  /// Those that ended `ok` and took longer than those of the bucket of `durationBuckets`.
  case slower(than: Int)
}

/// What of a side of a rise has an even share of the rows that are read.
private struct PartOfAnEnd {
  var end: Int64
  var release: ReleaseID
  /// Nil where the runs are not asked for by how long they took.
  var bucket: Int?
  /// By the counts.
  var runs: Int
}

/// A run's row, as it is asked whose it is and what ran inside it.
private struct RowOfAnEnd {
  /// The place of its duration's bucket, where it is asked for as one that took long.
  var bucket: Int?
  /// How many runs of its bucket there are for each row of it that was read. A row of an end that is asked for whatever it took stands for one, so
  /// that each release says as much of the callers as another.
  var standsFor = 1.0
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

/// What the rows say of a rise over a share that stands, with each caller counted once a day.
enum RiseByCaller: Equatable {
  case rose(since: Share, chance: Double)
  case didNotRise
  /// A side has runs and no row of any, so that nothing says how many callers they are of.
  case notKnown

  init(since: Share, chance: Double?) {
    self = chance.map { .rose(since: since, chance: $0) } ?? .didNotRise
  }
}

/// Each caller of a day once, by the first of their rows that are there, and for how many runs that one stands, which is what each of these rows
/// does in the middle: by the first, as a caller who met a fault tries again in an outage after it. A run that says no caller is one of its own.
private func callersOfADay(_ rows: [RowOfAnEnd]) -> [(first: RowOfAnEnd, runs: Double)] {
  // in the order of the rows, as a sum of fractions says the same again in one order alone
  var days: [(first: RowOfAnEnd, rows: Double, runs: Double)] = []
  // lookup: the place in `days` of a caller's day
  var places: [CallerOfADay: Int] = [:]
  for row in rows {
    let day = row.caller.map { CallerOfADay(caller: $0, day: row.at.day) }
    guard let day, let place = places[day] else {
      if let day { places[day] = days.count }
      days.append((row, 1, row.standsFor))
      continue
    }
    if row.at < days[place].first.at { days[place].first = row }
    days[place].rows += 1
    days[place].runs += row.standsFor
  }
  return days.map { ($0.first, $0.runs / $0.rows) }
}

/// The rows of a rise since its release, of those that were read (`rowsOfAnEnd`), that are asked what tells of them and what ran inside them: each
/// caller of a day once, as the share counts them. Where these are more than `runsLookedInto`, that many of them, spread from the first to the last evenly
/// over the runs that they stand for, as the newest alone would say of the whole rise what its last hour was of.
private func spreadOverARise(_ rows: [RowOfAnEnd]) -> [RowOfAnEnd] {
  let callers = callersOfADay(rows).sorted { $0.first.at < $1.first.at }
  guard callers.count > runsLookedInto else { return callers.map(\.first) }
  let runs = callers.reduce(0) { $0 + $1.runs }
  var (place, passed) = (0, callers[0].runs)
  return (0..<runsLookedInto).map { number in
    let wanted = runs * Double(number) / Double(runsLookedInto - 1)
    while passed <= wanted, place < callers.count - 1 {
      place += 1
      passed += callers[place].runs
    }
    return callers[place].first
  }
}

/// The share with each caller counted once a day, by the rows that are there of its runs: who tries again and again would else say
/// of one person what is said of many. Each row counts for the runs that it stands for (`callersOfADay`), so that a bucket of which few were read
/// weighs what its runs do. Nil where there are runs and no row of any, as of `ok` ones of a day that stored problems alone, or of any of one that stored counts alone: nothing says whose
/// they were.
private func onceACaller(_ share: Share, _ rows: [RowOfAnEnd]) -> Share? {
  guard !rows.isEmpty else { return share.count == 0 ? share : nil }
  let once = callersOfADay(rows).reduce(0) { $0 + $1.runs }
  let part = once / rows.reduce(0) { $0 + $1.standsFor }
  return Share(
    max(min(share.count, 1), Int(holding: (Double(share.count) * part).rounded())), of: share.of)
}

/// The runs longer than those of the bucket, with each caller counted once a day. Nil where some were longer and no row of them is there.
private func onceACaller(
  _ durations: RunDurations, longerThan place: Int, _ rows: [RowOfAnEnd]
) -> Share? {
  onceACaller(durations.longer(than: place), rows.filter { $0.bucket.map { $0 > place } ?? false })
}

// lookup: as of its use
extension [ReleaseID: RunDurations] {
  /// Of the releases that `isAmong`, together.
  func sum(_ isAmong: (ReleaseID) -> Bool) -> RunDurations {
    reduce(into: RunDurations()) { if isAmong($1.key) { $0 += $1.value } }
  }
}

/// The rise with each caller counted once a day, or by the runs of both sides where no row says whose those of one were, so that like is held
/// against like. Nil where it is none any more.
private func ofCallers(_ found: Risen, _ rows: [RowOfAnEnd]) -> Risen? {
  var (since, before) = (found.since, found.before)
  if let callersSince = onceACaller(
    since, rows.filter { $0.release.rawValue >= found.release.rawValue }),
    let callersBefore = onceACaller(
      before, rows.filter { $0.release.rawValue < found.release.rawValue })
  {
    (since, before) = (callersSince, callersBefore)
  }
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
