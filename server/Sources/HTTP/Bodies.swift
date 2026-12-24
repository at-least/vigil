import Domain
import Foundation
import Hummingbird
import Journal
import NIOCore

/// The bodies that share one room of `BodyRoom`'s: a flood of one share leaves the others theirs.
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

/// The most bytes of apps' bodies held at once: a few batches at their limit, or `appBytesHeld / leastBytesHeld` as an app
/// mostly sends them. What a byte takes in memory until its answer is made is some 3 where the body is one long text, and some 11
/// where it is the smallest records there are, whose decoded values wait for the writer. A guess of what apps send, measured on
/// none.
///
/// What it takes to keep every app's batches out, as an app's key is no secret: the keys of two projects' apps, as one
/// project has `appBytesHeldOfAProject` at the most, and `appBytesHeld / leastBytesHeld` connections, each with a head
/// alone, which `bodyStretch` ends: so many heads are sent anew in each stretch, 17 a second. Whoever sends fewer and longer
/// bodies sends `appBytesHeld` in each `wholeBodyTime`, 55 KiB a second, on as few as 8 connections: far more than the heads
/// alone. Gzipped bodies of a few
/// KB do it too, each of which holds what it inflates to for as long as its answer takes to make, a wait for the writer
/// among it. A body holds what it brought and a step at the most, so none holds room by the length it declares.
let appBytesHeld = 32 << 20

/// The most of `appBytesHeld` for the bodies of one project's apps, so whoever has the key of one app shuts out that
/// project's apps alone.
let appBytesHeldOfAProject = appBytesHeld / 2

/// The most bytes held at once of the calls with a server's key or a token, whose batches have an app's limit. The symbol files of CI are not
/// counted: one may be larger than all of this, and would keep every server and agent out while it comes.
let keyedBytesHeld = 32 << 20

/// The same of the bodies of `/v1/batches`, none of which is kept: each takes `leastBytesHeld`, so this bounds how many are
/// read at once, and the connections that whoever sends there holds by them. Past it one is answered as they all are, unread.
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
  /// `asked` more bytes were wanted, for the body as it is sent or as it inflates, than its share has left, or than its
  /// project may hold of it.
  case noRoom(asked: Int, BodyShare, isProjectAtItsHalf: Bool)
}

/// The bytes of the bodies held, of each share and of each project's apps.
actor BodyRoom {
  // lookup: a share's bytes, one count for each of the few shares
  private var shares: [BodyShare: Int] = [:]
  // lookup: the bytes of a project's apps, found by the project; one that holds none has no count
  private var projects: [ProjectID: Int] = [:]

  /// Runs `work` with `bytes` held of the owner's share, and with what `work` has the body take more, and gives them all back
  /// once it returned or threw.
  nonisolated func holding<Answer>(
    _ bytes: Int, of owner: BodyOwner, _ work: (inout HeldRoom) async throws -> Answer
  ) async throws -> Answer {
    var held = try await HeldRoom(bytes, of: owner, in: self)
    do {
      let answer = try await work(&held)
      await giveBack(held.bytes, of: owner)
      return answer
    } catch {
      await giveBack(held.bytes, of: owner)
      throw error
    }
  }

  fileprivate func take(_ bytes: Int, of owner: BodyOwner) throws(BodyEnd) {
    let share = owner.share
    // the share first: once it is full no project's apps have room, whichever project holds its half of it
    guard shares[share, default: 0] + bytes <= share.most else {
      throw .noRoom(asked: bytes, share, isProjectAtItsHalf: false)
    }
    if case .app(let project) = owner,
      projects[project, default: 0] + bytes > appBytesHeldOfAProject
    {
      throw .noRoom(asked: bytes, share, isProjectAtItsHalf: true)
    }
    shares[share, default: 0] += bytes
    if case .app(let project) = owner {
      projects[project, default: 0] += bytes
    }
  }

  private func giveBack(_ bytes: Int, of owner: BodyOwner) {
    shares[owner.share, default: 0] -= bytes
    if case .app(let project) = owner {
      let left = projects[project, default: 0] - bytes
      projects[project] = left == 0 ? nil : left
    }
  }
}

/// The room that one body holds: `BodyRoom.holding` makes it, and gives it back.
struct HeldRoom: ~Copyable {
  private let room: BodyRoom
  private let owner: BodyOwner
  private(set) var bytes: Int

  fileprivate init(_ bytes: Int, of owner: BodyOwner, in room: BodyRoom) async throws(BodyEnd) {
    try await room.take(bytes, of: owner)
    self.room = room
    self.owner = owner
    self.bytes = bytes
  }

  /// Has the body hold `wanted` bytes at the least, by steps of `leastBytesHeld`.
  mutating func grow(to wanted: Int) async throws(BodyEnd) {
    guard wanted > bytes else { return }
    let steps = (wanted - bytes + leastBytesHeld - 1) / leastBytesHeld
    try await room.take(steps * leastBytesHeld, of: owner)
    bytes += steps * leastBytesHeld
  }
}

/// The one reader of requests' bodies, and of the room they are held in.
struct Bodies: Sendable {
  let room = BodyRoom()

