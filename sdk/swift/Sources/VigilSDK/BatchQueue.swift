import Foundation
import VigilWire

/// The first line of a batch's file, its records being the others, each one JSON.
struct BatchHead: Codable, Equatable {
  var batchID: String
  var launch: API.AppLaunch
  var launchStart: Bool
  /// When the first of its records was, by the device's clock.
  @TimeOnDisk var beganAtMs: Int64
}

/// A batch as its file holds it, which says nothing of when it is sent.
struct SealedBatch: Equatable {
  var head: BatchHead
  var records: [API.AppRecord]

  /// What is sent of it at `time`.
  func sent(at time: Date) -> API.SendBatch.Input {
    API.SendBatch.Input(
      batchID: head.batchID, sentAt: time, launch: head.launch, launchStart: head.launchStart,
      records: records)
  }
}

/// How much the SDK threw away, by what it was.
typealias ThrownAway = [API.DroppedKind: Int]

/// Two counts of what was thrown away as one, at the most what an Int holds: they are read from the disk, where one may be any
/// number, and a sum that overflowed would end the app's process at each launch.
func together(_ one: Int, _ other: Int) -> Int {
  let (sum, isPastTheMost) = one.addingReportingOverflow(other)
  return isPastTheMost ? .max : sum
}

/// The records on the disk until vigil has them, so a crash or an OS kill loses none.
///
/// What has ended (an operation, a logged error, a count of what was thrown away) is appended to `current.records`, whose
/// first line is its batch's head: `seal` renames the file into the queue, so that a kill leaves a record in one of the two
/// and never in both, and every try to send it is of one `batchID`. An operation begun is kept in `operations.running` until
/// it ends: one that a killed process left there is recorded by the next launch as `failed`, `not_ended`. A diagnostic of
/// MetricKit's and the lines for support are a batch of their own at once.
///
/// The launch is kept in `current.launch`, by which the next launch sends what this one left as this launch's.
///
/// `trim`, the recorder's at every tick, holds the sealed batches to `limits.queue` together: what is sealed between two
/// ticks may pass that until the second.
///
/// Not Sendable: Recorder holds it in its actor.
final class BatchQueue {
  /// The most records of a batch, what vigil keeps of errors in one: the rest it would leave out.
  static let maxRecordsPerBatch = 100

  /// What is pending is sealed once it passes this, so that a batch with its last record, an error or an operation with a
  /// whole ring before it, stays under a batch's limit.
  static let sealBytes = 1 << 20

  /// vigil's `oldestRecordTaken`, 7 days: it takes nothing older.
  static let oldestTakenMs = 7 * 24 * 60 * 60 * 1_000

  /// The word of an operation a killed launch never ended.
  static let notEnded = "not_ended"

  /// The most bytes of batches a device keeps: a guess, measured on no app. Several of a batch's limit, so that what is
  /// handed over together (two MetricKit payloads) fits and is sent.
  static let queueLimitBytes = 4 * batchLimitBytes

  struct Limits {
    /// The most bytes one batch takes as it is sent: a diagnostic past it is never written, and the other records are held
    /// under it by `sealBytes`.
    let batch: Int
    /// The most bytes the sealed batches take together, past which `trim` deletes.
    let queue: Int

    /// What an app's queue is held to.
    static let app = Limits(batch: batchLimitBytes, queue: queueLimitBytes)
  }

  private let dir: URL
  private let limits: Limits
  private let say: (String) -> Void
  /// Answers the files of a folder, in no order.
  private let list: (URL) throws -> [URL]
  private let current: URL
  private let currentLaunch: URL
  private let running: URL

  private var launch: API.AppLaunch?

  /// The records of `current.records` and its bytes, which `sealIfFull` goes by.
  private var pendingRecords = 0
  private var pendingBytes = 0

  /// When what is pending began, nil where nothing is or where it does not read.
  private var pendingBeganAtMs: Int64?

  /// How many of them count what was thrown away (`holdsCountsAlone`).
  private var pendingCounts = 0

  /// How often the site of each logged error in `current.records` came until now: `seal` writes them, as each stands there
  /// with the count 1.
  private var times: [API.SwiftSite: Int] = [:]

  /// The number of the next batch, which is its file's name: past every one in the folder at `open`, and one more at each.
  private var nextNumber: Int64 = 0

