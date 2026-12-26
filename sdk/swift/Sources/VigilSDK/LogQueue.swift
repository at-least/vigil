import Foundation
import VigilWire

/// The SDK's items on disk until vigil has them, so a crash or an OS kill loses none.
///
/// The running launch's lines are appended to `current.items`, one `API.LogLine` JSON line each, and `seal` takes them
/// out: a sampled launch's into a `.batch` file, an `API.SendRecords.Input` as JSON, which never changes again; its
/// `batchID` is fixed then, so every retry is the same batch to vigil. The id of the batch the lines are sealed in is kept
/// before the first of them, in `current.batch`, and a new one is written there once they are sealed and the current files
/// emptied: what a killed launch left had been sealed where a batch of that id is in the folder.
///
/// Every launch's lines also go, as they leave `current.items`, to `ring.lines`, the last `contextLines` the device kept,
/// this launch's and the ones' before: a launch outside the sample sends them with each of its problems alone, as the
/// problem's context, which counts nothing.
///
/// A sampled launch's operations, once ended, are appended to `current.operations` and sealed with its lines. The
/// operations running are kept in `operations.running`, written again at each end: one a killed process left there is
/// recorded by the next launch as `failed("not ended")`.
///
/// The launch is kept in `current.launch`, so the lines a killed process left are sealed by the next launch under the
/// launch that wrote them.
///
/// Not Sendable: Recorder holds it in its actor.
final class LogQueue {
  static let maxLinesPerBatch = 500
  /// The lines a problem outside the sample is sent with: a guess, measured on no app.
  static let contextLines = 50
  /// The reason of an operation a killed launch never ended.
  static let notEnded = "not ended"

  /// A batch that breaks a rule of vigil's on a launch's sampling, which vigil would refuse with 400 and delete with
  /// whatever else it holds: never written.
  struct Unsendable: Error, CustomStringConvertible {
    let description: String
  }

  /// The most bytes of batches a device keeps: a guess, measured on no app. Several of a batch's limit, so that what is
  /// handed over together (two MetricKit payloads) fits and is sent.
  static let queueLimitBytes = 4 * batchLimitBytes

  struct Limits {
    /// The most bytes one batch takes: one past it is never written.
    let batch: Int
    /// The most bytes the sealed batches take together, past which `trim` deletes.
    let queue: Int

    /// What an app's queue is held to.
    static let app = Limits(batch: batchLimitBytes, queue: queueLimitBytes)
  }

  private let dir: URL
  private let limits: Limits
  /// Answers the files of a folder, in no order.
  private let list: (URL) throws -> [URL]
  /// Lines are sealed before their batch passes half its limit, leaving the launch and the envelope room to spare.
  private var maxPendingBytes: Int { limits.batch / 2 }
  private let current: URL
  private let currentLaunch: URL
  private let currentOperations: URL
  private let currentBatch: URL
  private let ring: URL
  private let running: URL
  private var out: FileHandle?
  private var launch: API.Launch?
  /// The id that the next batch of lines has, as `current.batch` keeps it.
  private var nextBatchID = LogQueue.newBatchID()
  /// The lines and operations `seal` would take.
  private(set) var pendingRecords = 0
  private var pendingBytes = 0
  /// The number of the next batch, which its name begins with: past every one in the folder at `open`, and one more at
  /// each.
  private var nextNumber: Int64 = 0
  /// The batches of the last listing that `takeOldest` has not answered yet, oldest first.
  private var listed: ArraySlice<URL> = []

  /// The queue in `dir`, which seals and refuses a batch by `limits.batch`, and which `trim`, the recorder's at every
  /// tick, holds to `limits.queue`: what is sealed between two ticks may pass that until the second. A test gives `list`
  /// to count the listings.
  init(
    dir: URL, limits: Limits = .app,
    list: @escaping (URL) throws -> [URL] = {
      try FileManager.default.contentsOfDirectory(
        at: $0, includingPropertiesForKeys: [.fileSizeKey])
    }
  ) {
    self.dir = dir
    self.limits = limits
    self.list = list
    current = dir.appendingPathComponent("current.items")
    currentLaunch = dir.appendingPathComponent("current.launch")
    currentOperations = dir.appendingPathComponent("current.operations")
    currentBatch = dir.appendingPathComponent("current.batch")
    ring = dir.appendingPathComponent("ring.lines")
    running = dir.appendingPathComponent("operations.running")
  }

