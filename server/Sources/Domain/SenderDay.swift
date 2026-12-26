/// The most rows that a project's apps store in a day (UTC), and as many its servers: half each of what a project's day has by
/// today's methods (`rowsPerProjectDay`), as an app's key, which is in every copy of the app, is to take none of what the
/// servers' rows need. While today's methods stand beside the timed ones a project has that day too, so it can take twice the
/// disk that it could; once they are gone, its rows and bytes are bounded as before, and the counts by the hour come on top
/// (`maxNewCountsPerDay`). A row is a run, a report or the launch of a batch that sent reports. What
/// comes past the bound is counted and nothing of it stored (`DayRoom`); the batch that reaches it is stored whole.
public let rowsPerSenderDay = rowsPerProjectDay / 2

/// The most bytes that a project's apps store in a day, and as many its servers, as `bytesPerProjectDay` counts them.
public let bytesPerSenderDay = bytesPerProjectDay / 2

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
