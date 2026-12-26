import Domain

/// One body as `BodyRoom` holds it, and as the choice of the one that gives way sees it.
struct HeldBody {
  /// Its number among all that the room held, in the order they came.
  let number: Int
  let owner: BodyOwner
  /// The room it holds.
  var bytes: Int
  /// What it brought in all.
  var read: Int
  var pace: Pace
  /// Whether it still comes. One that is whole gives way to none, as its call may be at a write.
  var isBeingRead: Bool

  /// Whether it is a body that goes on: it was begun a `paceSpan` ago or more, and it brought more than next to nothing lately.
  func goesOn(at now: ContinuousClock.Instant) -> Bool {
    pace.lately(at: now) >= headStart && !pace.isYoungerThanASpan(at: now)
  }
}

/// The one of `bodies`, all being read, that gives way: the slowest of those that do not go on (`HeldBody.goesOn`) where they hold at
/// least half of what all hold, else the slowest of all. So new ones, whatever they bring at once, give way to each other while they
/// are the greater half, and a burst of them ends none that has gone on for a span; and where the old ones are the greater half, whoever
/// came first does not keep the room by it. Paces are told apart by whole `headStart`s, so one that lately brought next to nothing is slower
/// than each that brought more; and of two as slow the older gives way, so one whose head alone has come outlasts
/// older ones that brought a few bytes. Nil of none.
func givesWay(among bodies: [HeldBody], at now: ContinuousClock.Instant) -> HeldBody? {
  let half = (bodies.reduce(0) { $0 + $1.bytes } + 1) / 2
  let doNotGoOn = bodies.filter { !$0.goesOn(at: now) }
  let areHalf = doNotGoOn.reduce(0) { $0 + $1.bytes } >= half
  return (areHalf ? doNotGoOn : bodies).min {
    ($0.pace.lately(at: now) / headStart, $0.number)
      < ($1.pace.lately(at: now) / headStart, $1.number)
  }
}

/// A bound of the room, and whose bodies count to it.
enum RoomBound: Equatable {
  case share(BodyShare)
  /// The part of the apps' share that one project's have.
  case part(of: ProjectID)

  /// Those that a body of `owner` counts to. Its project's part is first: where that is full, what ends for it is of that project
  /// alone, though the share be full too.
  static func all(of owner: BodyOwner) -> [RoomBound] {
    switch owner {
    case .app(let project): [.part(of: project), .share(.apps)]
    case .keyed, .oldFormat: [.share(owner.share)]
    }
  }

  var most: Int {
    switch self {
    case .share(let share): share.most
    case .part: appBytesHeldOfAProject
    }
  }

  var share: BodyShare {
    switch self {
    case .share(let share): share
    case .part: .apps
    }
  }

  var isAProjectsPart: Bool {
    switch self {
    case .share: false
    case .part: true
    }
  }

  func counts(_ owner: BodyOwner) -> Bool {
    switch self {
    case .share(let share): owner.share == share
    case .part(let project): owner == .app(of: project)
    }
  }
}

/// The bodies held, their paces, and which of them gives way: `Bodies` owns the one value. Each share has an owner of its own, so
/// that a body asks, and counts what it brought, behind those of its share alone, and a choice looks at no others.
struct BodyRoom {
  private let apps: RoomOfAShare
  private let keyed: RoomOfAShare
  private let oldFormat: RoomOfAShare

  /// `now` is the time by which the paces are counted.
  init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
    apps = RoomOfAShare(now: now)
    keyed = RoomOfAShare(now: now)
    oldFormat = RoomOfAShare(now: now)
  }

  func room(of share: BodyShare) -> RoomOfAShare {
    switch share {
    case .apps: apps
    case .keyed: keyed
    case .oldFormat: oldFormat
    }
  }

  /// `RoomOfAShare.holding`, in the owner's share.
  func holding<Answer>(
    _ bytes: Int, of owner: BodyOwner, comingOn connection: CallersConnection? = nil,
    _ work: (inout HeldRoom) async throws -> Answer
  ) async throws -> Answer {
    try await room(of: owner.share).holding(bytes, of: owner, comingOn: connection, work)
  }
}