  /// What `open` found of the launch before.
  struct Opened {
    /// The lines that could not be read: a partial last line (the process died writing it), or every line when the launch
    /// they were written under cannot be read; the operations running then count among them.
    var unreadable = 0
    /// The lines it left past a batch's limit, never written.
    var tooLarge = 0
    /// Whether `current.batch` held no lowercase UUID, so that what it left was sealed under a new id.
    var isBatchIDUnreadable = false
  }

  /// Opens the queue for `launch`, which every batch of this launch names. A killed launch's held problems are released
  /// as they were written, its lines sealed under it, and the operations it never ended recorded.
  func open(launch: API.Launch) throws -> Opened {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let queued = try (batches() + heldFiles()).compactMap(Self.number)
    nextNumber = (queued.max() ?? 0) + 1
    for held in try heldFiles() {
      try release(held, count: 1)
    }
    var opened = Opened()
    var before: API.Launch?
    if FileManager.default.fileExists(atPath: currentLaunch.path) {
      let left = try readLines(current)
      let leftOperations = try readOperations()
      let written = try Data(contentsOf: currentLaunch)
      if let written = try? JSONDecoder().decode(API.Launch.self, from: written) {
        before = written
        opened.unreadable = left.unreadable + leftOperations.unreadable
        let isSealed: Bool
        switch try keptBatchID() {
        case .none:
          isSealed = false
        case .unreadable:
          opened.isBatchIDUnreadable = true
          isSealed = false
        case .id(let id):
          nextBatchID = id
          isSealed = try holdsBatch(id)
        }
        if !isSealed {
          opened.tooLarge = try seal(
            lines: left.lines, operations: leftOperations.operations, under: written)
        }
      } else {
        opened.unreadable =
          left.lines.count + left.unreadable + leftOperations.operations.count
          + leftOperations.unreadable
      }
    }
    // emptied at once, as a seal does: a kill after this point finds no line or operation of the launch before to seal
    // again, and vigil keeps no line once
    try openCurrent()
    self.launch = launch
    // before this launch is kept as current: a kill between the batch and the running file's deletion records them
    // again under the same launch before, and vigil keeps the first of one span it is sent
    opened.unreadable += try recordNotEnded(
      under: Self.underTheLaunchBefore(before, running: launch))
    try json(launch).write(to: currentLaunch, options: .atomic)
    return opened
  }

  /// Appends `line` to `current.items`, sealing the records before it first when they would pass a batch's share; the
  /// encoder escapes a newline, so a newline ends each line. Answers the records that sealing found too large to keep.
  func append(_ line: API.LogLine) throws -> Int {
    let bytes = try json(line) + Data("\n".utf8)
    var tooLarge = try sealBeforePassing(bytes.count)
    // the seal opened the file anew
    guard let out else { fatalError("LogQueue.append before open") }
    try out.write(contentsOf: bytes)
    tooLarge += try counted(bytes.count)
    return tooLarge
  }

  /// Appends a sampled launch's ended operation to `current.operations`, sealed with its lines, as `append` does a
  /// line.
  func append(_ operation: API.Operation) throws -> Int {
    let bytes = try json(operation) + Data("\n".utf8)
    var tooLarge = try sealBeforePassing(bytes.count)
    try appendBytes(bytes, to: currentOperations)
    tooLarge += try counted(bytes.count)
    return tooLarge
  }

  /// As the generated client writes it (keys sorted, `/` bare), so a batch is held to its limit as the bytes `sendRecords`
  /// sends, which writes it again.
  private func json<T: Encodable>(_ value: T) throws(OneRPCMisfit) -> Data {
    try OneRPCWire.json(of: value, nameOfTheWhole: "the \(T.self)")
  }

  private func sealBeforePassing(_ bytes: Int) throws -> Int {
    pendingRecords > 0 && pendingBytes + bytes > maxPendingBytes ? try seal() : 0
  }

  private func counted(_ bytes: Int) throws -> Int {
    pendingRecords += 1
    pendingBytes += bytes
    return pendingRecords >= Self.maxLinesPerBatch ? try seal() : 0
  }

  /// Seals the pending records, and answers how many it dropped as a batch past its limit.
  func seal() throws -> Int {
    guard let launch else { fatalError("LogQueue.seal before open") }
    try out?.close()
    out = nil
    let tooLarge = try seal(
      lines: try readLines(current).lines, operations: try readOperations().operations,
      under: launch)
    try openCurrent()
    return tooLarge
  }

