public import Domain
public import Foundation
public import Reports

// A batch of either method, SendBatch or SendServerBatch, is counted by the hour in which each thing happened, and says its
// sender's clock, by which every time in it is corrected.

/// What storing a batch writes, an app's and a server's alike, decided from the batch and the time it arrived at.
public struct PlannedBatch: Equatable, Sendable {
  public var batchID: String
  public var service: String
  public var release: ReleaseName
  /// Only `production` is counted. What a debug build sends is stored alone.
  public var counts: Bool
  /// An app's install, a server's process.
  public var instance: String
  public var sender: PlannedSender
  public var runs: [PlannedRun]
  public var reports: [PlannedReport]
  public var moreErrors: [MoreErrors]
  public var rules: [PlannedRule]
  public var leftOut: LeftOut
}

public enum PlannedSender: Equatable, Sendable {
  case app(PlannedLaunch)
  case server(PlannedProcess)

  /// The kind of key that it sends by, which its day is bounded by too.
  public var kind: IngestKeyKind {
    switch self {
    case .app: .app
    case .server: .server
    }
  }
}

/// What an app's batch says of its launch.
public struct PlannedLaunch: Equatable, Sendable {
  /// When the launch that this batch is the first of began; nil of any other batch, and where that is too long ago.
  public var began: Timestamp?
  /// What its reports are read beside.
  public var launch: ReportLaunch
  /// The launch's debug ids of the app's own, sorted.
  public var debugIDs: [DebugID]
  /// Whether the launch named an R8 map id that is none, which is left out.
  public var mapIDLeftOut: Bool
}

/// What a server's batch says of its process.
public struct PlannedProcess: Equatable, Sendable {
  public var host: String
  public var startedAt: Timestamp
  /// When it said that it ends as it was told to.
  public var stoppedAt: Timestamp?
}

/// A run of a named operation.
public struct PlannedRun: Equatable, Sendable {
  public var kind: RunKind
  public var name: String
  /// Empty where it has none, as its word is.
  public var part: String
  public var outcome: RunOutcome
  public var word: String
  /// When it began.
  public var at: Timestamp
  public var durationMicroseconds: Int64
  /// Together within the duration.
  public var databaseMicroseconds: Int64
  public var outsideMicroseconds: Int64
  /// The first `maxCallsNamed` that it sent, and how many calls of a name it made.
  public var calls: Listed<CallsMade>
  public var detail: String?
  /// `<kind>:<id>`: an app's is its install, as the device that asks its server says it.
  public var caller: String?
  public var subject: String?
  public var requestID: String?
  public var traceID: Data
  public var spanID: Data
  public var parentSpanID: Data?
  public var before: [LineBefore]
}

/// A report of a batch: an error, an exit, a diagnostic, or a phone's kept lines.
public struct PlannedReport: Equatable, Sendable {
  public enum Content: Equatable, Sendable {
    /// What a platform wrote, or kept lines: a file, whose bytes these are.
    case file(Data)
    /// An error's few texts, which its row holds.
    case logged(LoggedError)
  }
  public var kind: ReportKind
  /// The release it names itself, an exit's or a diagnostic's, else its batch's.
  public var release: ReleaseName
  /// Unique in its service.
  public var dedupeKey: String
  public var at: Timestamp
  public var content: Content
  public var traceID: String?
  public var spanID: String?
  public var requestID: String?
  public var attributes: [Attribute]
  public var before: [LineBefore]
}

extension LoggedError {
  /// The body it is stored and read as, as an app's is.
  public var body: Data { encoded(self) }
}

/// How many errors came past those of their kind that a minute sends whole.
public struct MoreErrors: Equatable, Sendable {
  public var at: Timestamp
  /// What they are grouped by, as one sent whole is.
  public var error: LoggedError
  public var count: Int
}

public struct PlannedRule: Equatable, Sendable {
  public var flow: String
  public var rule: FlowRule
}

/// What of a batch is not taken as it was sent, which its journal line says.
public struct LeftOut: Equatable, Sendable {
  /// Records with a word, an id or a number that is none, and reports past a batch's most.
  public var unreadable = 0
  /// Records of more than `oldestRecordTaken` before the batch arrived.
  public var tooOld = 0
  /// Lines before a problem past the most that come with one, or of a severity that is none.
  public var linesBefore = 0
  /// Attributes past `maxAttributes` of an error or a line.
  public var attributes = 0
  /// Rules of a flow, and what a rule names, past their bounds.
  public var rules = 0
  /// The names of an app's binaries past `maxAppBinaries` or longer than `maxBinaryNameBytes`.
  public var appBinaries = 0
  /// How many of an app's OS version and device model were cut to `maxDeviceTextBytes`.
  public var deviceTextsCut = 0
  /// The diagnostics whose own release could not be read, stored under the launch's and read as no crash of it.
  public var releasesUnread = 0
  /// What the sender threw away before it sent, as it said.
  public var droppedBatches = 0
  public var droppedRecords = 0
  public var droppedLines = 0

