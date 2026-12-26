import Domain
import Foundation
import Hummingbird
import Journal
import NIOCore
import Service
import Symbolicate

/// The one route whose body may be large: no share counts it, as it goes to the disk as it comes, and it has a
/// longer time than another's, `wholeUploadTime`.
let symbolsPath = "/api/v1/symbols"

/// R8's mapping of a large app is near 100 MB.
let symbolFileLimitBytes = 500 << 20

/// The most uploads under way at once, each with a connection and at most `symbolFileLimitBytes` on the disk: the release
/// steps that run at the same time, as each sends its files one after another. A guess, measured on no build machine.
let mostUploads = 8

/// When an upload past `mostUploads` is told to come again. A guess, of the time a few large files take to come.
let secondsUntilUploadsEnded = 60

/// Why vigil takes an upload no further.
enum UploadNotTaken: Error, Equatable {
  /// As many as may be are under way; nothing of this one was read.
  case tooMany
  /// Vigil was told to stop while this one, whole on the disk, waited to be read.
  case stopping
}

/// The uploads under way. Their bodies come side by side, each to its file, and one at a time has its ids read, as a symbol
/// file is whole in memory meanwhile, by no part of any share. None waits with its body unread: its connection would be idle,
/// and nobody would learn that its caller went away. `Routes` owns the one value.
actor Uploads {
  private var underWay = 0
  private var isOneRead = false
  private var isStopping = false
  /// Those that wait to be read, in the order they came whole: each is told whether the turn is its own.
  private(set) var waiting: [CheckedContinuation<Bool, Never>] = []

  /// Runs `work`, all of an upload, where fewer than `mostUploads` are under way.
  nonisolated func taking<Answer>(_ work: () async throws -> Answer) async throws -> Answer {
    try await begin()
    do {
      let answer = try await work()
      await end()
      return answer
    } catch {
      await end()
      throw error
    }
  }

  /// Runs `read` once no other's runs. A stop ends the wait for that.
  nonisolated func reading<Answer>(_ read: () throws -> Answer) async throws -> Answer {
    try await beginReading()
    do {
      let answer = try read()
      await endReading()
      return answer
    } catch {
      await endReading()
      throw error
    }
  }

  func stop() {
    isStopping = true
    for turn in waiting { turn.resume(returning: false) }
    waiting = []
  }

  private func begin() throws {
    guard underWay < mostUploads else { throw UploadNotTaken.tooMany }
    underWay += 1
  }

  private func end() {
    underWay -= 1
  }

  private func beginReading() async throws {
    guard isOneRead else {
      isOneRead = true
      return
    }
    guard !isStopping else { throw UploadNotTaken.stopping }
    let isItsTurn = await withCheckedContinuation { turn in waiting.append(turn) }
    guard isItsTurn else { throw UploadNotTaken.stopping }
  }

  /// Gives the turn to who waits longest.
  private func endReading() {
    guard !waiting.isEmpty else {
      isOneRead = false
      return
    }
    waiting.removeFirst().resume(returning: true)
  }
}

extension Routes {
  func uploadSymbolFile(_ request: Request) async throws -> Response {
    guard let slug = request.parameter("project"), !slug.isEmpty else {
      throw APIError.parameter(
        .required, "project",
        "project is required: the slug of the project the symbol file's app is (vigil-admin project create)"
      )
    }
    guard let project = try await service.project(slug: slug) else {
      throw APIError(
        status: .notFound, code: .notFound,
        detail: "no project is named \(shownArgument(slug)): \(creating(slug))",
        parameter: "project")
    }
    let stored: StoredUpload
    do {
      stored = try await wordingItsEnd(
        pastLimit:
          "the symbol file is past the \(symbolFileLimitBytes)-byte limit: upload one binary's file, not an "
          + "archive of several"
      ) {
        try bodies.refusePastLimit(request, symbolFileLimitBytes)
        return try await uploads.taking {
          try await service.storeSymbolFile(
            project: project.id, now: clock(),
            receiving: { append in
              try await bodies.read(request, upTo: symbolFileLimitBytes) {
                try append(Data($0.readableBytesView))
              }
            },
            readingAlone: { read in try await uploads.reading(read) })
        }
      }
    } catch let refusal as UploadRefusal {
      throw APIError(status: .badRequest, code: .invalid, detail: refusal.description)
    } catch is ProjectDeleted {
      throw APIError(
        status: .notFound, code: .notFound,
        detail:
          "\(slug) was deleted before its symbol file was stored, and nothing of the file is kept: where the project is "
          + "wanted, vigil-admin project create \(slug) creates it, and the file is uploaded again",
        parameter: "project")
    } catch let notTaken as UploadNotTaken {
      throw APIError(notTaken)
    }
    let ids = stored.ids
    for left in stored.replacedLeft {
      await callersLines.say(
        ReplacedSymbolFileLeft(project: slug, file: left.file, error: left.error),
        of: .ofProject(slug))
    }
    await callersLines.say(
      SymbolFileStored(project: slug, symbolFiles: ids.map(StoredID.init)), of: .ofProject(slug))
    return jsonResponse(.ok, encoded(SymbolFileAnswer(symbolFiles: ids.map(StoredID.init))))
  }
}

extension APIError {
  /// A release step's curl sends none again: it ends with these words printed.
  init(_ notTaken: UploadNotTaken) {
    let why =
      switch notTaken {
      case .tooMany:
        "vigil takes \(mostUploads) symbol files at a time, and as many are under way, so this one was not read"
      case .stopping:
        "vigil was told to stop while this symbol file waited for those before it to be read"
      }
    self.init(
      status: .tooManyRequests, code: .busy,
      detail:
        "\(why), and nothing of it is stored: run the release step again, after meta.retry_after_seconds at the earliest",
      retryAfterSeconds: secondsUntilUploadsEnded)
  }
}

/// The upload is stored, and a file it replaced could not be deleted: a line for each. The next start of serve tries again,
/// and says so where it cannot either.
struct ReplacedSymbolFileLeft: JournalEvent, CallersLine {
  var level: JournalLevel { .error }
  var msg = "symbols: replaced file not deleted"
  var project: String
  var file: String
  var error: String
  /// How many such files the line stands for (`CallersLines`), as one upload may leave several; nil of one.
  var files: Int?

  mutating func takeIn(_ earlier: Self) {
    files = together(files, earlier.files)
  }
}

struct StoredID: Encodable, Sendable {
  var kind: String
  var debugID: String

  init(_ id: DebugID) {
    kind = id.kind.rawValue
    debugID = id.id
  }

  enum CodingKeys: String, CodingKey {
    case kind
    case debugID = "debug_id"
  }
}

struct SymbolFileAnswer: Encodable {
  var symbolFiles: [StoredID]

  enum CodingKeys: String, CodingKey {
    case symbolFiles = "symbol_files"
  }
}

struct SymbolFileStored: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "symbols: stored"
  var project: String
  var symbolFiles: [StoredID]
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
  }

  enum CodingKeys: String, CodingKey {
    case msg, project, calls
    case symbolFiles = "symbol_files"
  }
}