  /// What `current.batch` holds.
  private enum KeptBatchID {
    /// There is no such file, as an older SDK left the folder.
    case none
    /// No lowercase UUID, and vigil refuses a batch of any other id.
    case unreadable
    case id(String)
  }

  private func keptBatchID() throws -> KeptBatchID {
    guard FileManager.default.fileExists(atPath: currentBatch.path) else { return .none }
    let text = String(decoding: try Data(contentsOf: currentBatch), as: UTF8.self)
    return isLowercaseUUID(text) ? .id(text) : .unreadable
  }

  /// Whether the folder has the batch of `id`, which its name ends with.
  private func holdsBatch(_ id: String) throws -> Bool {
    try batches().contains { $0.lastPathComponent.hasSuffix("-\(id).batch") }
  }

  private static func newBatchID() -> String { UUID().uuidString.lowercased() }

  /// Takes `lines` and `operations` of `under`: every launch's lines into the ring, a sampled launch's into a batch
  /// of `nextBatchID` with its operations. Answers the records of a batch past its limit, never written.
  private func seal(lines: [API.LogLine], operations: [API.Operation], under: API.Launch) throws
    -> Int
  {
    // the ring first: a kill past it repeats the lines in the ring alone, which count nothing, where one between the batch
    // and the ring would leave them out of it, as the next launch finds them sealed
    try roll(lines)
    guard under.sampled, !lines.isEmpty || !operations.isEmpty else { return 0 }
    let written = try write(
      logs: lines, operations: operations, under: under, id: nextBatchID)
    return written == nil ? lines.count + operations.count : 0
  }

  /// Keeps the last `contextLines` of the ring and `lines`, written whole.
  private func roll(_ lines: [API.LogLine]) throws {
    guard !lines.isEmpty else { return }
    let kept = (try readLines(ring).lines + lines).suffix(Self.contextLines)
    var body = Data()
    for line in kept {
      body += try json(line) + Data("\n".utf8)
    }
    try body.write(to: ring, options: .atomic)
  }

  /// The lines a problem of this launch is sent with, outside the sample: the last `contextLines` the device kept, the
  /// ring's and then this launch's not yet in it. A sampled launch sends every line of itself, and a problem with none.
  private func context() throws -> [API.LogLine] {
    guard launch?.sampled == false else { return [] }
    return Array((try readLines(ring).lines + readLines(current).lines).suffix(Self.contextLines))
  }

  /// Seals the launch's first batch, `launchStart` true and nothing else, which vigil counts a session by: a sampled
  /// launch's alone.
  func sealStart() throws {
    guard let launch else { fatalError("LogQueue.sealStart before open") }
    // a launch and no item is far from a batch's limit
    _ = try write(start: true, under: launch)
  }

  /// Seals a problem of the running launch (a MetricKit payload) in a batch of its own, with its context outside the
  /// sample, and answers whether it fit a batch's limit.
  func seal(_ problem: API.BatchRecord) throws -> Bool {
    try writeProblem(problem, context: try context(), under: launch, held: false) != nil
  }

  /// Writes a problem of the running launch (a logged error or an operation) in a batch of its own, as `seal` does,
  /// but held: a `.batch.held` file no send reads, which `release` makes a batch with the times its site or name came
  /// meanwhile. Its context is the lines before it, read now. Answers the file, or nil for one past a batch's
  /// limit, never written.
  func hold(_ problem: API.BatchRecord) throws -> URL? {
    try writeProblem(problem, context: try context(), under: launch, held: true)
  }

  /// Makes `held` a batch to send, its problem's `count` set to `count`: written beside, then the held file deleted.
  /// A kill between the two leaves both, and the batch written, with its count, is the one kept.
  func release(_ held: URL, count: Int) throws {
    let sealed = held.deletingPathExtension()
    if FileManager.default.fileExists(atPath: sealed.path) {
      try FileManager.default.removeItem(at: held)
      return
    }
    // one that cannot be read goes as it was written, and is refused at its send as any such file
    guard count != 1, var batch = try read(held) else {
      try FileManager.default.moveItem(at: held, to: sealed)
      return
    }
    batch.records = batch.records.map {
      switch $0 {
      case .loggedError(var logged):
        logged.count = count
        return .loggedError(logged)
      case .operation(var operation):
        operation.count = count
        return .operation(operation)
      default:
        return $0
      }
    }
    try json(batch).write(to: sealed, options: .atomic)
    try FileManager.default.removeItem(at: held)
  }