  public init() {}
}

/// The most lines before a problem that an app's record is kept with and a server's, the newest.
public let maxLinesBeforeOfApp = 50
public let maxLinesBeforeOfServer = 20

/// The most flows that a batch says the rules of, and the most words and flows that one rule names. Guesses, measured on no
/// server.
public let maxRulesPerBatch = maxRunNames
public let maxNamedByARule = 50

/// A sender's clock against the server's: what is added to every time of its batch.
struct CorrectedClock {
  let arrival: Timestamp
  private let isBehindBy: Int64

  init(sentAt: Date, arrival: Timestamp) throws(IngestRefusal) {
    let sent = try timestamp(sentAt, parameter: "sentAt")
    let (difference, overflow) = arrival.rawValue.subtractingReportingOverflow(sent.rawValue)
    self.arrival = arrival
    isBehindBy = overflow ? (sent.rawValue < 0 ? .max : .min) : difference
  }

  /// The time by the server's clock: never after the arrival, as what a batch says happened before it was sent.
  func corrected(_ date: Date, parameter: String) throws(IngestRefusal) -> Timestamp {
    min(arrival, try timestamp(date, parameter: parameter).adding(isBehindBy))
  }

  /// The same of a record, nil of one that is too old to be taken.
  func correctedIfTaken(_ date: Date, parameter: String) throws(IngestRefusal) -> Timestamp? {
    let time = try corrected(date, parameter: parameter)
    return time < arrival.adding(-oldestRecordTaken) ? nil : time
  }
}

/// A trace's or a span's id as its bytes.
func idBytes(_ text: String, digits: Int, parameter: String) throws(IngestRefusal) -> Data {
  let digits = Array(try hexID(text, digits: digits, parameter: parameter).utf8).map {
    $0 < UInt8(ascii: "a") ? $0 - UInt8(ascii: "0") : $0 - UInt8(ascii: "a") + 10
  }
  return Data(stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] })
}

/// A number that is `least` at the least.
func atLeast<Number: BinaryInteger>(_ least: Int64, _ value: Number, parameter: String)
  throws(IngestRefusal) -> Number
{
  guard value >= least else {
    throw .under(parameter: parameter, value: Int64(value), least: least)
  }
  return value
}

/// A text that nothing is counted without.
func notEmpty(_ text: String, parameter: String) throws(IngestRefusal) -> String {
  guard !text.isEmpty else { throw .empty(parameter: parameter) }
  return text
}

/// The newest `most` of a problem's lines, as they were sent, the attributes past their bound left out of each.
func linesBefore<Sent>(
  _ sent: [Sent], most: Int, leftOut: inout LeftOut,
  _ read: (Sent) -> (line: LineBefore, attributes: Int)?
) -> [LineBefore] {
  let newest = sent.suffix(most)
  leftOut.linesBefore += sent.count - newest.count
  return newest.compactMap { one in
    guard let (line, attributes) = read(one) else {
      leftOut.linesBefore += 1
      return nil
    }
    leftOut.attributes += max(0, attributes - maxAttributes)
    return line
  }
}

/// What a sender's SDK threw away, as its record says it.
private enum ThrownAway: String, CaseIterable {
  case batches, records, lines
}

extension LeftOut {
  /// Counts what the sender said at `date` that it threw away: a record like any other, left out where it cannot be read or is
  /// too old. A number that is more than a row holds is the most that one does.
  mutating func count(
    _ what: String, _ count: Int, at date: Date, by clock: CorrectedClock, parameter: String
  ) {
    let said = reading { _ throws(IngestRefusal) -> (what: ThrownAway, count: Int)? in
      let what: ThrownAway = try word(
        what, of: ThrownAway.allCases.map(\.rawValue), parameter: "\(parameter).what")
      let count = min(maxStoredCount, try atLeast(0, count, parameter: "\(parameter).count"))
      return try clock.correctedIfTaken(date, parameter: "\(parameter).at") == nil
        ? nil : (what, count)
    }
    guard let said else { return }
    switch said.what {
    case .batches: droppedBatches += said.count
    case .records: droppedRecords += said.count
    case .lines: droppedLines += said.count
    }
  }

  /// Runs `read` of one record: what it refuses, or answers nil of as it is too old, is counted, and the batch's others go on.
  mutating func reading<Record>(
    _ read: (inout LeftOut) throws(IngestRefusal) -> Record?
  ) -> Record? {
    let before = self
    do throws(IngestRefusal) {
      if let record = try read(&self) { return record }
      self = before
      tooOld += 1
    } catch {
      self = before
      unreadable += 1
    }
    return nil
  }
}
