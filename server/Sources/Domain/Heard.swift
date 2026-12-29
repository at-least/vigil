/// A time in which vigil could not hear a server: it was down, or its door refused one.
public struct Absence: Equatable, Sendable {
  public var from: Timestamp
  public var to: Timestamp

  public init(from: Timestamp, to: Timestamp) {
    self.from = from
    self.to = to
  }
}

/// A time in which vigil could not hear the servers of one project, whose call its door refused, or those of every project (`project` is
/// nil): it was down, or its door failed before it knew whose call it was.
public struct ServersNotHeard: Equatable, Sendable {
  /// The project's slug.
  public var project: String?
  public var time: Absence

  public init(project: String?, time: Absence) {
    self.project = project
    self.time = time
  }
}

/// How long after vigil is back a server's SDK may still wait before it sends again, in microseconds: the most of its backoff.
public let longestBackoff: Int64 = 60_000_000

/// How long a process has sent nothing until it is silent, in microseconds: three times the sign of life that its SDK sends, so
/// that one or two that are lost say nothing. One that started within it on the same host came in its place.
public let silentAfter: Int64 = 900_000_000

/// For how long from its first moment a server's silence tells of what the apps failed by, in microseconds, where it does not end before. A guess,
/// measured on no app: that whoever is told of a silence sees to it within a day, so that what an app fails by later is a thing of its own.
public let silenceTellsFor: Int64 = 86_400_000_000

/// How long a process has sent nothing until one that started in its place says that it was killed, in microseconds: the time of a
/// sign of life, as a live one sends in it, and the minute that a batch may take.
public let killedAfter: Int64 = 360_000_000

/// How much before the last sign of a process the one in its place may have started, in microseconds: a deploy may start the next
/// one first, and a last batch takes its way.
public let startsBefore: Int64 = 60_000_000

/// How long the minute's look waits for the error of a run that ended `failed`, in microseconds: a process sends every few
/// seconds, and its error may be in the next batch.
public let waitForAnError: Int64 = 60_000_000

/// How long after the time in which a flow had to follow another its run may still be on its way, in microseconds: the backoff of an SDK
/// that was refused once, and the minute's look that takes the first of the two.
public let waitForAFollower: Int64 = 180_000_000

/// Within what time a caller is refused again and again, in microseconds.
public let repeatedWithin: Int64 = 600_000_000

/// Until when no look was made for vigil to have been away, in microseconds: one is made each minute, and a long sweep or an hour's look
/// may hold the next one back.
public let awayAfter: Int64 = 300_000_000

/// What of the time vigil heard: all but its absences, each with the time in which an SDK may still wait after it.
public struct Heard: Equatable, Sendable {
  /// In order, those that touch as one, so that a door that refuses a call each minute leaves one, however long it does.
  fileprivate var absences: [Absence] = []

  public init() {}

  public init(but absences: [Absence]) {
    self.init()
    for absence in absences.sorted(by: { $0.to < $1.to }) { leaveOut(absence) }
  }

  /// Takes the next absence, which ends no earlier than the one before it. One of a moment alone, as a refusal is, counts by what an SDK
  /// may wait after it.
  public mutating func leaveOut(_ absence: Absence) {
    var span = Absence(from: absence.from, to: absence.to.adding(longestBackoff))
    while let last = absences.last, span.from <= last.to {
      guard last.to <= span.to else {
        fatalError("an absence that ends at \(absence.to) came after one that ended later")
      }
      span.from = min(span.from, last.from)
      absences.removeLast()
    }
    absences.append(span)
  }

  public func length(from: Timestamp, to: Timestamp) -> Int64 {
    var time = TimeHeard(self)
    time.add(from: from, to: to)
    return time.length
  }

  /// Whether vigil heard the whole of the time.
  public func isWhole(from: Timestamp, to: Timestamp) -> Bool {
    !absences.contains { $0.from <= to && $0.to >= from }
  }
}

/// How long of many spans vigil heard, each moment once however many of them it is in. It is given them one by one, the one that ends last
/// first, and holds none of them but the one that it is in.
public struct TimeHeard: Sendable {
  /// Those that a later span may still touch, in order.
  private var absences: [Absence]
  /// What the spans that touch each other came to so far.
  private var span: Absence?
  private var ofTheSpansBefore: Int64 = 0

  public init(_ heard: Heard) {
    absences = heard.absences
  }

  /// Takes the next span, which ends no later than the one before it; one that ends before it starts is none.
  public mutating func add(from: Timestamp, to: Timestamp) {
    guard from < to else { return }
    guard let open = span else {
      span = Absence(from: from, to: to)
      return
    }
    guard to <= open.to else {
      fatalError("a span that ends at \(to) came after one that ends at \(open.to)")
    }
    if to >= open.from {
      span = Absence(from: min(from, open.from), to: open.to)
    } else {
      ofTheSpansBefore += heard(of: open)
      span = Absence(from: from, to: to)
    }
  }

  /// How long of what it was given vigil heard, in microseconds.
  public var length: Int64 {
    var asked = self
    return ofTheSpansBefore + (span.map { asked.heard(of: $0) } ?? 0)
  }

  /// How long of the span vigil heard. The absences that no earlier span can touch are let go.
  private mutating func heard(of span: Absence) -> Int64 {
    var length = span.to.rawValue - span.from.rawValue
    while let last = absences.last {
      length -= max(
        0,
        min(span.to.rawValue, last.to.rawValue) - max(span.from.rawValue, last.from.rawValue))
      guard last.from >= span.from else { break }
      absences.removeLast()
    }
    return length
  }
}

/// Whether the last of `times`, which are of one caller's refusals, is the one by which there are `count` within `span`: not where
/// there were as many without it, so that each time that somebody tries again and again is found once.
public func reachesACount(_ count: Int, within span: Int64, last: Timestamp, others: [Timestamp])
  -> (times: Int, from: Timestamp, to: Timestamp)?
{
  func most(_ times: [Timestamp]) -> (times: Int, from: Timestamp, to: Timestamp)? {
    let times = times.sorted()
    var first = 0
    var most: (times: Int, from: Timestamp, to: Timestamp)?
    for (place, time) in times.enumerated() {
      while times[first] < time.adding(-span) { first += 1 }
      if place - first + 1 > most?.times ?? 0 { most = (place - first + 1, times[first], time) }
    }
    return most
  }
  guard count > 0, let with = most(others + [last]), with.times >= count,
    most(others)?.times ?? 0 < count
  else { return nil }
  return with
}