  /// Keeps `begun` in `operations.running` until `ended` writes the file again without it.
  func begin(_ begun: Begun) throws {
    try appendBytes(try json(begun) + Data("\n".utf8), to: running)
  }

  /// An operation ended: `operations.running` is written again with the ones `stillRunning` alone, so it holds no more
  /// than the operations running at once, however long the process lives.
  func ended(stillRunning: [Begun]) throws {
    guard !stillRunning.isEmpty else {
      try removeIfPresent(running)
      return
    }
    var body = Data()
    for begun in stillRunning {
      body += try json(begun) + Data("\n".utf8)
    }
    try body.write(to: running, options: .atomic)
  }

  /// The launch a record of the launch before (an operation it never ended) is sent under: that launch's own, so it
  /// weighs as the launch it ended, which counted its session or not, and goes with that launch's lines; but a sampled
  /// one only at the rate the running launch samples by, which vigil still holds, as a rate it replaced two days
  /// before is refused with the record. Else, and with no launch before, under the running launch.
  static func underTheLaunchBefore(_ before: API.Launch?, running: API.Launch) -> API.Launch {
    guard let before else { return running }
    let held = !before.sampled || (running.sampled && before.rate == running.rate)
    return held ? before : running
  }

  /// Records each operation the launch before began and never ended as `failed("not ended")`, under `under`, its
  /// duration running to the last line the device kept if that came after its start, else 0: under a sampled launch
  /// as a batch of its operations, else as problems, one a name with how many, each with the lines before it.
  /// Answers how many could not be read, which are recorded as nothing.
  private func recordNotEnded(under: API.Launch) throws -> Int {
    let (notEnded, unreadable) = try readJSONLines(running, as: Begun.self)
    let context = try readLines(ring).lines
    let lastAt = context.last.map { milliseconds($0.at) }
    let records = notEnded.map { begun in
      let toLast = lastAt.map { $0 - begun.startMs } ?? 0
      return begun.record(.failed(reason: Self.notEnded), durationMs: max(0, toLast), count: 1)
    }
    if under.sampled {
      // a batch each, as a problem's is: together they could pass a batch's limit, and a trim counts them with the reports
      for record in records {
        _ = try write(reports: [.operation(record)], under: under)
      }
    } else {
      // each name once, first as begun, with how many
      var names: [String] = []
      for record in records where !names.contains(record.name) {
        names.append(record.name)
      }
      for name in names {
        let same = records.filter { $0.name == name }
        var first = same[0]
        first.count = same.count
        let contextLines = context.suffix(Self.contextLines)
        _ = try writeProblem(
          .operation(first), context: Array(contextLines), under: under, held: false)
      }
    }
    // one left behind would send its operations as not ended at every launch after: one that cannot be deleted is a
    // disk failure, which stops the recorder
    try removeIfPresent(running)
    return unreadable
  }

  /// Forgets the operations running: the recorder stopped, and they will end unrecorded, which the next launch would
  /// send as not ended.
  func forgetRunning() throws {
    try removeIfPresent(running)
  }

  /// Writes `problem` in a batch of its own, with `context` where the launch is outside the sample; a context that
  /// would carry the batch past its limit is left out, as the problem is worth more.
  private func writeProblem(
    _ problem: API.BatchRecord, context: [API.LogLine], under: API.Launch?, held: Bool
  ) throws -> URL? {
    guard let under else { fatalError("LogQueue wrote a problem before open") }
    if !context.isEmpty {
      // the problem's place in the batch is after its context's lines
      let lines = context.map {
        var line = $0
        line.contextOf = context.count
        return line
      }
      if let written = try write(logs: lines, reports: [problem], under: under, held: held) {
        return written
      }
    }
    return try write(reports: [problem], under: under, held: held)
  }