  /// The batches of the last listing that `takeOldest` has not answered yet, oldest first.
  private var listed: ArraySlice<URL> = []

  /// The queue in `dir`. A test gives `list` to count the listings.
  init(
    dir: URL, limits: Limits = .app, say: @escaping (String) -> Void,
    list: @escaping (URL) throws -> [URL] = {
      try FileManager.default.contentsOfDirectory(
        at: $0, includingPropertiesForKeys: [.fileSizeKey])
    }
  ) {
    self.dir = dir
    self.limits = limits
    self.say = say
    self.list = list
    current = dir.appendingPathComponent("current.records")
    currentLaunch = dir.appendingPathComponent("current.launch")
    running = dir.appendingPathComponent("operations.running")
  }

  /// Opens the queue for `launch`, which the batches of this launch name, and seals its first batch, the launch's start, at
  /// `now`. What the launch before left is sealed first, under that launch, the operations that it never ended among it with
  /// `previousLines`, the last that it logged; but counts that it left alone become this launch's and wait as its own do
  /// (`holdsCountsAlone`), as sealed they would push out a batch at each launch of a full queue. What of it does not read or
  /// is too old for vigil is sealed by itself, and counted as it is read to be sent. Answers how many records are lost: those
  /// that could not be read, and the operations never ended that are too old for vigil.
  func open(launch: API.AppLaunch, at now: Date, previousLines: [API.LineBefore] = []) throws -> Int
  {
    let files = try list(dir)
    // what a write that a kill cut short left beside the file it would have replaced, up to a batch's size
    for cut in files where cut.pathExtension == "tmp" { try removeIfPresent(cut) }
    nextNumber = (files.compactMap(Self.number).max() ?? 0) + 1
    self.launch = launch
    let previousLaunch =
      FileManager.default.fileExists(atPath: currentLaunch.path)
      ? readOrNil(
        API.AppLaunch.self, from: try Data(contentsOf: currentLaunch),
        nameOfTheWhole: "\(currentLaunch.lastPathComponent), the launch before") : nil
    var unreadable = try cutAtLastNewline(current) ? 1 : 0
    if FileManager.default.fileExists(atPath: current.path) {
      let left = try Data(contentsOf: current)
      // a kill as the file was begun leaves its head at the most
      let lines = left.count { $0 == newline }
      if lines < 2 {
        try FileManager.default.removeItem(at: current)
      } else {
        pendingBytes = left.count
        pendingRecords = lines - 1
        let batch = try readWhole(current, isSaid: false)
        pendingBeganAtMs = batch?.head.beganAtMs
        pendingCounts = counts(in: batch).count
      }
    }
    unreadable += try recordNotEnded(under: previousLaunch ?? launch, at: now, previousLines)
    if try !holdsCountsAlone || !writeCounts([], at: now, under: launch) { try seal() }
    // before the launch is kept as current: a kill between the two leaves its start counted
    try writeBatch(head(launch, at: now, launchStart: true), [])
    try writeAtomically(jsonLine(launch), to: currentLaunch)
    return unreadable
  }

  /// Records each operation the launch before began and never ended as `failed`, `notEnded`, its duration running to the last
  /// line that launch logged if that came after its start, else 0. Each leaves `operations.running` as its record is
  /// written, and one whose record is there already, as a kill came between the two, is recorded no second time: it leaves
  /// the file before anything is sealed, as a record is looked for in `current.records` alone, in each line that reads. What
  /// is pending is sealed before a record that it has no room for or that it would take with it (`append`). Answers how many
  /// are recorded as nothing: those that could not be read, and those begun more than `oldestTakenMs` before `now`, which
  /// vigil does not take and whose batch would be deleted for them with the others in it.
  private func recordNotEnded(
    under launch: API.AppLaunch, at now: Date, _ previousLines: [API.LineBefore]
  ) throws -> Int {
    guard FileManager.default.fileExists(atPath: running.path) else { return 0 }
    let texts = try Data(contentsOf: running).split(separator: newline)
    let left = texts.compactMap {
      readOrNil(
        Begun.self, from: Data($0), nameOfTheWhole: "a line of \(running.lastPathComponent)")
    }
    let recorded = try spansOfOperationsPending()
    let unrecorded = left.filter { !recorded.contains($0.spanID) }
    var notEnded = unrecorded.filter { !isTooOld($0.startMs, at: now) }[...]
    let tooOld = unrecorded.count - notEnded.count
    let lastAt = previousLines.last.map { milliseconds($0.at) }
    try ended(stillRunning: notEnded)
    while !notEnded.isEmpty {
      try sealIfFull()
      let begun = notEnded.removeFirst()
      try append(
        .operation(
          begun.record(
            End(outcome: .failed, word: Self.notEnded),
            durationMs: lastAt.map { $0 - begun.startMs } ?? 0, before: previousLines)),
        at: date(ofMilliseconds: begun.startMs), now: now, under: launch)
      try ended(stillRunning: notEnded)
    }
    return texts.count - left.count + tooOld
  }

