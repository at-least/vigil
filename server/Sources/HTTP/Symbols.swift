import Budget
import Domain
import Foundation
import Hummingbird
import Journal
import MarkRuns
import NIOCore
import Service
import Symbolicate

/// R8's mapping of a large app is near 100 MB.
let symbolFileLimitBytes = 500 << 20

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
        detail: "no project is named \(slug): vigil-admin project create \(slug) creates it",
        parameter: "project")
    }
    let tooLarge = APIError(
      status: .badRequest, code: .invalid,
      detail:
        "the symbol file is past the \(symbolFileLimitBytes)-byte limit: upload one binary's file, not an "
        + "archive of several")
    // a length declared past the limit is refused before a byte of it is read
    let declared = request.headers[.contentLength].flatMap { Int($0) } ?? 0
    guard declared <= symbolFileLimitBytes else { throw tooLarge }
    // each part appended as it arrives into one array sized by the request's length, so the file is held once,
    // never as the collected body and its copy beside it
    var bytes: [UInt8] = []
    bytes.reserveCapacity(declared)
    for try await part in request.body {
      guard bytes.count + part.readableBytes <= symbolFileLimitBytes else { throw tooLarge }
      bytes.append(contentsOf: part.readableBytesView)
    }
    let ids: [DebugID]
    do {
      ids = try identify(bytes, sharing: maxBytes)
    } catch {
      throw APIError(status: .badRequest, code: .invalid, detail: error.description)
    }
    // a mapping is text whole; a native file's strings lie at offsets, and are cut where DebugInfo reads one
    if ids.contains(where: { $0.kind == .r8Mapping }) { cutLongMarkRuns(inText: &bytes) }
    do {
      try await service.storeSymbolFile(bytes, ids: ids, project: project.id, now: clock())
    } catch is ProjectDeleted {
      throw APIError(
        status: .notFound, code: .notFound,
        detail:
          "\(slug) was deleted before its symbol file was stored, and nothing of the file is kept: where the project is "
          + "wanted, vigil-admin project create \(slug) creates it, and the file is uploaded again",
        parameter: "project")
    }
    journal(SymbolFileStored(project: slug, symbolFiles: ids.map(StoredID.init)))
    return jsonResponse(.ok, encoded(SymbolFileAnswer(symbolFiles: ids.map(StoredID.init))))
  }
}

struct StoredID: Encodable {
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

struct SymbolFileStored: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "symbols: stored"
  var project: String
  var symbolFiles: [StoredID]

  enum CodingKeys: String, CodingKey {
    case msg, project
    case symbolFiles = "symbol_files"
  }
}
