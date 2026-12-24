import Foundation
import Hummingbird
import Journal
import NIOCore

/// Whose bodies share the room that `BodyRoom` counts: a flood of one leaves the other its own.
enum BodyShare: String, Encodable {
  /// An app's calls: its key is in every copy of the app, so whoever has one is a stranger.
  case apps
  /// The calls with a server's key or with a token of an agent's or of CI's.
  case keyed

  /// The most bytes of the share's bodies held at once.
  var most: Int {
    switch self {
    case .apps: appBytesHeld
    case .keyed: keyedBytesHeld
    }
  }
}

/// The most bytes of apps' bodies held at once: a few batches at their limit, or `appBytesHeld / leastBytesHeld` as an app
/// mostly sends them. What a byte takes in memory until its answer is made is some 3 where the body is one long text, some 11
/// where it is the smallest records there are, whose decoded values wait for the writer, and some 25 while a body of numbers
/// alone is decoded, which as many do at once as the machine has cores. A guess of what apps send, measured on none.
let appBytesHeld = 32 << 20

/// The same of the calls with a server's key or a token, whose batches have an app's limit. The symbol files of CI are not
/// counted: one may be larger than all of this, and would keep every server and agent out while it comes.
let keyedBytesHeld = 32 << 20

/// The least that one body takes of its share, however short: what a request takes beside its body, its headers and its
/// connection among it. It bounds how many bodies are read at once, and so how many connections those who send them hold.
let leastBytesHeld = 128 << 10

/// Why a route has no body of a request's, or not the whole.
enum BodyEnd: Error, Equatable {
  /// It is, or says that it is, past the route's limit.
  case pastLimit
  /// The caller went away in its midst.
  case cutOff(read: Int)
  /// It did not come in its time (`BodyTime`).
  case tooSlow(read: Int)
  /// Its share of the room is taken: `asked` more were wanted, for the body as it is sent or as it inflates.
  case noRoom(asked: Int, BodyShare)
}

/// The bytes of the bodies held, of each share.
actor BodyRoom {
  private var apps = 0
  private var keyed = 0

  /// Runs `work` with `bytes` of `share` taken, and gives them back once it returned or threw.
  nonisolated func holding<Answer>(
    _ bytes: Int, of share: BodyShare, _ work: () async throws -> Answer
  ) async throws -> Answer {
    guard await take(bytes, of: share) else { throw BodyEnd.noRoom(asked: bytes, share) }
    do {
      let answer = try await work()
      await giveBack(bytes, of: share)
      return answer
    } catch {
      await giveBack(bytes, of: share)
      throw error
    }
  }

  private func take(_ bytes: Int, of share: BodyShare) -> Bool {
    switch share {
    case .apps:
      guard apps + bytes <= share.most else { return false }
      apps += bytes
    case .keyed:
      guard keyed + bytes <= share.most else { return false }
      keyed += bytes
    }
    return true
  }

  private func giveBack(_ bytes: Int, of share: BodyShare) {
    switch share {
    case .apps: apps -= bytes
    case .keyed: keyed -= bytes
    }
  }
}

/// The one reader of requests' bodies, and of the room they are held in.
struct Bodies: Sendable {
  let room = BodyRoom()

  /// Reads a body of at most `limit` bytes, and holds its room from before its first byte is read until `answer` has made
  /// the answer: by the length it declares, or by `limit` where it declares none.
  func reading<Answer>(
    _ request: Request, upTo limit: Int, of share: BodyShare,
    _ answer: (Data) async throws -> Answer
  ) async throws -> Answer {
    let declared = try declaredLength(of: request, upTo: limit)
    return try await room.holding(max(declared ?? limit, leastBytesHeld), of: share) {
      var bytes = Data(capacity: declared ?? 0)
      try await read(request, declared: declared, upTo: limit) {
        bytes.append(contentsOf: $0.readableBytesView)
      }
      return try await answer(bytes)
    }
  }

  /// Reads a file of at most `limit` bytes, which no share counts: each part is appended as it arrives to one array sized by
  /// the length declared, so the file is held once, never as the collected body and its copy beside it.
  func readingAFile(_ request: Request, upTo limit: Int) async throws -> [UInt8] {
    let declared = try declaredLength(of: request, upTo: limit)
    var bytes: [UInt8] = []
    bytes.reserveCapacity(declared ?? 0)
    try await read(request, declared: declared, upTo: limit) {
      bytes.append(contentsOf: $0.readableBytesView)
    }
    return bytes
  }

  /// Reads a body to its end, or to `limit`, and drops each part as it comes: it takes the least of its share alone, and none
  /// is read where that is taken.
  func dropping(_ request: Request, upTo limit: Int, of share: BodyShare) async throws {
    let declared = try declaredLength(of: request, upTo: limit)
    try await room.holding(leastBytesHeld, of: share) {
      try await read(request, declared: declared, upTo: limit) { _ in }
    }
  }