  /// The spans of the operations that `current.records` holds, in each of its lines that reads: one that does not is said
  /// where the batch is read to be sent.
  private func spansOfOperationsPending() throws -> Set<String> {
    guard pendingBytes > 0 else { return [] }
    return try autoreleasepool {
      let lines = try Data(contentsOf: current).split(separator: newline).dropFirst()
      return Set(
        lines.compactMap {
          let record = readOrNil(
            API.AppRecord.self, from: Data($0), nameOfTheWhole: "a record", isSaid: false)
          return if case .operation(let operation) = record { operation.spanID } else { nil }
        })
    }
  }

  private func isTooOld(_ milliseconds: Int64, at now: Date) -> Bool {
    VigilSDK.milliseconds(now) - milliseconds > Self.oldestTakenMs
  }

  /// Forgets the operations running: the recorder stopped, and they will end unrecorded, which the next launch would send
  /// as not ended.
  func forgetRunning() throws { try removeIfPresent(running) }

  /// Keeps `begun` in `operations.running` until `ended` writes the file again without it.
  func begin(_ begun: Begun) throws { try VigilSDK.append(jsonLine(begun), to: running) }

  /// An operation ended: `operations.running` is written again with the ones `stillRunning` alone, so it holds no more
  /// than the operations running at once, however long the process lives.
  func ended(stillRunning: some Collection<Begun>) throws {
    guard !stillRunning.isEmpty else {
      try removeIfPresent(running)
      return
    }
    try writeAtomically(Data(try stillRunning.map { try jsonLine($0) }.joined()), to: running)
  }

  /// Appends `record`, which was at `time`, to what is sealed next, under the launch that runs. What is pending is sealed by
  /// itself before it where it does not read or began more than `oldestTakenMs` before `now`: such a batch is deleted unsent,
  /// and the record would be with it. Counts that waited alone are of the time of the first record that joins them: vigil
  /// takes a batch by when it began, and one that they began days ago would take the record along. A count that joins them is
  /// added to the one of its kind, so that they are never as many as `sealIfFull` seals.
  func append(_ record: API.AppRecord, at time: Date, now: Date) throws {
    try append(record, at: time, now: now, under: opened())
  }

  /// `append` under `launch`, which is the one before at `open` alone, which seals it.
  private func append(
    _ record: API.AppRecord, at time: Date, now: Date, under launch: API.AppLaunch
  ) throws {
    var count: API.Dropped?
    if case .dropped(let dropped) = record { count = dropped }
    if holdsCountsAlone {
      let isWritten = try writeCounts(count.map { [$0] } ?? [], at: time, under: launch)
      if count != nil && isWritten { return }
      if !isWritten { try seal() }
    } else if pendingBeganAtMs.map({ isTooOld($0, at: now) }) ?? true {
      // where nothing is pending, it seals nothing
      try seal()
    }
    var bytes = Data()
    if pendingBytes == 0 {
      let head = head(launch, at: time)
      bytes = try jsonLine(head)
      pendingBeganAtMs = head.beganAtMs
    }
    bytes += try jsonLine(record)
    // in one write, so that no kill leaves a head whose record is sealed under another
    try VigilSDK.append(bytes, to: current)
    pendingRecords += 1
    if count != nil { pendingCounts += 1 }
    pendingBytes += bytes.count
    if let site = Self.site(of: record) { times[site] = 1 }
  }

  /// Whether nothing is pending but counts of what was thrown away.
  var holdsCountsAlone: Bool { pendingCounts > 0 && pendingCounts == pendingRecords }

