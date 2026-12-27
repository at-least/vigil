import Domain
import Foundation
import Hummingbird
import Journal
import NIOCore
import VigilWire

/// The bodies that share one room (`RoomOfAShare`): a flood of one share leaves the others theirs.
enum BodyShare: String, Encodable {
  /// Apps' calls: an app's key is in every copy of the app, so whoever has one is a stranger.
  case apps
  /// The calls with a server's key or with a token of an agent's or of CI's.
  case keyed
  /// The bodies of `/v1/batches`, which asks for no key.
  case oldFormat = "old_format"

  /// The most bytes of the share's bodies held at once.
  var most: Int {
    switch self {
    case .apps: appBytesHeld
    case .keyed: keyedBytesHeld
    case .oldFormat: oldFormatBytesHeld
    }
  }
}

/// Whose a body is, as `BodyRoom` counts it.
enum BodyOwner: Equatable {
  case app(of: ProjectID)
  case keyed
  case oldFormat

  var share: BodyShare {
    switch self {
    case .app: .apps
    case .keyed: .keyed
    case .oldFormat: .oldFormat
    }
  }
}

/// The most bytes of apps' bodies held at once: three batches at their limit, each of another project's app, or
/// `appBytesHeld / leastBytesHeld` as an app mostly sends them. What a byte takes in memory until its answer is made is some 3 where the body is one long text, and some 11
/// where it is the smallest records there are, whose decoded values wait for the writer. A guess of what apps send, measured on
/// none.
let appBytesHeld = 16 << 20

/// The most of `appBytesHeld` for the bodies of one project's apps, so what is sent with the key of one app ends no body of
/// another project's while the share has room, and room for one batch at its limit is left beside it. It holds two such batches: one
/// that is more than half of it would be the greater half of the new ones by itself (`givesWay`), and end before bodies that
/// bring next to nothing.
let appBytesHeldOfAProject = 2 * batchLimitBytes

/// The most bytes held at once of the calls with a server's key or a token, whose batches have an app's limit: three of them. The symbol files of CI are not
/// counted: one may be larger than all of this, and goes to the disk as it comes (`Uploads`).
let keyedBytesHeld = 16 << 20

/// The same of the bodies of `/v1/batches`, none of which is kept: each takes `leastBytesHeld`, so this bounds how many are
/// read at once, and the connections that whoever sends there holds by them.
/// A guess of how many installs send to that route at once, measured on none.
let oldFormatBytesHeld = 4 << 20

/// What a body takes of its share before its first byte is read, and what it takes more each time it has brought more than it
/// holds. It is what a request takes beside its body too, its headers and its connection among it, so it bounds how many
/// bodies are read at once, and so how many connections those who send them hold.
let leastBytesHeld = 128 << 10

/// Why a route has no body of a request's, or not the whole.
enum BodyEnd: Error, Equatable {
  /// It is, or says that it is, past the route's limit.
  case pastLimit
  /// The caller went away in its midst.
  case cutOff(read: Int)
  /// It did not come in its time (`BodyTime`).
  case tooSlow(read: Int)
  /// It was the slowest where another asked for room and found none (`BodyRoom`): in the share, or in the part of it that its
  /// project's apps have.
  case gaveWay(read: Int, BodyShare, isProjectAtItsPart: Bool)
  /// `asked` more bytes were wanted, for the body as it is sent or as it inflates, than its share has left, or than its
  /// project may hold of it, and what is held is of bodies that give way to none: whole ones and, where one that is whole itself
  /// asks for what it inflates to, those that go on.
  case noRoom(asked: Int, BodyShare, isProjectAtItsPart: Bool)
}

/// The one reader of requests' bodies, and of the room they are held in.
struct Bodies: Sendable {
  let room = BodyRoom()

  /// Reads a body of at most `limit` bytes, and holds its room until `answer` has made the answer: what it brought, taken
  /// as it comes, and never what it declares, which costs its caller nothing to say.
  func reading<Answer>(
    _ request: Request, on connection: CallersConnection, upTo limit: Int, of owner: BodyOwner,
    _ answer: (Data) async throws -> Answer
  ) async throws -> Answer {
    try refusePastLimit(request, limit)
    return try await room.holding(leastBytesHeld, of: owner, comingOn: connection) { held in
      var bytes = Data()
      try await read(request, upTo: limit) { part in
        await held.brought(part.readableBytes)
        try await held.grow(to: bytes.count + part.readableBytes)
        bytes.append(contentsOf: part.readableBytesView)
      }
      try await held.isWhole()
      return try await answer(bytes)
    }
  }

  /// Reads a body to its end, or to `limit`, and drops each part as it comes: it takes the least of its share alone.
  func dropping(
    _ request: Request, on connection: CallersConnection, upTo limit: Int, of owner: BodyOwner
  ) async throws {
    try refusePastLimit(request, limit)
    try await room.holding(leastBytesHeld, of: owner, comingOn: connection) { held in
      try await read(request, upTo: limit) { await held.brought($0.readableBytes) }
    }
  }

  /// Refuses a request that declares more than `limit`, before a byte is read. One sent in chunks declares nothing.
  func refusePastLimit(_ request: Request, _ limit: Int) throws(BodyEnd) {
    // a request that declares neither has no body
    guard request.headers[.transferEncoding] == nil, let length = request.headers[.contentLength]
    else { return }
    // HTTP's parser takes digits alone, and more of them than an Int holds
    guard let declared = Int(length), declared <= limit else { throw .pastLimit }
  }