  /// The batches waiting to be sent, oldest first.
  func batches() throws -> [URL] {
    try list(dir)
      .filter {
        // `current.batch` is no batch, but the id of the next
        $0.pathExtension == "batch" && $0.lastPathComponent != currentBatch.lastPathComponent
      }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// The oldest batch that the last listing has and this has not answered yet, for its caller to send: nil once the folder
  /// has none. A folder is listed by each `trim`, so once a tick, and here again as that listing is empty, where what was
  /// sealed since is found: listed for each batch, a queue of thousands would be read and ordered thousands of times.
  func takeOldest() throws -> URL? {
    if listed.isEmpty {
      listed = try batches()[...]
    }
    return listed.popFirst()
  }

  /// The problems written but held, which no send reads.
  private func heldFiles() throws -> [URL] {
    try list(dir).filter { $0.pathExtension == "held" }
  }

  /// The batch `file` holds, or nil for a file that holds none this SDK reads.
  func read(_ file: URL) throws -> API.SendRecords.Input? {
    let body = try Data(contentsOf: file)
    return try? JSONDecoder().decode(API.SendRecords.Input.self, from: body)
  }

  /// What a trim deleted, by kind.
  struct Dropped: Equatable {
    var lines = 0
    var payloads = 0
    var starts = 0

    var isEmpty: Bool { self == Dropped() }

    static func + (a: Dropped, b: Dropped) -> Dropped {
      Dropped(
        lines: a.lines + b.lines, payloads: a.payloads + b.payloads, starts: a.starts + b.starts)
    }
  }

  /// Deletes batches until the rest fit the queue's limit, and answers what went: log batches oldest first, so a phone
  /// that cannot reach vigil for weeks keeps its latest lines, and only then the others oldest first, as a launch's
  /// start or a crash is worth more than a line. `beingSent`, the batch of a send under way, stays, and its bytes count:
  /// vigil may have it already, and its answer alone deletes it. What stays is what `takeOldest` answers next.
  func trim(beingSent: URL?) throws -> Dropped {
    let files = try batches()
    listed = files.filter { $0 != beingSent }[...]
    var sizes: [URL: Int] = [:]
    for file in files {
      sizes[file] = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }
    var total = sizes.values.reduce(0, +)
    // as at nearly every tick: what each batch holds is read and ordered only where one has to go
    guard total > limits.queue else { return Dropped() }
    let kinds = files.map { ($0, Self.kinds(of: $0)) }
    let order =
      kinds.filter { $0.1.payloads == 0 && $0.1.starts == 0 }
      + kinds.filter { $0.1.payloads > 0 || $0.1.starts > 0 }
    var dropped = Dropped()
    var gone: Set<URL> = []
    for (file, held) in order where total > limits.queue && file != beingSent {
      total -= sizes[file] ?? 0
      dropped = dropped + held
      try FileManager.default.removeItem(at: file)
      gone.insert(file)
    }
    listed = listed.filter { !gone.contains($0) }[...]
    return dropped
  }

  /// Writes a `.batch` file under `id`, a new one but for a seal of lines, unless it would pass a batch's limit: its records are
  /// `logs` as lines, then a sampled launch's `operations`, then `reports`, its records of a report's kind (a problem
  /// operation among them).
  /// Its name holds its number, which only grows, so `batches()` is oldest first, whatever the device's clock was set to
  /// meanwhile, then the lines (an operation counted with them), payloads and starts it holds, which
  /// `trim` orders and counts by, and its id. A `held` batch is named so no send reads it until `release`. Answers the
  /// file written, or nil.
  ///
  /// What vigil refuses of a launch's sampling is refused here first, as a 400 deletes the batch and a problem with
  /// it: a sampled launch sends no line as context, and one outside the sample sends no start and no line but a
  /// problem's context.
  private func write(
    logs: [API.LogLine] = [], operations: [API.Operation] = [], reports: [API.BatchRecord] = [],
    start: Bool = false, under launch: API.Launch, held: Bool = false,
    id: String = LogQueue.newBatchID()
  ) throws -> URL? {
    guard launch.sampled || !start else {
      throw Unsendable(description: "a launch outside the sample sealed its start")
    }
    guard logs.allSatisfy({ ($0.contextOf != nil) != launch.sampled }) else {
      throw Unsendable(
        description: launch.sampled
          ? "a sampled launch sealed a line as context"
          : "a launch outside the sample sealed a line of itself")
    }
    let body = try json(
      API.SendRecords.Input(
        batchID: id, launch: launch, launchStart: start,
        records: logs.map { .line($0) } + operations.map { .operation($0) } + reports))
    // a held report's count, written 1, may grow to an Int's widest at its release, which rewrites the batch: room is
    // left for it here, so the release never carries it past the limit
    let countRoom = held ? String(Int.max).count - 1 : 0
    guard body.count + countRoom <= limits.batch else { return nil }
    let kinds = Dropped(
      lines: logs.count + operations.count, payloads: reports.count, starts: start ? 1 : 0)
    let name =
      "\(zeroPadded(nextNumber, to: Self.numberDigits))-"
      + "\(kinds.lines)-\(kinds.payloads)-\(kinds.starts)-\(id).batch"
      + (held ? ".held" : "")
    nextNumber += 1
    let file = dir.appendingPathComponent(name)
    try body.write(to: file, options: .atomic)
    return file
  }

  /// What a batch's name says it holds; a name this queue did not write (an older SDK's) holds nothing it can count.
  private static func kinds(of batch: URL) -> Dropped {
    let parts = batch.deletingPathExtension().lastPathComponent.split(separator: "-")
    // the number, the three kinds' counts and the UUID's five parts
    guard parts.count == 9, let lines = Int(parts[1]), let payloads = Int(parts[2]),
      let starts = Int(parts[3])
    else { return Dropped() }
    return Dropped(lines: lines, payloads: payloads, starts: starts)
  }

  /// The digits of a batch's number in its name.
  private static let numberDigits = 13

  /// The number that a batch's name begins with, or nil for a name with none of `numberDigits`.
  private static func number(of batch: URL) -> Int64? {
    let digits = batch.lastPathComponent.prefix { $0 != "-" }
    return digits.count == numberDigits ? Int64(digits) : nil
  }

  /// The lines in `file`, one JSON line each, and how many could not be read. A file that is absent holds none:
  /// `current.items` is when a launch ended between writing `current.launch` and creating it.
  private func readLines(_ file: URL) throws -> (lines: [API.LogLine], unreadable: Int) {
    let read = try readJSONLines(file, as: API.LogLine.self)
    return (read.values, read.unreadable)
  }

  /// The operations in `current.operations`, and how many could not be read.
  private func readOperations() throws -> (operations: [API.Operation], unreadable: Int) {
    let read = try readJSONLines(currentOperations, as: API.Operation.self)
    return (read.values, read.unreadable)
  }

  private func readJSONLines<T: Decodable>(_ file: URL, as type: T.Type) throws -> (
    values: [T], unreadable: Int
  ) {
    guard FileManager.default.fileExists(atPath: file.path) else { return ([], 0) }
    let written = try Data(contentsOf: file).split(
      separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
    var values: [T] = []
    // what follows the last newline is empty after a whole line
    var unreadable = written.last?.isEmpty == false ? 1 : 0
    for bytes in written.dropLast() {
      if let value = try? JSONDecoder().decode(T.self, from: Data(bytes)) {
        values.append(value)
      } else {
        unreadable += 1
      }
    }
    return (values, unreadable)
  }

  private func appendBytes(_ bytes: Data, to file: URL) throws {
    guard FileManager.default.fileExists(atPath: file.path) else {
      try bytes.write(to: file)
      return
    }
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: bytes)
  }

  private func removeIfPresent(_ file: URL) throws {
    if FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
  }

  /// Empties the current files and then keeps the next batch's id, in this order: a kill before the id is written leaves
  /// the sealed batch's beside what is left of its records, and nothing is appended until it is.
  private func openCurrent() throws {
    try out?.close()
    try removeIfPresent(currentOperations)
    try Data().write(to: current)
    out = try FileHandle(forWritingTo: current)
    nextBatchID = Self.newBatchID()
    try Data(nextBatchID.utf8).write(to: currentBatch, options: .atomic)
    pendingRecords = 0
    pendingBytes = 0
  }
}

/// `value` in `radix`, led by zeros to `width` digits, so texts of one width sort as their numbers do.
func zeroPadded(_ value: some BinaryInteger, to width: Int, radix: Int = 10) -> String {
  let digits = String(value, radix: radix)
  return String(repeating: "0", count: max(0, width - digits.count)) + digits
}

/// The bytes of a UUID's text.
let uuidBytes = 36

/// Whether `text` is an id as vigil takes one, an install's or a batch's.
func isLowercaseUUID(_ text: String) -> Bool {
  UUID(uuidString: text)?.uuidString.lowercased() == text
}