  /// Whether what is pending has room beside the batches: sealed without, it pushes one out.
  func hasRoomForPending() throws -> Bool {
    try sizes(of: batches()).values.reduce(pendingBytes, +) <= limits.queue
  }

  /// Writes what is pending, which is counts alone, anew: one for each kind, with `more` added, as of `time` and under that
  /// launch. The file is replaced whole by one rename, so a kill leaves each count in it once, the ones before or the ones
  /// after. Answers whether it did, and not where the file does not read, which is said where the batch is read to be sent.
  private func writeCounts(_ more: [API.Dropped], at time: Date, under launch: API.AppLaunch)
    throws -> Bool
  {
    guard var waited = try readWhole(current, isSaid: false) else { return false }
    // each kind where it first came, so that the same counts make the same file
    var sums: [API.Dropped] = []
    for count in counts(in: waited) + more {
      if let index = sums.firstIndex(where: { $0.what == count.what }) {
        sums[index].count = together(sums[index].count, count.count)
      } else {
        sums.append(count)
      }
    }
    for index in sums.indices { sums[index].at = time }
    waited.head.launch = launch
    waited.head.beganAtMs = milliseconds(time)
    let bytes = try text(waited.head, sums.map(API.AppRecord.dropped))
    try writeAtomically(bytes, to: current)
    pendingRecords = sums.count
    pendingCounts = sums.count
    pendingBeganAtMs = waited.head.beganAtMs
    pendingBytes = bytes.count
    return true
  }

  private func counts(in batch: SealedBatch?) -> [API.Dropped] {
    (batch?.records ?? []).compactMap {
      if case .dropped(let dropped) = $0 { dropped } else { nil }
    }
  }

  /// Counts one more time that `site` came, where its error is not sealed yet, and answers whether it was so.
  func countAgain(_ site: API.SwiftSite) -> Bool {
    guard let before = times[site] else { return false }
    times[site] = before + 1
    return true
  }

  /// Seals what is pending before a batch of it nears its limit.
  func sealIfFull() throws {
    if pendingRecords >= Self.maxRecordsPerBatch || pendingBytes >= Self.sealBytes { try seal() }
  }

  /// Makes what is pending a batch, as `seal` does, and counts alone as of `now`: ones that waited for days, the app
  /// suspended, would be deleted as too old, or left out by vigil a moment before that. Ones that do not read are sealed as
  /// they are, and counted as the batch is read to be sent.
  func sealAsOf(_ now: Date) throws {
    if holdsCountsAlone { _ = try writeCounts([], at: now, under: opened()) }
    try seal()
  }

  /// Makes what is pending a batch, each logged error with the times its site came.
  func seal() throws {
    guard pendingBytes > 0 else { return }
    if times.values.contains(where: { $0 > 1 }), let batch = try readWhole(current) {
      try writeAtomically(text(batch.head, batch.records.map(counted)), to: current)
    }
    try rename(current, to: nextFile())
    times = [:]
    pendingRecords = 0
    pendingCounts = 0
    pendingBeganAtMs = nil
    pendingBytes = 0
  }

  private func counted(_ record: API.AppRecord) -> API.AppRecord {
    guard case .loggedError(var error) = record,
      let count = Self.site(of: record).flatMap({ times[$0] })
    else { return record }
    error.count = count
    return .loggedError(error)
  }

  private static func site(of record: API.AppRecord) -> API.SwiftSite? {
    guard case .loggedError(let error) = record, case .swift(let site) = error.site else {
      return nil
    }
    return site
  }

  /// Seals `diagnostic` in a batch of its own, as a hang's call stack tree alone runs to megabytes and `trim` deletes whole
  /// batches, and answers whether it did: one past a batch's limit is never written. The lines before one that has no room
  /// for them are left out, as it is worth more.
  func seal(_ diagnostic: API.AppDiagnostic) throws -> Bool {
    let head = head(opened(), at: diagnostic.at)
    var fitting = diagnostic
    if try !fits(head, .metricKitDiagnostic(fitting)) {
      fitting.before = []
      if try !fits(head, .metricKitDiagnostic(fitting)) { return false }
    }
    try writeBatch(head, [.metricKitDiagnostic(fitting)])
    return true
  }

