import Domain
import Ingest
import Journal
import Service
import Store
import Symbolicate

/// The worker: reads the reports due at each of `wakes` until `stops` ends. First it counts the reading that the vigil
/// before this one did not end, at the next of `wakes` again where the database fails, and none is read before that.
func work(_ service: Service, wakes: AsyncStream<Void>, until stops: AsyncStream<Never>) async {
  await withTaskGroup { worker in
    worker.addTask {
      for await _ in stops {}
      return false
    }
    worker.addTask { await countUnendedReading(service, wakes: wakes) }
    let hasCounted = await worker.next() ?? false
    if hasCounted {
      worker.addTask {
        await drain(service)
        for await _ in wakes {
          await drain(service)
        }
        return false
      }
      _ = await worker.next()
    }
    worker.cancelAll()
    // a mark this vigil has not counted is the one before's, for the next start to count
    guard hasCounted else { return }
    // at the signal, and not once the requests under way or the worker have ended: a request may take as long as its
    // sender likes and the worker reads a report to its end, and systemd kills a stop that takes long
    do {
      try await service.takeBackReading()
    } catch is DatabaseLost {
      // `database: lost` says it once, for this and each pass
    } catch {
      journal(ReadingNotTakenBack(error: String(describing: error)))
    }
  }
}

/// Counts the reading that the vigil before this one did not end, if any, and answers whether it did so before a stop.
private func countUnendedReading(_ service: Service, wakes: AsyncStream<Void>) async -> Bool {
  for await _ in wakes {
    do {
      if let unended = try await service.countUnendedReading() {
        journal(ReadingUnended(report: unended.report.rawValue, times: unended.times))
      }
      return true
    } catch is CancellationError {
      return false
    } catch is DatabaseLost {
      return false
    } catch {
      journal(WorkerStopped(error: String(describing: error)))
    }
  }
  return false
}

/// Symbolicates the reports due in id order until none is, or the database fails; then the report stays due for the
/// next pass: each batch with a report wakes one, and `runPasses` at each of its rounds.
func drain(_ service: Service) async {
  while !Task.isCancelled {
    let step: WorkerStep?
    do {
      step = try await service.symbolicateNext(now: now())
    } catch is CancellationError {
      return
    } catch is DatabaseLost {
      return
    } catch {
      journal(WorkerStopped(error: String(describing: error)))
      return
    }
    switch step {
    case nil:
      return
    case .symbolicated(let id, let read, let kept)?:
      journal(Symbolicated(id, read, kept: kept))
    case .unresolved(let id, let reason)?:
      journal(NotRead(report: id.rawValue, reason: reason.rawValue))
    case .deleted(let id)?:
      journal(Deleted(report: id.rawValue))
    case .failed(let id, let failed, let cause)?:
      let file =
        switch failed.file {
        case .body: "body"
        case .symbolFile(let debugID): "symbol file \(debugID.id)"
        }
      journal(
        ReadFailed(
          report: id.rawValue, file: file, attempts: failed.attempts,
          nextTryAtMs: failed.nextTryAt.milliseconds, error: cause))
    }
  }
}

/// The files a `worker: symbolicated` line lists of each kind, the rest counted: how many files a report's frames name has
/// no bound, and journald splits a line past 48 KiB, which is no JSON then. A file's words take some 1,400 bytes at the
/// most, of control characters that JSON writes in six bytes each.
let maxListedFiles = 10

struct Symbolicated: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "worker: symbolicated"
  var report: Int64
  var outcome: String
  var named: Int
  var unnamed: Int
  var unreadable: Int
  var noSymbolFile: Int
  var unreadTrace: String?
  /// The symbol files that were there and could not be read, each `<kind> <debug id>: <why>`: the first
  /// `maxListedFiles`, and how many more there are.
  var unreadableFiles: [String]?
  var moreUnreadableFiles: Int?
  /// The symbol files with mangled names past what is read of one, each
  /// `<kind> <debug id>: <how many>, first <the first's start>: <why>`, listed as those are.
  var refusedNames: [String]?
  var moreRefusedNames: Int?
  /// Those that are not stored, past what is read of an exception or `maxReadReportBytes`, nil where all are.
  var framesLeftOut: Int?
  /// The debug ids it named that are left out, nil where none is.
  var debugIDsLeftOut: Int?

  enum CodingKeys: String, CodingKey {
    case msg, report, outcome, named, unnamed, unreadable
    case noSymbolFile = "no_symbol_file"
    case unreadTrace = "unread_trace"
    case unreadableFiles = "unreadable_files"
    case moreUnreadableFiles = "more_unreadable_files"
    case refusedNames = "refused_names"
    case moreRefusedNames = "more_refused_names"
    case framesLeftOut = "frames_left_out"
    case debugIDsLeftOut = "debug_ids_left_out"
  }

  init(_ id: ReportID, _ read: SymbolicatedReport, kept: KeptReport) {
    let namings = Namings(read.resolved)
    report = id.rawValue
    outcome = read.resolved.outcome.rawValue
    named = namings.named
    unnamed = namings.unnamed
    unreadable = namings.unreadable
    noSymbolFile = namings.noSymbolFile
    unreadTrace = read.resolved.unreadTrace?.rawValue
    (unreadableFiles, moreUnreadableFiles) = listed(read.unreadableFiles) {
      "\($0.file.kind.rawValue) \($0.file.id): \($0.reason)"
    }
    (refusedNames, moreRefusedNames) = listed(read.refusedNames) {
      "\($0.file.kind.rawValue) \($0.file.id): \($0.count), first \($0.first): \($0.why)"
    }
    let notStored = kept.resolved.framesLeftOut
    framesLeftOut = notStored > 0 ? notStored : nil
    debugIDsLeftOut = kept.debugIDsLeftOut > 0 ? kept.debugIDsLeftOut : nil
  }
}