  /// Reads a body to its end, or to `limit`, and gives `part` each part as it comes. No share counts what `part` keeps.
  func read(
    _ request: Request, upTo limit: Int, _ part: (ByteBuffer) async throws -> Void
  ) async throws {
    var read = 0
    var parts = request.body.makeAsyncIterator()
    while true {
      let next: ByteBuffer?
      do {
        next = try await parts.next()
      } catch is BodyTooSlow {
        throw BodyEnd.tooSlow(read: read)
      } catch {
        // the connection's own failure, or what is no HTTP where the body goes on: the caller's either way. That of a body
        // that gave way comes here too, and `RoomOfAShare.holding` throws how it ended in place of this
        throw BodyEnd.cutOff(read: read)
      }
      guard let next else { return }
      read += next.readableBytes
      guard read <= limit else { throw BodyEnd.pastLimit }
      try await part(next)
    }
  }
}

extension Routes {
  /// `Bodies.reading`, each end of a body in words: `pastLimit` is the route's of its own limit.
  func withBody<Answer>(
    of request: Request, on connection: CallersConnection, upTo limit: Int, owner: BodyOwner,
    pastLimit: String,
    _ answer: (Data) async throws -> Answer
  ) async throws -> Answer {
    try await wordingItsEnd(pastLimit: pastLimit) {
      try await bodies.reading(request, on: connection, upTo: limit, of: owner, answer)
    }
  }

  /// Runs `read`, each end of a body that it throws in words, as `withBody` does.
  func wordingItsEnd<Read>(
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
          + "at the least, is whole within \(wholeBodyTime.nanoseconds / 1_000_000_000) seconds, a symbol file within "
          + "\(wholeUploadTime.nanoseconds / 1_000_000_000), and ends soon after the server is told to stop: send the request again, "
          + "and a symbol file that this line does not bring within that time from a faster one",
        bodyEnd: end)
    case .gaveWay(let read, _, let isProjectAtItsPart):
      self.init(
        status: .requestTimeout, code: .incompleteBody,
        detail:
          "the body was the slowest to come, \(read) bytes of it so far, while the server held as many bytes of bodies as it "
          + "takes at once \(whose(isProjectAtItsPart)), and gave its place to another: send the request again",
        bodyEnd: end)
    case .noRoom(_, _, let isProjectAtItsPart):
      self.init(
        status: .tooManyRequests, code: .busy,
        detail:
          "the server holds as many bytes of bodies as it takes at once \(whose(isProjectAtItsPart)); send again after "
          + "meta.retry_after_seconds", retryAfterSeconds: 1, bodyEnd: end)
    }
  }
}

private func whose(_ isProjectAtItsPart: Bool) -> String {
  isProjectAtItsPart ? "of one project's apps" : "with keys and tokens of this kind"
}

/// A body whose caller did not send it whole. One line a second at most of each `msg`, as whoever has an app's key makes as
/// many as they like.
struct BodyNotRead: JournalEvent, CallersLine {
  enum Message: String, Encodable {
    case cutOff = "body: cut off"
    case tooSlow = "body: too slow"
  }

  var level: JournalLevel { .notice }
  var msg: Message
  var path: String
  /// Those read of it.
  var bytes: Int
  /// How many ended so since the line before this one, this one among them: the path and the bytes are the newest's.
  var calls = 1

  mutating func takeIn(_ earlier: Self) {
    calls += earlier.calls
  }
}

/// A body that gave way to another: it was the slowest of those that count to the bound that is met. One line a second at most
/// of each share.
struct BodyGaveWay: JournalEvent, CallersLine {
  var level: JournalLevel { .notice }
  var msg = "body: gave way"
  var path: String
  /// Those read of it.
  var bytes: Int
  /// Whose room was full.
  var share: BodyShare
  /// Whether the part of the share that its project's apps have was full, and not the share.
  var isProjectAtItsPart: Bool
  /// The project whose key it came with.
  var project: String?
  /// The token's name.
  var token: String?
  /// How many gave way since the line before this one, this one among them: the rest is the newest's.
  var calls = 1

  mutating func takeIn(_ earlier: Self) {
    calls += earlier.calls
  }

  enum CodingKeys: String, CodingKey {
    case msg, path, bytes, share, project, token, calls
    case isProjectAtItsPart = "project_at_its_part"
  }
}

/// A body there was no room for, as bodies that give way to none hold it (`BodyEnd.noRoom`). One line a second at most of each share.
struct BodyNoRoom: JournalEvent, CallersLine {
  var level: JournalLevel { .notice }
  var msg = "body: no room"
  var path: String
  /// Those it asked room for, beside what it held.
  var bytes: Int
  /// Whose room was taken.
  var share: BodyShare
  /// Whether the share had room, and its project's apps held all that one project's may: the other projects' have theirs.
  var isProjectAtItsPart: Bool
  /// The project whose key it came with, which is the one refused, and not the one that holds the room.
  var project: String?
  /// The token's name.
  var token: String?
  /// How many had none since the line before this one, this one among them: the rest is the newest's.
  var calls = 1

  mutating func takeIn(_ earlier: Self) {
    calls += earlier.calls
  }

  enum CodingKeys: String, CodingKey {
    case msg, path, bytes, share, project, token, calls
    case isProjectAtItsPart = "project_at_its_part"
  }
}
