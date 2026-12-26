import AgentAnswers
import Domain
import Foundation
import Hummingbird
import Journal
import NIOCore
import Retrace
import Service
import Symbolicate

/// The one route whose body may be large: no share counts it, as it goes to the disk as it comes, and it has a
/// longer time than another's, `wholeUploadTime`.
let symbolsPath = "/api/v1/symbols"

/// Of the files measured the largest mapping had 68 MB and the largest release build's dSYM 39. A mapping up to this is read whole
/// for a crash; how large a native file is that leaves its crash without names stands beside `maxBytes` (Budget).
let symbolFileLimitBytes = 96 << 20

/// The percentage of `symbolFileLimitBytes` past which an upload is told of the limit, so that who releases an app knows of it some
/// releases before one is refused. A guess, of how fast an app grows.
let percentNearLimit = 80

/// What the upload of a file of `bytes` is told of the limit, nil of one that is not near it.
func nearLimit(bytes: Int) -> String? {
  guard bytes > symbolFileLimitBytes / 100 * percentNearLimit else { return nil }
  return
    "the symbol file is stored, and is \(bytes) bytes of the \(symbolFileLimitBytes) that one may have at the most: a larger one is "
    + "refused, and the crashes of its build then have no names"
}

/// The most uploads under way at once, each with a connection and at most `symbolFileLimitBytes` on the disk: the release
/// steps that run at the same time, as each sends its files one after another. A guess, measured on no build machine.
let mostUploads = 8

/// When an upload past `mostUploads` is told to come again. A guess, of the time a few large files take to come.
let secondsUntilUploadsEnded = 60

/// As many uploads as may be are under way: nothing of this one was read.
struct TooManyUploads: Error {}

/// The uploads under way. Their bodies come side by side, each to its file; then each waits its turn to have its ids read
/// (Service's `ReadingTurn`), as a symbol file is whole in memory meanwhile, by no part of any share. None waits with its body unread:
/// its connection would be idle, and nobody would learn that its caller went away. `Routes` owns the one value.
actor Uploads {
  private var underWay = 0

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

  private func begin() throws {
    guard underWay < mostUploads else { throw TooManyUploads() }
    underWay += 1
  }

  private func end() {
    underWay -= 1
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
            })
        }
      }
    } catch let refusal as UploadRefusal {
      throw APIError(refusal)
    } catch is ProjectDeleted {
      throw APIError(
        status: .notFound, code: .notFound,
        detail:
          "\(slug) was deleted before its symbol file was stored, and nothing of the file is kept: where the project is "
          + "wanted, vigil-admin project create \(slug) creates it, and the file is uploaded again",
        parameter: "project")
    } catch is TooManyUploads {
      throw APIError.notStored(
        "vigil takes \(mostUploads) symbol files at a time, and as many are under way, so this one was not read"
      )
    } catch NoTurn.stopping {
      throw APIError.notStored(
        "vigil was told to stop while this symbol file waited for those before it to be read")
    } catch NoTurn.waited(let atMost) {
      throw APIError.notStored(
        "this symbol file came whole and waited \(atMost.components.seconds) seconds, the most that one waits, for the symbol "
          + "files before it, of other uploads and of crashes, which are read one after another")
    }
    let ids = stored.ids.map(StoredID.init)
    let nearLimit = nearLimit(bytes: stored.bytes)
    for left in stored.replacedLeft {
      await callersLines.say(
        ReplacedSymbolFileLeft(project: slug, file: left.file, error: left.error),
        of: .ofProject(slug))
    }
    await callersLines.say(
      SymbolFileStored(project: slug, symbolFiles: ids, nearLimit: nearLimit), of: .ofProject(slug))
    return jsonResponse(.ok, encoded(SymbolFileAnswer(symbolFiles: ids, nearLimit: nearLimit)))
  }
}

extension APIError {
  /// What a refused symbol file is answered: what was found, and what to do.
  init(_ refusal: UploadRefusal) {
    let words =
      switch refusal {
      case .noMapID:
        "the body is neither Mach-O nor ELF, and as an R8 mapping its header names no # pg_map_id, so "
          + "nothing in an app would name it: upload the mapping.txt R8 writes (ProGuard's has no id), a "
          + "dSYM's DWARF file or an unstripped ELF library"
      case .brokenMapping(let line):
        "the R8 mapping is broken: \(line.words); the line is "
          + quoted(line.start, atMost: maxFieldBytes, leftOut: line.bytesLeftOut)
          + ". R8 writes no such line, so the file was cut or changed after the build: upload the mapping.txt that the "
          + "build wrote, whole"
      case .noUUID:
        "the Mach-O file has no LC_UUID: upload the DWARF file inside the build's dSYM"
      case .noBuildID:
        "the ELF file has no GNU build id: link it with --build-id, as the NDK does by default"
      case .strippedMachO(let uuid):
        "the Mach-O file \(uuid) holds no debug info: upload the DWARF file inside the build's dSYM, not "
          + "the binary"
      case .strippedELF(let buildID):
        "the ELF file \(buildID) is stripped, so it names no source line: upload the unstripped library "
          + "the NDK build leaves beside it"
      case .malformed(let reason):
        "the symbol file does not read: \(reason)"
      case .tooMuchWork(let spent):
        "the symbol file costs more to read than a symbol file of its size (\(spent)): it is corrupt or crafted; "
          + "upload the file the build wrote"
      case .tooLarge(let bytes, let sharing):
        "the symbol file is \(bytes) bytes, and takes with what is made of it more than the \(sharing) bytes the "
          + "server may hold: uploading it again changes nothing, and only a server whose maxBytes "
          + "(server/Sources/Budget/WorkBudget.swift) is raised takes it"
      }
    self.init(status: .badRequest, code: .invalid, detail: words)
  }

  /// The answer to an upload that is taken no further, by no fault of its file's. A release step's curl sends none again: it ends with
  /// these words printed.
  fileprivate static func notStored(_ why: String) -> APIError {
    APIError(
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

/// What an upload is answered, which the release step's curl prints.
struct SymbolFileAnswer: Encodable {
  var symbolFiles: [StoredID]
  /// `nearLimit(bytes:)` of the file.
  var nearLimit: String?

  enum CodingKeys: String, CodingKey {
    case symbolFiles = "symbol_files"
    case nearLimit = "near_limit"
  }
}

struct SymbolFileStored: JournalEvent, CallersLine {
  var level: JournalLevel { .info }
  var msg = "symbols: stored"
  var project: String
  var symbolFiles: [StoredID]
  /// `nearLimit(bytes:)` of the file, or of the newest one that the line stands for and that has it.
  var nearLimit: String?
  /// How many calls the line stands for (`CallersLines`); nil of a call's own.
  var calls: Int?

  mutating func takeIn(_ earlier: Self) {
    calls = together(calls, earlier.calls)
    nearLimit = nearLimit ?? earlier.nearLimit
  }

  enum CodingKeys: String, CodingKey {
    case msg, project, calls
    case symbolFiles = "symbol_files"
    case nearLimit = "near_limit"
  }
}