/// The bodies of one share.
actor RoomOfAShare {
  /// A body that gave way, until its reader has let go of it. Nobody is refused for it and none more gives way, as it ends at
  /// once; but it is in memory still, so whoever asks for room that it holds waits until it is gone.
  private struct Leaving {
    let owner: BodyOwner
    let bytes: Int
    let end: BodyEnd
    var waiting: [CheckedContinuation<Void, Never>] = []
  }

  private let now: @Sendable () -> ContinuousClock.Instant
  private var made = 0
  // lookup: a body and what ends it, found by its number; the bound of the share bounds how many hold room
  private var bodies: [Int: (held: HeldBody, connection: CallersConnection?)] = [:]
  // lookup: a body that gave way, found by its number
  private var leaving: [Int: Leaving] = [:]

  fileprivate init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
    self.now = now
  }

  /// Runs `work` with `bytes` held for a body of the owner's, and with what `work` has it take more, and gives them all back
  /// once it returned or threw. Where the body still comes, on `connection`, it may give way to another that asks for room:
  /// `work` is then ended and this throws `BodyEnd.gaveWay`, whatever `work` threw. With no `connection` the bytes are whole.
  nonisolated func holding<Answer>(
    _ bytes: Int, of owner: BodyOwner, comingOn connection: CallersConnection? = nil,
    _ work: (inout HeldRoom) async throws -> Answer
  ) async throws -> Answer {
    var held = HeldRoom(number: await enter(owner, connection), in: self)
    do {
      try await held.grow(to: bytes, by: bytes)
      let answer = try await work(&held)
      _ = await leave(held.number)
      return answer
    } catch {
      throw await leave(held.number) ?? error
    }
  }

  private func enter(_ owner: BodyOwner, _ connection: CallersConnection?) -> Int {
    made += 1
    bodies[made] = (
      HeldBody(
        number: made, owner: owner, bytes: 0, read: 0, pace: Pace(began: now()),
        isBeingRead: connection != nil), connection
    )
    return made
  }

  /// Gives back what the body held, and answers how it gave way, nil where it did not.
  private func leave(_ number: Int) -> BodyEnd? {
    bodies[number] = nil
    guard let left = leaving.removeValue(forKey: number) else { return nil }
    for asker in left.waiting { asker.resume() }
    return left.end
  }

  /// Has the body hold `bytes` more. Where a bound that it counts to is met, as many bodies as it takes give way, by
  /// `givesWay`, the body that asks among them. None does where those that give way to none leave no room even so: that is said to
  /// the one that asks. Those are the bodies that are whole and, where the one that asks is whole itself, each that goes on: it asks
  /// for the size that its gzip says, which cost its caller nothing to say. With every place of the calls with a key taken, which is
  /// `keyedBytesHeld / leastBytesHeld` bodies, as many as the apps' share has and the most of any, it takes 0.02 ms to choose one that gives
  /// way, and 0.35 ms to choose the `batchLimitBytes / leastBytesHeld` that do for one that asks for a batch at its limit; among the
  /// `oldFormatBytesHeld / leastBytesHeld` of `/v1/batches`, which asks for no key, 0.005 ms to choose one: measured on the processor of a
  /// desktop, the code optimized.
  fileprivate func take(_ bytes: Int, for number: Int) async throws(BodyEnd) {
    guard let asking = bodies[number]?.held else { throw end(of: number) }
    let now = now()
    var giving: [(body: HeldBody, bound: RoomBound)] = []
    for bound in RoomBound.all(of: asking.owner) {
      var counted = bodies.values.map(\.held).filter { held in
        held.bytes > 0 && bound.counts(held.owner)
          && !giving.contains { $0.body.number == held.number }
      }
      let mayGiveWay = { (held: HeldBody) in
        held.isBeingRead && (asking.isBeingRead || !held.goesOn(at: now))
      }
      let staying = counted.filter { !mayGiveWay($0) || $0.number == number }
      guard staying.reduce(bytes, { $0 + $1.bytes }) <= bound.most else {
        throw .noRoom(asked: bytes, bound.share, isProjectAtItsPart: bound.isAProjectsPart)
      }
      while counted.reduce(bytes, { $0 + $1.bytes }) > bound.most,
        let slowest = givesWay(among: counted.filter(mayGiveWay), at: now)
      {
        guard slowest.number != number else {
          giveWay(asking, bound)
          throw end(of: number)
        }
        giving.append((slowest, bound))
        counted.removeAll { $0.number == slowest.number }
      }
    }
    for (body, bound) in giving { giveWay(body, bound) }
    bodies[number]?.held.bytes += bytes
    for left in leavingPastABound(of: asking.owner) { await isGone(left) }
    guard bodies[number] != nil else { throw end(of: number) }
  }

  /// Those that a body of `owner`, which has just been given its room, waits for: of each bound that is passed by what is held and
  /// what leaves, all that leave it now. A body waits for those alone that gave way before it asked, and what these wait for themselves
  /// gave way before they asked: the waits go back in time and form no ring.
  private func leavingPastABound(of owner: BodyOwner) -> [Int] {
    var past: [Int] = []
    for bound in RoomBound.all(of: owner) {
      let held = bodies.values.reduce(0) { bound.counts($1.held.owner) ? $0 + $1.held.bytes : $0 }
      let left = leaving.filter { bound.counts($0.value.owner) }
      guard left.values.reduce(held, { $0 + $1.bytes }) > bound.most else { continue }
      past += left.keys
    }
    return past
  }

  private func giveWay(_ body: HeldBody, _ bound: RoomBound) {
    let connection = bodies.removeValue(forKey: body.number)?.connection
    leaving[body.number] = Leaving(
      owner: body.owner, bytes: body.bytes,
      end: .gaveWay(
        read: body.read, bound.share, isProjectAtItsPart: bound.isAProjectsPart))
    connection?.endTheBody()
  }

  /// How many wait now for one that gave way to be gone.
  var waiting: Int { leaving.values.reduce(0) { $0 + $1.waiting.count } }

  private func isGone(_ number: Int) async {
    guard leaving[number] != nil else { return }
    await withCheckedContinuation { leaving[number]?.waiting.append($0) }
  }

  fileprivate func count(_ bytes: Int, of number: Int) {
    bodies[number]?.held.read += bytes
    bodies[number]?.held.pace.count(bytes, at: now())
  }

  fileprivate func isWhole(_ number: Int) throws(BodyEnd) {
    guard bodies[number] != nil else { throw end(of: number) }
    bodies[number]?.held.isBeingRead = false
  }

  /// How a body ended that `holding` still runs and that is in `bodies` no more.
  private func end(of number: Int) -> BodyEnd {
    guard let end = leaving[number]?.end else {
      fatalError("body \(number) is neither held nor gave way")
    }
    return end
  }
}

/// The room that one body holds: `RoomOfAShare.holding` makes it, and gives it back.
struct HeldRoom: ~Copyable {
  private let room: RoomOfAShare
  fileprivate let number: Int
  private(set) var bytes = 0

  fileprivate init(number: Int, in room: RoomOfAShare) {
    self.room = room
    self.number = number
  }

  /// Has the body hold `wanted` bytes at the least, by steps of `step`.
  mutating func grow(to wanted: Int, by step: Int = leastBytesHeld) async throws(BodyEnd) {
    guard wanted > bytes else { return }
    let steps = (wanted - bytes + step - 1) / step
    try await room.take(steps * step, for: number)
    bytes += steps * step
  }

  /// Counts what the body brought to its pace.
  func brought(_ bytes: Int) async {
    await room.count(bytes, of: number)
  }

  /// Says that the body came to its end: it gives way to none from now on.
  func isWhole() async throws(BodyEnd) {
    try await room.isWhole(number)
  }
}