  /// Reads a body of at most `limit` bytes, and holds its room until `answer` has made the answer: what it brought, taken
  /// as it comes, and never what it declares, which costs its caller nothing to say.
  func reading<Answer>(
    _ request: Request, upTo limit: Int, of owner: BodyOwner,
    _ answer: (Data) async throws -> Answer
  ) async throws -> Answer {
    try refusePastLimit(request, limit)
    return try await room.holding(leastBytesHeld, of: owner) { held in
      var bytes = Data()
      try await read(request, upTo: limit) { part async throws(BodyEnd) in
        try await held.grow(to: bytes.count + part.readableBytes)
        bytes.append(contentsOf: part.readableBytesView)
      }
      return try await answer(bytes)
    }
  }

  /// Reads a file of at most `limit` bytes, which no share counts: each part is appended as it arrives to one array sized by
  /// the length declared, so the file is held once, never as the collected body and its copy beside it.
  func readingAFile(_ request: Request, upTo limit: Int) async throws -> [UInt8] {
    let declared = try refusePastLimit(request, limit)
    var bytes: [UInt8] = []
    bytes.reserveCapacity(declared ?? 0)
    try await read(request, upTo: limit) {
      bytes.append(contentsOf: $0.readableBytesView)
    }
    return bytes
  }

  /// Reads a body to its end, or to `limit`, and drops each part as it comes: it takes the least of its share alone, and none
  /// is read where that is taken.
  func dropping(_ request: Request, upTo limit: Int, of owner: BodyOwner) async throws {
    try refusePastLimit(request, limit)
    try await room.holding(leastBytesHeld, of: owner) { _ in
      try await read(request, upTo: limit) { _ in }
    }
  }

  /// Refuses a request that declares more than `limit` before a byte is read, and answers the length it declares, nil where
  /// it is sent in chunks.
  @discardableResult
  private func refusePastLimit(_ request: Request, _ limit: Int) throws(BodyEnd) -> Int? {
    guard request.headers[.transferEncoding] == nil else { return nil }
    // a request that declares neither has no body
    guard let length = request.headers[.contentLength] else { return 0 }
    // HTTP's parser takes digits alone, and more of them than an Int holds
    guard let declared = Int(length), declared <= limit else { throw .pastLimit }
    return declared
  }

  private func read(
    _ request: Request, upTo limit: Int, _ part: (ByteBuffer) async throws(BodyEnd) -> Void
  ) async throws {
    var read = 0
    do {
      for try await bytes in request.body {
        read += bytes.readableBytes
        guard read <= limit else { throw BodyEnd.pastLimit }
        try await part(bytes)
      }
    } catch let end as BodyEnd {
      throw end
    } catch is BodyTooSlow {
      throw BodyEnd.tooSlow(read: read)
    } catch {
      // the connection's own failure, or what is no HTTP where the body goes on: the caller's either way
      throw BodyEnd.cutOff(read: read)
    }
  }
}

extension Routes {
  /// `Bodies.reading`, each end of a body in words: `pastLimit` is the route's of its own limit.
  func withBody<Answer>(
    of request: Request, upTo limit: Int, owner: BodyOwner, pastLimit: String,
    _ answer: (Data) async throws -> Answer
  ) async throws -> Answer {
    try await wordingItsEnd(pastLimit: pastLimit) {
      try await bodies.reading(request, upTo: limit, of: owner, answer)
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
          + "at the least, is whole within \(wholeBodyTime.nanoseconds / 1_000_000_000) seconds, but for a symbol file, and "
          + "ends soon after the server is told to stop: send the request again",
        bodyEnd: end)
    case .noRoom(_, _, let isProjectAtItsHalf):
      let whose = isProjectAtItsHalf ? "of one project's apps" : "with keys and tokens of this kind"
      self.init(
        status: .tooManyRequests, code: .busy,
        detail:
          "the server holds as many bytes of bodies as it takes at once \(whose); send again after "
          + "meta.retry_after_seconds", retryAfterSeconds: 1, bodyEnd: end)
    }
  }
}

/// A body whose caller did not send it whole. One line a second at most of each `msg`, as whoever has an app's key makes as
/// many as they like.
struct BodyNotRead: JournalEvent {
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
  var calls: Int
}

/// A body there was no room for. One line a second at most of each share.
struct BodyNoRoom: JournalEvent {
  var level: JournalLevel { .notice }
  var msg = "body: no room"
  var path: String
  /// Those it asked room for, beside what it held.
  var bytes: Int
  /// Whose room was taken.
  var share: BodyShare
  /// Whether the share had room, and its project's apps held all that one project's may: the other projects' have theirs.
  var isProjectAtItsHalf: Bool
  /// The project whose key it came with, which is the one refused, and not the one that holds the room.
  var project: String?
  /// The token's name.
  var token: String?
  /// How many had none since the line before this one, this one among them: the rest is the newest's.
  var calls: Int

  enum CodingKeys: String, CodingKey {
    case msg, path, bytes, share, project, token, calls
    case isProjectAtItsHalf = "project_at_its_half"
  }
}