  /// Whether a batch of `record` alone is within a batch's limit as it is sent.
  private func fits(_ head: BatchHead, _ record: API.AppRecord) throws -> Bool {
    let sent = SealedBatch(head: head, records: [record]).sent(
      at: date(ofMilliseconds: head.beganAtMs))
    return try OneRPCWire.json(of: sent, nameOfTheWhole: "a batch").count <= limits.batch
  }

  /// Seals `lines`, what the device kept of the app's, alone in a batch, which takes the place of an earlier one that waits
  /// unsent: vigil takes one from an install in some minutes, and the newest says the most. `beingSent`, the file of a send
  /// under way, stays.
  func seal(_ lines: API.KeptLines, beingSent: URL?) throws {
    let earlier = try batches().filter {
      $0.lastPathComponent.hasSuffix(Self.linesEnd) && !isSame($0, beingSent)
    }
    try writeBatch(head(opened(), at: lines.at), [.lines(lines)], end: Self.linesEnd)
    for file in earlier { try FileManager.default.removeItem(at: file) }
    listed = listed.filter { file in !earlier.contains { isSame($0, file) } }[...]
  }

  private func opened() -> API.AppLaunch {
    guard let launch else { fatalError("BatchQueue was asked for a batch before open") }
    return launch
  }

  private func head(_ launch: API.AppLaunch, at time: Date, launchStart: Bool = false) -> BatchHead
  {
    BatchHead(
      batchID: UUID().uuidString.lowercased(), launch: launch, launchStart: launchStart,
      beganAtMs: milliseconds(time))
  }

  private func writeBatch(
    _ head: BatchHead, _ records: [API.AppRecord], end: String = BatchQueue.batchEnd
  ) throws {
    try writeAtomically(text(head, records), to: nextFile(end: end))
  }

  private func nextFile(end: String = BatchQueue.batchEnd) -> URL {
    defer { nextNumber += 1 }
    return dir.appendingPathComponent(zeroPadded(nextNumber, to: Self.numberDigits) + end)
  }

  private func text(_ head: BatchHead, _ records: [API.AppRecord]) throws -> Data {
    var text = try jsonLine(head)
    for record in records { text += try jsonLine(record) }
    return text
  }

  /// Deletes `file`, whose send failed, where it holds lines for support and newer ones wait: these say the most, and vigil
  /// would take the ones that come first.
  func giveWayToNewerLines(_ file: URL) throws {
    guard file.lastPathComponent.hasSuffix(Self.linesEnd) else { return }
    let hasNewer = try batches().contains {
      $0.lastPathComponent.hasSuffix(Self.linesEnd)
        && $0.lastPathComponent > file.lastPathComponent
    }
    if hasNewer { try FileManager.default.removeItem(at: file) }
  }

