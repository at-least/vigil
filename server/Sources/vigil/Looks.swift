import Domain
import Journal
import Service
import Store

/// When `runPasses` makes the looks: the first of a minute at once, as vigil starts, and before the start's sweep, as what comes before
/// it is the time in which vigil could not hear a server.
struct LookTimes {
  private var nextMinute: Timestamp
  private var isTheFirst = true

  init(at now: Timestamp) { nextMinute = now }

  /// Makes the looks that are due. One that the database stopped is made again a minute on, from where it ended.
  mutating func look(_ service: Service, wentOn: @escaping () -> Void) async {
    let now = now()
    guard now >= nextMinute else { return }
    nextMinute = now.adding(60_000_000)
    let isDone = await said(.minute) {
      try await service.lookEachMinute(now: now, isTheFirst: isTheFirst, wentOn: wentOn)
    }
    guard isDone else { return }
    isTheFirst = false
    do {
      guard try await service.isTheHoursLookDue(at: now) else { return }
    } catch {
      journalTheStop(of: .hour, by: error)
      return
    }
    _ = await said(.hour) {
      try await service.lookEachHour(now: now, wentOn: wentOn)
    }
  }
}

/// Journals what a look came to, and answers whether it ended; it says that it began where it runs long.
private func said(
  _ which: LookLine.Message, _ look: () async throws -> Look
) async -> Bool {
  let startedAt = now()
  do {
    let look = try await saying(
      after: .seconds(30),
      { journal(LookRunningLong(look: which.look, startedAtMs: startedAt.milliseconds)) }
    ) { () async -> Result<Look, any Error> in
      do { return .success(try await look()) } catch { return .failure(error) }
    }.get()
    journalWhatItWrote(look)
    // a minute in which no flow ran has nothing to say
    if which == .hour || look.asked > 0 || !look.problems.isEmpty { journal(LookLine(which, look)) }
    return true
  } catch let stopped as StoppedLook {
    // of a lost database, what the look wrote is lost with it
    if !(stopped.error is DatabaseLost) { journalWhatItWrote(stopped.came) }
    journalTheStop(of: which, by: stopped.error)
    return false
  } catch {
    journalTheStop(of: which, by: error)
    return false
  }
}

/// Says by what a look was stopped, but where vigil ends: at a stop no look follows, and a lost database is said by the end's own line.
private func journalTheStop(of look: LookLine.Message, by error: any Error) {
  guard !(error is DatabaseLost), !(error is CancellationError) else { return }
  journal(LookStopped(look: look.look, error: String(describing: error)))
}

/// A line for each change that stands in the database, of a look that was stopped too: no later look tells of it again.
private func journalWhatItWrote(_ look: Look) {
  for absence in look.absences { journal(NotHeard(absence)) }
  for news in look.problems { journal(ProblemLine(news)) }
}

/// What a look asked, what it found and how long it took.
struct LookLine: JournalEvent {
  enum Message: String, Encodable {
    case minute = "look: minute"
    case hour = "look: hour"

    /// What a line of another message names the look by.
    var look: String {
      switch self {
      case .minute: "minute"
      case .hour: "hour"
      }
    }
  }
  var level: JournalLevel { .info }
  var msg: Message
  /// The runs of flows that the minute's looked at; the shares, awaited runs and marked problems that the hour's asked of.
  var asked: Int
  /// The suspects that the hour's found past those it holds of a service, and did not judge, where there were any.
  var suspectsLeftOut: Int?
  /// The changes of problems, each of which has a line of its own.
  var changes: Int
  /// Its write transactions, and the longest with its wait for the writer.
  var transactions: Int
  var longestTransactionMs: Int64
  var durationMs: Int64

  enum CodingKeys: String, CodingKey {
    case msg, asked, changes, transactions
    case suspectsLeftOut = "suspects_left_out"
    case longestTransactionMs = "longest_transaction_ms"
    case durationMs = "duration_ms"
  }

  init(_ msg: Message, _ look: Look) {
    self.msg = msg
    asked = look.asked
    if look.suspectsLeftOut > 0 { suspectsLeftOut = look.suspectsLeftOut }
    changes = look.problems.count
    transactions = look.transactions
    longestTransactionMs = milliseconds(look.longestTransaction)
    durationMs = milliseconds(look.duration)
  }
}

/// A time in which vigil was down or its door refused a server's call: no silence counts in it, of `project` alone or, with none, of any.
struct NotHeard: JournalEvent {
  var level: JournalLevel { .notice }
  var msg = "look: servers not heard"
  var project: String?
  var fromMs: Int64
  var toMs: Int64

  enum CodingKeys: String, CodingKey {
    case msg, project
    case fromMs = "from_ms"
    case toMs = "to_ms"
  }

  init(_ absence: ServersNotHeard) {
    project = absence.project
    fromMs = absence.time.from.milliseconds
    toMs = absence.time.to.milliseconds
  }
}

struct LookRunningLong: JournalEvent {
  var level: JournalLevel { .warning }
  var msg = "look: running long"
  var look: String
  var startedAtMs: Int64

  enum CodingKeys: String, CodingKey {
    case msg, look
    case startedAtMs = "started_at_ms"
  }
}

/// The database failed: the look is made again within a minute.
struct LookStopped: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "look: stopped"
  var look: String
  var error: String
}
