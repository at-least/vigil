/// The most rows that a project's apps store in a day (UTC), and as many its servers: past it what comes is counted and nothing of
/// it stored (`DayRoom`), as the disk is every project's. An app's key, which is in every copy of the app, is to take none of
/// what the servers' rows need, so each has a day of its own. A row is a run, a report or the launch of a batch that sent
/// reports. The id of a batch is none of these: it is stored past the bound too, as a batch sent again would else be counted
/// twice, and so are the counts, which have a bound of their own (`maxNewCountsPerDay`). The batch that reaches the bound is
/// stored whole. A guess, measured on no app.
public let rowsPerSenderDay = 500_000

/// The most bytes that a project's apps store in a day, and as many its servers. The bytes of a row are those of the texts that
/// its sender wrote, as they are stored: a run's names, words and lines, a batch's launch, what was read of a report, and the
/// report's body as long as it is kept. Its ids, its numbers and the indexes' entries are not among them, so the database
/// grows by more. A project's apps and its servers have a day each, and a day is kept `keptDays`, so that many days, each
/// full for both, are 30 GiB (32 GB) of these bytes, and more of the database.
public let bytesPerSenderDay = 1 << 29

/// The share of either bound that is for everything: once it is used only problems are stored, with the lines that come with
/// them (`DayRoom.problemsAlone`). So a quarter is set aside for them, which a loop's runs that ended ok cannot take: 125,000
/// rows and 128 MiB, some 1,250 bodies of 100 KB at once, as the worker gives back those of what is no error. More would cost
/// a day that is only a little too full its sound runs. A guess, measured on no app.
public let shareForEverything = 0.75

/// The most groups that a project's apps, or its servers, make in a day (UTC). A group is made by what is counted, on a full
/// day too, and is kept as long as its counts by the hour, and an app has a few new ones a day, while a stranger with its key
/// could make a hundred with every batch. An error whose group would be one more is counted in none. A guess, measured on no
/// app.
public let maxNewGroupsPerDay = 1_000

/// What a day still stores of what a project's apps, or its servers, send. All of it is counted whatever this is.
public enum DayRoom: String, Equatable, Sendable, Codable {
  case everything
  /// Reports and the runs that did not end ok, with the lines that come with them.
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

/// What a project's apps, or its servers, stored in a day, and since when the day has not stored everything. A bound that was
/// reached stays so until the day is over.
public struct SenderDay: Equatable, Sendable {
  /// Days since the epoch, UTC: of arrival, as the bound is one of the disk.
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

  public var room: DayRoom {
    if countsAloneSince != nil { return .countsAlone }
    return problemsAloneSince != nil ? .problemsAlone : .everything
  }

  /// Adds what a batch stored at `now`, and answers what the day stores from then on for each bound that it reached.
  public mutating func add(rows: Int, bytes: Int, at now: Timestamp) -> [DayRoom] {
    self.rows += rows
    self.bytes += bytes
    let used = max(
      Double(self.rows) / Double(rowsPerSenderDay), Double(self.bytes) / Double(bytesPerSenderDay))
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