  /// The batches waiting to be sent, oldest first, by the number that is a name.
  func batches() throws -> [URL] {
    try list(dir).filter { $0.lastPathComponent.hasSuffix(Self.batchEnd) }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// The oldest batch that the last listing has and this has not answered yet, for its caller to send: nil once the folder
  /// has none. A folder is listed by each `trim`, so once a tick, and here again as that listing is empty, where what was
  /// sealed since is found: listed for each batch, a queue of thousands would be read and ordered thousands of times.
  func takeOldest() throws -> URL? {
    if listed.isEmpty { listed = try batches()[...] }
    return listed.popFirst()
  }

  /// The batch `file` holds, or nil, said, for one that is not to be sent: a file that does not read, and a batch that began
  /// more than `oldestTakenMs` before `now`.
  func read(_ file: URL, at now: Date) throws -> SealedBatch? {
    guard let batch = try readWhole(file) else { return nil }
    guard !isTooOld(batch.head.beganAtMs, at: now) else {
      say(
        "vigil deletes the batch \(file.lastPathComponent) unsent: it is of more than 7 days ago")
      return nil
    }
    return batch
  }

  /// What `file` holds, or nil where any line of it does not read, a count under 0 among them, which is said where it
  /// `isSaid`.
  private func readWhole(_ file: URL, isSaid: Bool = true) throws -> SealedBatch? {
    // what reading takes goes with this batch, and not with the last of a queue's
    try autoreleasepool {
      let lines = try Data(contentsOf: file).split(separator: newline)
      let name = file.lastPathComponent
      guard
        let head = readOrNil(
          BatchHead.self, from: lines.first.map { Data($0) } ?? Data(),
          nameOfTheWhole: "the head of \(name)", isSaid: isSaid)
      else { return nil }
      var records: [API.AppRecord] = []
      for line in lines.dropFirst() {
        guard
          let record = readOrNil(
            API.AppRecord.self, from: Data(line), nameOfTheWhole: "a record of \(name)",
            isSaid: isSaid)
        else { return nil }
        if case .dropped(let dropped) = record, dropped.count < 0 {
          if isSaid {
            say(
              "vigil could not read a record of \(name): dropped.count: expected a number of 0 or more, found one under 0"
            )
          }
          return nil
        }
        records.append(record)
      }
      return SealedBatch(head: head, records: records)
    }
  }

  /// `json`, which is `nameOfTheWhole` as this SDK or another version of it wrote it, or nil after saying, where it
  /// `isSaid`, why it does not read: it was cut, or lacks a field.
  private func readOrNil<T: Decodable>(
    _: T.Type, from json: Data, nameOfTheWhole: String, isSaid: Bool = true
  ) -> T? {
    do {
      return try OneRPCWire.read(T.self, from: json, nameOfTheWhole: nameOfTheWhole)
    } catch {
      if isSaid { say("vigil could not read \(nameOfTheWhole): \(error.inWords)") }
      return nil
    }
  }

  /// Throws the oldest batches away until the rest fit the queue's limit, and answers what went. `beingSent`, the file of a
  /// send under way, stays, and its bytes count: vigil may have the batch already, and its answer alone deletes it. What
  /// stays is what `takeOldest` answers next.
  func trim(beingSent: URL?) throws -> ThrownAway {
    let files = try batches()
    listed = files.filter { !isSame($0, beingSent) }[...]
    let sizes = try sizes(of: files)
    var total = sizes.values.reduce(0, +)
    var gone: ThrownAway = [:]
    while total > limits.queue, let oldest = listed.popFirst() {
      total -= sizes[oldest] ?? 0
      gone.merge(try throwAway(oldest), uniquingKeysWith: together)
    }
    return gone
  }

  private func sizes(of files: [URL]) throws -> [URL: Int] {
    var sizes: [URL: Int] = [:]
    for file in files {
      sizes[file] = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }
    return sizes
  }

  /// Deletes the batch `file` unsent, and answers what went with it: itself, and what the counts in it say went before, which
  /// vigil would else never be told. One that held counts alone is no batch lost, as they go on. What of it does not read is
  /// not said here: `read` said it of one that was to be sent.
  func throwAway(_ file: URL) throws -> ThrownAway {
    let batch = try readWhole(file, isSaid: false)
    let counts = counts(in: batch)
    var gone: ThrownAway = [:]
    for count in counts { gone[count.what] = together(gone[count.what] ?? 0, count.count) }
    if counts.isEmpty || counts.count != batch?.records.count {
      gone[.batches] = together(gone[.batches] ?? 0, 1)
    }
    try FileManager.default.removeItem(at: file)
    return gone
  }

  /// Whether both are one file of the folder: a listing may spell the folder's own path another way.
  private func isSame(_ file: URL, _ other: URL?) -> Bool {
    file.lastPathComponent == other?.lastPathComponent
  }

  /// What a batch's name ends with, and that of one that holds the lines for support.
  private static let batchEnd = ".batch"
  private static let linesEnd = ".lines.batch"

  /// The digits of a batch's number.
  private static let numberDigits = 13

  /// The number that the name of `file` is, or nil for one of no batch.
  private static func number(of file: URL) -> Int64? {
    guard file.lastPathComponent.hasSuffix(batchEnd) else { return nil }
    let digits = file.lastPathComponent.prefix { $0 != "." }
    return digits.count == numberDigits ? Int64(digits) : nil
  }
}

/// `value` in `radix`, led by zeros to `width` digits, so texts of one width sort as their numbers do.
func zeroPadded(_ value: some BinaryInteger, to width: Int, radix: Int = 10) -> String {
  let digits = String(value, radix: radix)
  return String(repeating: "0", count: max(0, width - digits.count)) + digits
}