  /// The length a request declares, nil where it is sent in chunks; one past `limit` is refused before a byte is read.
  private func declaredLength(of request: Request, upTo limit: Int) throws(BodyEnd) -> Int? {
    guard request.headers[.transferEncoding] == nil else { return nil }
    // a request that declares neither has no body
    guard let length = request.headers[.contentLength] else { return 0 }
    // HTTP's parser takes digits alone, and more of them than an Int holds
    guard let declared = Int(length), declared <= limit else { throw .pastLimit }
    return declared
  }

  private func read(
    _ request: Request, declared: Int?, upTo limit: Int, _ part: (ByteBuffer) -> Void
  ) async throws {
    var read = 0
    do {
      for try await bytes in request.body {
        read += bytes.readableBytes
        guard read <= limit else { throw BodyEnd.pastLimit }
        part(bytes)
      }
    } catch let end as BodyEnd {
      throw end
    } catch is BodyTooSlow {
      throw BodyEnd.tooSlow(read: read)
    } catch {
      // the connection's own failure, or what is no HTTP where the body goes on: the caller's either way
      throw BodyEnd.cutOff(read: read)
    }
    // Hummingbird ends a body whose connection closed with no error as it ends a whole one
    if let declared, read < declared { throw BodyEnd.cutOff(read: read) }
  }
}

extension Routes {
  /// `Bodies.reading`, each end of a body in words: `pastLimit` is the route's of its own limit.
  func withBody<Answer>(
    of request: Request, upTo limit: Int, share: BodyShare, pastLimit: String,
    _ answer: (Data) async throws -> Answer
  ) async throws -> Answer {
    try await wordingItsEnd(pastLimit: pastLimit) {
      try await bodies.reading(request, upTo: limit, of: share, answer)
    }
  }

  /// `Bodies.readingAFile`, worded as `withBody` words it.
  func file(of request: Request, upTo limit: Int, pastLimit: String) async throws -> [UInt8] {
    try await wordingItsEnd(pastLimit: pastLimit) {
      try await bodies.readingAFile(request, upTo: limit)
    }
  }

  private func wordingItsEnd<Read>(
    pastLimit: String, _ read: () async throws -> Read
  ) async throws -> Read {
    do {
      return try await read()
    } catch let end as BodyEnd {
      throw APIError(end, pastLimit: pastLimit)
    }
  }
}

extension APIError {
  /// The answer to a request whose body was not read whole. None but one past the limit is a 400, on which alone an SDK drops
  /// its batch: the others are the call's and not the body's, and the same one is sent again.
  init(_ end: BodyEnd, pastLimit: String) {
    switch end {
    case .pastLimit:
      self.init(status: .badRequest, code: .invalid, detail: pastLimit)
    case .cutOff(let read):
      self.init(
        status: .requestTimeout, code: .incompleteBody,
        detail:
          "the body ended after \(read) bytes, before its end, or what came next is no HTTP: send the request again",
        bodyEnd: end)
    case .tooSlow(let read):
      self.init(
        status: .requestTimeout, code: .incompleteBody,
        detail:
          "the body did not come in its time, \(read) bytes of it alone: it brings \(leastBodyBytesPerSecond) bytes a second "
          + "at the least, and ends soon after the server is told to stop: send the request again",
        bodyEnd: end)
    case .noRoom:
      self.init(
        status: .tooManyRequests, code: .busy,
        detail:
          "the server holds as many bytes of bodies as it takes at once with keys and tokens of this kind; send again after "
          + "meta.retry_after_seconds", retryAfterSeconds: 1, bodyEnd: end)
    }
  }
}

/// A body that was not read whole for a reason that says nothing of what it held. One line a second at most of each `msg`,
/// as whoever has an app's key makes as many as they like.
struct BodyNotRead: JournalEvent {
  enum Message: String, Encodable {
    case cutOff = "body: cut off"
    case tooSlow = "body: too slow"
    case noRoom = "body: no room"
  }

  var level: JournalLevel { .notice }
  var msg: Message
  var path: String
  /// Those read of it; of one there was no room for, those it asked room for.
  var bytes: Int
  /// Whose room was taken.
  var share: BodyShare?
  /// How many ended so since the line before this one, this one among them: the path and the bytes are the newest's.
  var calls = 1

  /// Nil of a body past its route's limit, which is refused for what it is, as `Refused` says.
  init?(_ end: BodyEnd, path: String) {
    self.path = path
    switch end {
    case .pastLimit: return nil
    case .cutOff(let read): (msg, bytes) = (.cutOff, read)
    case .tooSlow(let read): (msg, bytes) = (.tooSlow, read)
    case .noRoom(let asked, let taken): (msg, bytes, share) = (.noRoom, asked, taken)
    }
  }

  func of(calls: Int) -> BodyNotRead {
    var line = self
    line.calls = calls
    return line
  }
}
