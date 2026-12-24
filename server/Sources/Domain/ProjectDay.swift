/// The most rows that a project stores in a day (UTC), its apps and its servers together: past it what comes is counted and
/// nothing of it stored (`DayRoom`), as an app's key is in every copy of the app, and the disk is every project's. A row is
/// one of a line, an operation, a report or the launch of a batch that sent reports. The id of a batch is no row of these: it is
/// stored past the bound too, as a batch sent again would else be counted twice, and so are the counts.
///
/// The batch that reaches the bound is stored whole, and so are the apps' reports of the batches that were under way as it
/// did, whose bodies were written before: `appBytesHeldOfAProject` at the most.
public let rowsPerProjectDay = 1_000_000

/// The most bytes that a project stores in a day, as `rowsPerProjectDay` is of rows. The bytes of a row are those of the texts
/// that its sender wrote, as they are stored: a line's message and attributes, an operation's name, reason and attributes, a
/// batch's launch, what was read of a report, and the report's body as long as it is kept. Its ids, its numbers and the
/// indexes' entries are not among them, so the database grows by more: by 280 to 410 bytes a row, measured once on 208,000 rows
/// each of lines whose messages were 60, 300 and 1,000 bytes long, with 60 operations beside each 200. So a day full by both
/// bounds is some 1.5 GB of disk.
public let bytesPerProjectDay = 1 << 30

/// The share of either bound that is for everything: once it is used only problems are stored, with the lines that come with
/// them (`DayRoom.problemsAlone`). So a quarter is set aside for them, which a loop's lines cannot take: 250,000 rows, as many as the
/// keep rule keeps in a day of 5,000 names or groups (`keepPerHour`), and 256 MiB, some 2,500 bodies of 100 KB at once, as the
/// worker gives back those that it does not keep. More would cost a day that is only a little too full its lines. A guess,
/// measured on no app.
public let shareForEverything = 0.75

/// The most groups that a project's apps and servers make in a day (UTC). A group is made by what is counted, on a full day too,
/// and takes 0.6 to 1.3 KB in six tables for the days it is kept, and an app has a few new ones a day, while a stranger with its key
/// could make a hundred with every batch: these are some 40 MB for each project at the most. An error whose group would be
/// one more is counted for its release in no group, as an unsymbolicated one is. A guess, measured on no app.
public let maxNewGroupsPerDay = 1_000

/// The most rows of `unsymbolicated_minutes` that a project's apps make in a day (UTC) with the files that their errors
/// lacked: one for each different list of files of a release in a minute. An app's key is enough to send errors that lack
/// made-up files, and such a row takes 265 bytes, or 15 KB where the ids and the names are as long as they may be: so these are
/// 75 MB a day at the most. An error whose row would be one more is counted in its release's one row of the minute that
/// names no file. A guess, measured on no app.
public let maxMissingListsPerDay = 5_000

/// What a project's day still stores of what comes. All of it is counted whatever this is.
public enum DayRoom: String, Equatable, Sendable, Codable {
  case everything
  /// Crashes, hangs, kills, logged errors and operations' problems, with the lines that come with them.
  case problemsAlone
  case countsAlone

  /// The one of the two that stores less.
  public static func stricter(_ a: DayRoom, _ b: DayRoom) -> DayRoom {
    if a == .countsAlone || b == .countsAlone { return .countsAlone }
    return a == .problemsAlone ? a : b
  }

  /// Whether it stores a record: a problem, or what comes with one, where `isOfAProblem` is.
  public func stores(isOfAProblem: Bool) -> Bool {
    switch self {
    case .everything: true
    case .problemsAlone: isOfAProblem
    case .countsAlone: false
    }
  }
}

/// What a project stored in a day, and since when the day has not stored everything. A bound that was reached stays so until the
/// day is over, though the worker gives back the bytes of a body.
public struct ProjectDay: Equatable, Sendable {
  /// Days since the epoch, UTC.
  public var day: Int64
  public var rows: Int
  public var bytes: Int
  public var problemsAloneSince: Timestamp?
  public var countsAloneSince: Timestamp?

