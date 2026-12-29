/// One of the ways a named operation ends, whose runs are counted together.
public struct RunEndID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

/// A name of a service's operations, with what its code says of it.
public struct RunNameID: RawRepresentable, Hashable, Sendable, Codable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
}

/// What a named operation is: a server says one of the first three, and an app's are `app`.
public enum RunKind: String, Equatable, Sendable, Codable, CaseIterable {
  /// Answered by the server's framework.
  case request
  /// A piece of a user's business, or a job. A name that was once said to be one stays one.
  case flow
  /// Any other span that a server's process began.
  case work
  case app
}

/// How a run ended.
public enum RunOutcome: String, Equatable, Sendable, Codable, CaseIterable {
  /// Who asked got what they asked for.
  case ok
  /// A rule said no.
  case refused
  /// We, or a service we need, could not.
  case failed
}

/// The most operation names a service has, in the order in which they came: a run of another is counted under `otherRuns`, as a
/// name that holds an id or a path would grow the tables with the traffic. Production has as many, and what debug builds alone ran
/// as many beside them, so that nobody who tries something out takes production's places. A guess, measured on no app.
public let maxRunNames = 200

/// The most parts that a name has, and the most words, each by itself: both are an enum's cases in its code. A run past either
/// is counted under `otherRuns` in its place. So production makes 3,213 ends of a name at the most, by three outcomes; debug
/// builds have as many parts and words to themselves, as of the names. Guesses, measured on no app.
public let maxPartsPerName = 20
public let maxWordsPerName = 50

/// The name, the part and the word of what is past its bound. No enum's case is written so.
public let otherRuns = "(other)"

/// The word with which the servers' SDK ends a run that was cancelled: its server stopped, or its caller left.
public let cancelledWord = "cancelled"

/// What a batch brought that was past a bound and is counted under `otherRuns` in its place: how many names, parts of a name and
/// words of one, each once, and the first of them.
public struct PastTheBounds: Equatable, Sendable {
  public var names = 0
  public var parts = 0
  public var words = 0
  public var first: String?

  public init() {}
}

/// The longest run that is kept, as long as the oldest record that is: no clock says more of one that is counted.
public let maxRunMicroseconds = oldestRecordTaken

/// The most calls of a run that its row names, those that took most.
public let maxCallsNamed = 3

/// How long before its batch's arrival a thing may have happened, in microseconds, by its sender's corrected clock: 7 days. One
/// from before that is left out, as nobody would know any more whether its batch was counted once before.
public let oldestRecordTaken: Int64 = 7 * 86_400_000_000

/// How long the id of a batch whose records are held to `oldestRecordTaken` is kept, in days: a day more than those, so of a
/// batch sent again after its id has gone the records are too old to be counted. But for one of a time ahead of its batch's own
/// `sentAt`, which no SDK writes: that one is of the arrival, of the second one too, and counts again.
public let batchIDDays = 8

/// How long an `ok` run of what is no flow keeps its row, in days. Every other run is kept for `keptDays`, and each is counted
/// by its hour for longer.
public let soundRunDays = 7

/// How long the counts of a day are kept, in days: by the hour for `keptDays`, and then in one row. Those of a release that
/// nobody registered go with it, `keptDays` after it was last named.
public let countedDays = 365

/// The most new rows of counts by the hour that a project's apps make in a day (UTC), and as many its servers, of runs, errors
/// and launches together. An app with 30 ends in ten releases makes 7,200 a day. The key of a row is an end, a release and an
/// hour, and its sender chooses all three: by the bounds of the names and the releases alone, any copy of an app could make
/// far more of them a day than a disk has room for, on a day that stores nothing else too. No count is refused for it: what is counted in a row
/// that is there is counted there whatever the day made, and what would want a new one is as `maxNewRunCountsPerDay` and
/// `WriteTx.countEvents` say. A guess, measured on no app.
public let maxNewCountsPerDay = 50_000

/// How many of those the runs may take: the last quarter is for the errors, as `shareForEverything` is of a day's rows, which an
/// id in a word would else take from them. Past it a run that would want a new row is counted under `otherRuns`, by its
/// outcome, in its release and hour. So a day makes, past `maxNewCountsPerDay`, four rows at the most for each release and
/// hour that is named in it: three of runs, by their outcomes, and one of launches.
public let maxNewRunCountsPerDay = maxNewCountsPerDay / 4 * 3

/// The most that a row of counts holds of a time added up, in microseconds: 285 years, which JSON says to the last digit.
public let maxStoredMicroseconds: Int64 = 1 << 53

/// The runs of one end in one hour, by how long each took: of every bucket of `durationBuckets` that has any, how many, with
/// their time in the database and in calls to other services.
public struct RunDurations: Equatable, Sendable, Codable {
  /// In the order of their places. It is written as the four numbers alone, as a row has some ten of these.
  public struct Bucket: Equatable, Sendable, Codable {
    public var place: Int
    public var runs: Int
    public var databaseMicroseconds: Int64
    public var outsideMicroseconds: Int64