/// The first `maxListedFiles` of `files` in words, and how many more there are: each nil where there is none.
private func listed<File>(_ files: [File], _ words: (File) -> String) -> ([String]?, more: Int?) {
  (
    files.isEmpty ? nil : files.prefix(maxListedFiles).map(words),
    more: files.count > maxListedFiles ? files.count - maxListedFiles : nil
  )
}

struct NotRead: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "worker: not read"
  var report: Int64
  var reason: String
}

/// The vigil before this one ended while it read the report, and did not take the reading back: it was killed or crashed, or
/// a stop in order met a case of RUNBOOK.md's "What a stop and a kill lose". The `times`th reading of it that
/// ended so, `maxUnendedReadings` at the most.
struct ReadingUnended: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "worker: reading did not end"
  var report: Int64
  var times: Int
}

/// The database failed at a stop: where a report was being read, the next start counts that reading as one that ended
/// vigil.
struct ReadingNotTakenBack: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "worker: reading not taken back"
  var error: String
}

struct Deleted: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "worker: deleted meanwhile"
  var report: Int64
}

struct ReadFailed: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "worker: failed"
  var report: Int64
  /// "body", or "symbol file <debug id>".
  var file: String
  var attempts: Int
  var nextTryAtMs: Int64
  var error: String

  enum CodingKeys: String, CodingKey {
    case msg, report, file, attempts, error
    case nextTryAtMs = "next_try_at_ms"
  }
}

/// The database failed: the pass ends. A stop cancels a pass too, which is no failure and writes no line.
struct WorkerStopped: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "worker: stopped"
  var error: String
}

/// Sweeps what is past its keeping and journals what was deleted, whatever stopped it; false when the database or the blob directory
/// did, or serve stops. `wentOn` is called after each of its steps.
func sweep(_ service: Service, wentOn: () -> Void) async -> Bool {
  do {
    try await service.sweep(now: now(), did: { journal(SweepLine($0)) }, wentOn: wentOn)
  } catch is CancellationError {
    return false
  } catch is DatabaseLost {
    return false
  } catch {
    journal(SweepStopped(error: String(describing: error)))
    return false
  }
  return true
}

/// What the sweep deleted, and how long it took: `longestStepMs` is the longest it went without feeding the watchdog, which
/// ends a `serve` that does so past the unit's `WatchdogSec`.
struct SweepLine: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "sweep"
  var reports: Int
  var operations: Int
  var lines: Int
  var batches: Int
  /// The counts a minute, and the installs that met a group in an hour.
  var minutes: Int
  var installs: Int
  var runs: Int
  /// The rows of an hour's counts that were added to their day's, and those of a day past `countedDays`.
  var hoursFolded: Int
  var countedDays: Int
  /// Those nobody registered that no call named for the kept days, and the groups that no event was counted of for as long.
  var releases: Int
  var groups: Int
  /// The ends of runs that no run and no count by the hour is left of.
  var runEnds: Int
  /// The transactions that deleted those rows.
  var pages: Int
  /// The days' directories of bodies.
  var days: Int
  var durationMs: Int64
  var longestStepMs: Int64

  enum CodingKeys: String, CodingKey {
    case msg, reports, operations, lines, batches, minutes, installs, runs, releases, groups, pages,
      days
    case durationMs = "duration_ms"
    case longestStepMs = "longest_step_ms"
    case hoursFolded = "hours_folded"
    case countedDays = "counted_days"
    case runEnds = "run_ends"
  }

  init(_ sweep: Sweep) {
    reports = sweep.rows.reports
    operations = sweep.rows.operations
    lines = sweep.rows.lines
    batches = sweep.rows.batches
    minutes = sweep.rows.minutes
    installs = sweep.rows.installs
    runs = sweep.rows.runs
    hoursFolded = sweep.rows.hoursFolded
    countedDays = sweep.rows.countedDays
    releases = sweep.rows.releases
    groups = sweep.rows.groups
    runEnds = sweep.rows.runEnds
    pages = sweep.pages
    days = sweep.days
    durationMs = milliseconds(sweep.duration)
    longestStepMs = milliseconds(sweep.longestStep)
  }
}

func milliseconds(_ duration: Duration) -> Int64 {
  let (seconds, attoseconds) = duration.components
  return seconds * 1_000 + attoseconds / 1_000_000_000_000_000
}

/// The database or the blob directory failed: the sweep runs again within the hour.
struct SweepStopped: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "sweep: stopped"
  var error: String
}