  public init(
    day: Int64, rows: Int, bytes: Int, problemsAloneSince: Timestamp?, countsAloneSince: Timestamp?
  ) {
    self.day = day
    self.rows = rows
    self.bytes = bytes
    self.problemsAloneSince = problemsAloneSince
    self.countsAloneSince = countsAloneSince
  }

  /// A day of which nothing is stored yet.
  public init(day: Int64) {
    self.init(day: day, rows: 0, bytes: 0, problemsAloneSince: nil, countsAloneSince: nil)
  }

  /// How much of the bound that it is fuller of the day holds, of 1.
  public var used: Double {
    max(usedRows, usedBytes)
  }

  /// How much of its rows the day holds, of 1.
  public var usedRows: Double { Double(rows) / Double(rowsPerProjectDay) }

  /// How much of its bytes the day holds, of 1.
  public var usedBytes: Double { Double(bytes) / Double(bytesPerProjectDay) }

  public var room: DayRoom {
    if countsAloneSince != nil { return .countsAlone }
    return problemsAloneSince != nil ? .problemsAlone : .everything
  }

  /// Adds what a batch stored at `now`, and answers what the day stores from then on for each bound that it reached.
  public mutating func add(_ use: DayUse, at now: Timestamp) -> [DayRoom] {
    rows += use.rows.all
    bytes += use.bytes.all
    var reached: [DayRoom] = []
    if problemsAloneSince == nil, used >= shareForEverything {
      problemsAloneSince = now
      reached.append(.problemsAlone)
    }
    if countsAloneSince == nil, used >= 1 {
      countsAloneSince = now
      reached.append(.countsAlone)
    }
    return reached
  }
}

/// Rows or bytes that batches stored, apart by whether a lower rate would have left them out: a problem of the sample too, as
/// one from outside it is stored while the keep rule keeps it, a few of a name in a release and an hour (server/SPEC.md 6.3).
public struct Portion: Equatable, Sendable {
  /// Every one: reports with the lines beside them, a process's own lines and what came from outside the sample come
  /// whatever the rate.
  public var all: Int
  /// Those of them that came with an install or a trace in the sample, a debug build's too, but for its
  /// reports.
  public var sampled: Int

  public static let none = Portion(all: 0, sampled: 0)

  public init(all: Int, sampled: Int) {
    self.all = all
    self.sampled = sampled
  }

  mutating func add(_ amount: Int, isSampled: Bool) {
    all += amount
    sampled += isSampled ? amount : 0
  }

  static func + (a: Portion, b: Portion) -> Portion {
    Portion(all: a.all + b.all, sampled: a.sampled + b.sampled)
  }
}

/// What batches stored of a project's day.
public struct DayUse: Equatable, Sendable {
  public var rows: Portion
  public var bytes: Portion

  public static let none = DayUse(rows: .none, bytes: .none)

  public init(rows: Portion, bytes: Portion) {
    self.rows = rows
    self.bytes = bytes
  }

  /// Adds rows with their bytes, which came as they were sampled, or whatever the rate where not `isSampled`.
  public mutating func add(rows: Int, bytes: Int, isSampled: Bool) {
    self.rows.add(rows, isSampled: isSampled)
    self.bytes.add(bytes, isSampled: isSampled)
  }

  public static func + (a: DayUse, b: DayUse) -> DayUse {
    DayUse(rows: a.rows + b.rows, bytes: a.bytes + b.bytes)
  }
}

/// What a service's batches stored of a day by the rate of one service.
public struct ServiceDay: Equatable, Sendable {
  public var service: String
  /// The service whose rate sampled it.
  public var origin: String
  /// The origin's rate now, which need not be the one that sampled it.
  public var rate: SamplingRate
  public var use: DayUse

  public init(service: String, origin: String, rate: SamplingRate, use: DayUse) {
    self.service = service
    self.origin = origin
    self.rate = rate
    self.use = use
  }
}