    public init(
      place: Int, runs: Int, databaseMicroseconds: Int64, outsideMicroseconds: Int64
    ) {
      self.place = place
      self.runs = runs
      self.databaseMicroseconds = databaseMicroseconds
      self.outsideMicroseconds = outsideMicroseconds
    }

    public init(from decoder: any Decoder) throws {
      var numbers = try decoder.unkeyedContainer()
      place = try numbers.decode(Int.self)
      runs = try numbers.decode(Int.self)
      databaseMicroseconds = try numbers.decode(Int64.self)
      outsideMicroseconds = try numbers.decode(Int64.self)
    }

    public func encode(to encoder: any Encoder) throws {
      var numbers = encoder.unkeyedContainer()
      try numbers.encode(place)
      try numbers.encode(runs)
      try numbers.encode(databaseMicroseconds)
      try numbers.encode(outsideMicroseconds)
    }

    /// Each held to the most that a row holds, so that no number of runs passes what SQLite adds up.
    mutating func add(_ other: Bucket) {
      runs = min(maxStoredCount, runs + other.runs)
      databaseMicroseconds = min(
        maxStoredMicroseconds, databaseMicroseconds + other.databaseMicroseconds)
      outsideMicroseconds = min(
        maxStoredMicroseconds, outsideMicroseconds + other.outsideMicroseconds)
    }
  }

  public private(set) var buckets: [Bucket] = []

  public init() {}

  /// Counts one run.
  public mutating func add(
    microseconds: Int64, databaseMicroseconds: Int64, outsideMicroseconds: Int64
  ) {
    add(
      Bucket(
        place: durationBucket(of: microseconds), runs: 1,
        databaseMicroseconds: databaseMicroseconds, outsideMicroseconds: outsideMicroseconds))
  }

  public static func += (sum: inout RunDurations, more: RunDurations) {
    for bucket in more.buckets { sum.add(bucket) }
  }

  private mutating func add(_ bucket: Bucket) {
    let next = buckets.firstIndex { $0.place >= bucket.place } ?? buckets.count
    if next < buckets.count, buckets[next].place == bucket.place {
      buckets[next].add(bucket)
    } else {
      buckets.insert(bucket, at: next)
    }
  }

  public var runs: Int { min(maxStoredCount, buckets.reduce(0) { $0 + $1.runs }) }
}

/// The calls of one name that a run made, to the database or to another service.
public struct CallsMade: Equatable, Sendable, Codable {
  public enum Target: String, Equatable, Sendable, Codable, CaseIterable {
    case database, outside
  }
  public var to: Target
  public var name: String
  public var count: Int
  public var microseconds: Int64

  public init(to: Target, name: String, count: Int, microseconds: Int64) {
    self.to = to
    self.name = name
    self.count = count
    self.microseconds = microseconds
  }
}

/// A line that came before a problem and stands with it: it counts nothing.
public struct LineBefore: Equatable, Sendable, Codable {
  /// By its sender's corrected clock.
  public var at: Timestamp
  public var severity: Severity
  public var message: String
  public var attributes: [Attribute]

  public init(at: Timestamp, severity: Severity, message: String, attributes: [Attribute]) {
    self.at = at
    self.severity = severity
    self.message = message
    self.attributes = attributes
  }
}

/// What the code of a server says of one of its flows, as its name keeps it.
public struct FlowRule: Equatable, Sendable, Codable {
  /// The words of a refusal that are a fault at their first time.
  public var faults: [String]
  /// How often one caller is refused within 10 minutes until it is a problem.
  public var repeatedAfter: Int
  /// How long the flow may have no `ok`; nil where silence is no problem.
  public var longestSilenceSeconds: Int64?
  public var followedBy: [FollowRule]

  public init(
    faults: [String], repeatedAfter: Int, longestSilenceSeconds: Int64?, followedBy: [FollowRule]
  ) {
    self.faults = faults
    self.repeatedAfter = repeatedAfter
    self.longestSilenceSeconds = longestSilenceSeconds
    self.followedBy = followedBy
  }
}

/// After an `ok` with this word, `flow` has an `ok` of the same subject within the time.
public struct FollowRule: Equatable, Sendable, Codable {
  public var word: String?
  public var flow: String
  public var withinSeconds: Int64

  public init(word: String?, flow: String, withinSeconds: Int64) {
    self.word = word
    self.flow = flow
    self.withinSeconds = withinSeconds
  }
}

/// How often an install may send the lines kept on its phone, in microseconds, and how many such reports a project's apps make
/// in a day (UTC): each is as large as a batch may be, and any copy of the app can send one. Guesses, measured on no app.
public let keptLinesEvery: Int64 = 600_000_000
public let maxKeptLinesPerDay = 100
