public import Blobs
public import Budget
import Crypto
public import Domain
import Foundation
public import Store

/// What the surfaces call: HTTP's routes and the CLI's admin commands, each with values in and values out.
public struct Service: Sendable {
  let store: Store
  let blobs: Blobs
  let payloads = PayloadDecoder()
  let readingTurn = ReadingTurn()
  let refusals = DoorRefusals()
  /// READING_HELD_WHILE, the tests' lever: a path, and while a file is there each reading of a report that began waits.
  let readingHeldWhileFileAt: String?
  /// The most that the one upload whose ids are read holds, its file and what is made of it together: a test's is small.
  let uploadBytes: Int
  /// How long an upload waits for its turn: a test's is short.
  let uploadWaits: Duration

  public init(
    store: Store, blobs: Blobs, readingHeldWhileFileAt: String? = nil, uploadBytes: Int = maxBytes,
    uploadWaits: Duration = longestWaitToBeRead
  ) {
    self.store = store
    self.blobs = blobs
    self.readingHeldWhileFileAt = readingHeldWhileFileAt
    self.uploadBytes = uploadBytes
    self.uploadWaits = uploadWaits
  }

  /// Has no upload and no report wait for its turn to be read any longer, as vigil stops: the reading under way ends.
  public func endTheWaitsToBeRead() async {
    await readingTurn.stop()
  }

  /// What was found lost of the database, nil while nothing was: from then on every read and every write throws it.
  public var databaseLost: DatabaseLost? { store.lost }

  /// Throws `DatabaseLost` where a file of the database was lost: before a batch's bodies or a symbol file are written, which no
  /// row would name.
  public func lookForTheDatabasesFiles() async throws {
    try await store.lookForItsFiles()
  }

  /// Ends the use of the database: its file alone then holds every write. Throws why where it is open still (`Store.close`).
  public func close() async throws {
    try await store.close()
  }

  /// The reports waiting for the worker, and those whose read failed, read in a write transaction that writes
  /// nothing: `/health` answers only when the writer does, which a reader's snapshot would not show.
  public func backlog() async throws -> (waiting: Int, failed: Int) {
    try await store.write { tx in (try tx.read.waitingReports(), try tx.read.failedReports()) }
  }
}

/// How many characters an ingest key or an API token has, each a lower-case hex digit.
public let secretLength = 64

/// Random bytes as lowercase hex: an ingest key or an API token.
func makeSecret() -> String {
  var generator = SystemRandomNumberGenerator()
  return lowercaseHex(
    (0..<secretLength / 2).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
}

/// A token is stored by its SHA-256, so the database never holds one that works.
func tokenHash(_ secret: String) -> Data {
  Data(SHA256.hash(data: Data(secret.utf8)))
}
