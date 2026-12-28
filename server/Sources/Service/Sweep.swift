import Blobs
public import Domain
public import Store

/// What a sweep deleted and how long it took.
public struct Sweep: Sendable {
  public var rows = Swept()
  /// The transactions that deleted `rows`.
  public var pages = 0
  /// Days' directories of bodies.
  public var days = 0
  public var duration = Duration.zero
  /// The longest it went without a word to its caller: a page, with its wait for the writer, a day's directory, or what came
  /// after the last of them.
  public var longestStep = Duration.zero
}

extension Service {
  /// Once a day: deletes what is past its keeping, the rows `rowsAPage` at a time before their days' files, so what a stop leaves is
  /// the next sweep's. `did` is told once what it came to, however it ends, so what was deleted before a throw is said all the
  /// same; `wentOn` is called after each step, so the caller can tell a long sweep from a stuck one.
  public func sweep(now: Timestamp, did: (Sweep) -> Void, wentOn: () -> Void) async throws {
    let before = startOfKeptDays(now: now)
    let clock = ContinuousClock()
    let began = clock.now
    var stepBegan = began
    var sweep = Sweep()
    func stepped() {
      let ended = clock.now
      sweep.longestStep = max(sweep.longestStep, ended - stepBegan)
      stepBegan = ended
      wentOn()
    }
    // told however the sweep ends, with what it came to, once a transaction of it was committed
    var isBegun = false
    defer {
      if isBegun {
        sweep.longestStep = max(sweep.longestStep, clock.now - stepBegan)
        sweep.duration = clock.now - began
        did(sweep)
      }
    }
    let keeping = Keeping(at: now)
    func took(_ page: Swept, hasWritten: Bool = true) {
      sweep.rows += page
      if hasWritten { sweep.pages += 1 }
      stepped()
    }
    // the runs go before the releases that they are of, and the hours of a group before the group
    var place = SweepPlace.start
    while true {
      let page = try await store.write { [place] tx in
        try tx.sweepRunsPage(keeping, from: place, rows: rowsAPage)
      }
      isBegun = true
      guard let page else { break }
      place = page.next
      // a page of the walk over the ends may find nothing to take
      took(page.swept, hasWritten: page.swept != Swept())
    }
    while true {
      let page = try await store.write { tx in
        try tx.sweepReportsPage(before: before, rows: rowsAPage)
      }
      guard let page else { break }
      took(page)
    }
    try deleteDaysOfBodies(before: before.day) {
      sweep.days += 1
      stepped()
    }
  }

  /// Deletes the days' directories of bodies before `day`, and calls `deleted` after each. It ends with the loss of the database at
  /// the first file after it was found, by whichever call: the last backup goes back then, whose rows may name the bodies.
  func deleteDaysOfBodies(before day: Int64, deleted: () -> Void) throws {
    try blobs.deleteDays(
      before: day, askingBeforeEach: { if let lost = store.lost { throw lost } }, deleted: deleted)
  }
}

/// The start of the day `keptDays` ago, before which nothing is kept but what `Keeping` and a release or a group in use keep,
/// so a day's bodies go as one directory.
func startOfKeptDays(now: Timestamp) -> Timestamp {
  Timestamp(rawValue: (now.day - Int64(keptDays)) * 86_400_000_000)
}
