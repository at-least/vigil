import Domain
import NIOEmbedded
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import HTTP

/// What `holding` throws for `bytes` of the owner's, nil where there is room.
private func refusal(_ room: BodyRoom, _ bytes: Int, _ owner: BodyOwner) async -> BodyEnd? {
  do {
    try await room.holding(bytes, of: owner) { _ in }
    return nil
  } catch {
    return error as? BodyEnd
  }
}

private func aConnection() -> CallersConnection {
  CallersConnection(channel: NIOAsyncTestingChannel(), from: anyAddress)
}

private let shop = BodyOwner.app(of: ProjectID(rawValue: 1))
private let bank = BodyOwner.app(of: ProjectID(rawValue: 2))
private let news = BodyOwner.app(of: ProjectID(rawValue: 3))

@Test(arguments: [BodyOwner.keyed, .oldFormat])
func aShareHoldsItsMostAndNoByteMoreAndTheOthersTheirOwn(owner: BodyOwner) async throws {
  let room = BodyRoom()
  let most = owner.share.most
  try await room.holding(most - 1, of: owner) { _ in
    #expect(await refusal(room, 1, owner) == nil)
    #expect(
      await refusal(room, 2, owner)
        == .noRoom(asked: 2, owner.share, isProjectAtItsPart: false))
    for other in [shop, .keyed, .oldFormat] where other != owner {
      #expect(await refusal(room, leastBytesHeld, other) == nil, "\(other)")
    }
  }
  #expect(await refusal(room, most, owner) == nil)
}

/// A project's part is looked at before the share, so what a project at its part asks for is of its own bodies.
@Test func oneProjectsAppsHoldTheirPartOfTheShareAndNoByteMore() async throws {
  let room = BodyRoom()
  try await room.holding(appBytesHeldOfAProject - 1, of: shop) { _ in
    #expect(await refusal(room, 1, shop) == nil)
    #expect(
      await refusal(room, 2, shop) == .noRoom(asked: 2, .apps, isProjectAtItsPart: true))
    try await room.holding(appBytesHeld - appBytesHeldOfAProject, of: bank) { _ in
      #expect(await refusal(room, 1, news) == nil)
      for (owner, isAtItsPart) in [(shop, true), (bank, false), (news, false)] {
        #expect(
          await refusal(room, 2, owner) == .noRoom(asked: 2, .apps, isProjectAtItsPart: isAtItsPart)
        )
      }
    }
  }
  #expect(await refusal(room, appBytesHeldOfAProject, shop) == nil)
  #expect(await refusal(room, appBytesHeldOfAProject, news) == nil)
}

/// A body grows by whole steps as it comes, and gives them all back, one that found no room for its next too.
@Test func aBodyTakesItsRoomByStepsAndGivesThemAllBack() async throws {
  let room = BodyRoom()
  let most = BodyShare.keyed.most
  await #expect(throws: BodyEnd.noRoom(asked: leastBytesHeld, .keyed, isProjectAtItsPart: false)) {
    try await room.holding(leastBytesHeld, of: .keyed) { held in
      try await held.grow(to: leastBytesHeld)
      #expect(held.bytes == leastBytesHeld)
      try await held.grow(to: leastBytesHeld + 1)
      #expect(held.bytes == 2 * leastBytesHeld)
      #expect(await refusal(room, most - 2 * leastBytesHeld, .keyed) == nil)
      #expect(await refusal(room, most - 2 * leastBytesHeld + 1, .keyed) != nil)
      try await held.grow(to: most)
      #expect(held.bytes == most)
      try await held.grow(to: most + 1)
    }
  }
  #expect(await refusal(room, most, .keyed) == nil)
}

@Test func theRoomOfAnAnswerThatFailedIsGivenBack() async throws {
  struct Failed: Error {}
  let room = BodyRoom()
  for owner in [shop, .keyed, .oldFormat] {
    let most = owner == shop ? appBytesHeldOfAProject : owner.share.most
    await #expect(throws: Failed.self) {
      try await room.holding(most, of: owner) { _ in throw Failed() }
    }
    #expect(await refusal(room, most, owner) == nil, "room of \(owner.share.most)")
  }
}

private struct ReaderEnded: Error {}

/// What gave way is in memory until its reader has let go of it, and counts so long: whoever asks for room that it holds waits,
/// the one it gave way to and each that comes after, and one that has room beside it waits for nothing. And a body that gave way
/// says so, whatever its reader threw.
@Test func aBodyThatAsksWaitsUntilTheOneThatGaveWayIsGone() async throws {
  let room = BodyRoom()
  let (began, begin) = AsyncStream.makeStream(of: Void.self)
  let (gone, letGo) = AsyncStream.makeStream(of: Void.self)
  let steps = Mutex<[String]>([])
  let slow = Task {
    try await room.holding(appBytesHeldOfAProject, of: shop, comingOn: aConnection()) { held in
      await held.brought(7)
      begin.finish()
      for await _ in gone {}
      steps.withLock { $0.append("the slow one is gone") }
      throw ReaderEnded()
    }
  }
  for await _ in began {}
  // each asks once the one before it has its room or waits for it
  var asking: [Task<Void, any Error>] = []
  for (number, owner) in [shop, shop, news].enumerated() {
    asking.append(
      Task {
        try await room.holding(leastBytesHeld, of: owner, comingOn: aConnection()) { _ in
          steps.withLock { $0.append(owner == shop ? "shop has room" : "news has room") }
        }
      })
    let isSettled = try await becomesTrue {
      await room.room(of: .apps).waiting + steps.withLock { $0.count } == number + 1
    }
    #expect(isSettled)
  }
  letGo.finish()
  for asker in asking { try await asker.value }
  #expect(
    steps.withLock { $0 }
      == ["news has room", "the slow one is gone", "shop has room", "shop has room"])
  await #expect(throws: BodyEnd.gaveWay(read: 7, .apps, isProjectAtItsPart: true)) {
    try await slow.value
  }
  #expect(await refusal(room, appBytesHeldOfAProject, shop) == nil)
}

/// Where the bodies that still come would not make room enough, none of them ends for it.
@Test func noBodyGivesWayWhereWhatIsWholeLeavesNoRoomEvenSo() async throws {
  let room = BodyRoom()
  try await room.holding(appBytesHeldOfAProject - leastBytesHeld, of: shop) { _ in
    try await room.holding(leastBytesHeld, of: shop, comingOn: aConnection()) { held in
      #expect(
        await refusal(room, leastBytesHeld + 1, shop)
          == .noRoom(asked: leastBytesHeld + 1, .apps, isProjectAtItsPart: true))
      try await held.isWhole()
      #expect(await refusal(room, leastBytesHeld, shop) != nil)
    }
  }
}

/// A gzipped body that is whole asks for the size that it says, which costs its caller nothing: bodies that brought next to nothing
/// lately and those younger than a `paceSpan` give way to it where that makes room enough, and one that goes on never does.
@Test func aWholeBodyThatAsksForMoreEndsNoBodyThatGoesOn() async throws {
  let began = ContinuousClock.now
  let time = Mutex(began)
  let room = BodyRoom(now: { time.withLock { $0 } })
  let (gone, letGo) = AsyncStream.makeStream(of: Void.self)
  // one that brings `headStart` of its `bytes` as it begins and the rest two spans after `began`; its reader ends at `letGo`
  func aBody(_ bytes: Int) async -> Task<Void, any Error> {
    let (isHeld, holds) = AsyncStream.makeStream(of: Void.self)
    let body = Task {
      try await room.holding(leastBytesHeld, of: shop, comingOn: aConnection()) { body in
        await body.brought(headStart)
        time.withLock { $0 = began + paceSpan * 2 }
        await body.brought(bytes - headStart)
        holds.finish()
        for await _ in gone {}
        throw ReaderEnded()
      }
    }
    for await _ in isHeld {}
    return body
  }
  let steady = await aBody(2 * headStart)
  time.withLock { $0 = began }
  let stalled = await aBody(headStart)
  let young = await aBody(1 << 20)
  let answers = Mutex<[BodyEnd?]>([])
  try await room.holding(appBytesHeldOfAProject - 3 * leastBytesHeld, of: shop) { _ in
    // a byte more than the two leave, and as much as they do
    var asking: [Task<Void, Never>] = []
    for (number, bytes) in [2 * leastBytesHeld + 1, 2 * leastBytesHeld].enumerated() {
      asking.append(
        Task {
          let answer = await refusal(room, bytes, shop)
          answers.withLock { $0.append(answer) }
        })
      let isSettled = try await becomesTrue {
        await room.room(of: .apps).waiting + answers.withLock { $0.count } == number + 1
      }
      #expect(isSettled)
    }
    letGo.finish()
    for asker in asking { await asker.value }
  }
  #expect(
    answers.withLock { $0 }
      == [.noRoom(asked: 2 * leastBytesHeld + 1, .apps, isProjectAtItsPart: true), nil])
  for (body, read) in [(stalled, headStart), (young, 1 << 20)] {
    await #expect(throws: BodyEnd.gaveWay(read: read, .apps, isProjectAtItsPart: true)) {
      try await body.value
    }
  }
  await #expect(throws: ReaderEnded.self) { try await steady.value }
}

/// Beside bodies that are whole alone, a body that asks for more has no room, and gives way to nobody.
@Test func aBodyThatAsksBesideWholeOnesAloneIsToldThatThereIsNoRoom() async throws {
  let room = BodyRoom()
  try await room.holding(keyedBytesHeld - leastBytesHeld, of: .keyed) { _ in
    _ = await #expect(
      throws: BodyEnd.noRoom(asked: leastBytesHeld, .keyed, isProjectAtItsPart: false)
    ) {
      try await room.holding(leastBytesHeld, of: .keyed, comingOn: aConnection()) { held in
        try await held.grow(to: 2 * leastBytesHeld)
      }
    }
  }
}

/// A body that asks for more is the one that gives way where it is the slowest.
@Test func theBodyThatAsksGivesWayWhereItIsTheSlowest() async throws {
  let room = BodyRoom()
  await #expect(throws: BodyEnd.gaveWay(read: 1, .apps, isProjectAtItsPart: true)) {
    try await room.holding(leastBytesHeld, of: shop, comingOn: aConnection()) { slow in
      await slow.brought(1)
      try await room.holding(
        appBytesHeldOfAProject - leastBytesHeld, of: shop, comingOn: aConnection()
      ) { fast in
        await fast.brought(1 << 20)
        try await slow.grow(to: leastBytesHeld + 1)
      }
    }
  }
}

/// Each share has room for three batches at their limit, and so for those of more than one caller. A project's part of
/// the apps' has it for two, by which none of them is the greater half of it, and leaves it for one of another project's. The calls with a key have it too for the longest body of each kind.
@Test func aShareHasRoomForTheLongestBody() {
  for share in [BodyShare.apps, .keyed] { #expect(share.most / batchLimitBytes == 3) }
  #expect(appBytesHeldOfAProject >= 2 * batchLimitBytes)
  #expect(appBytesHeld - appBytesHeldOfAProject >= batchLimitBytes)
  #expect(BodyShare.keyed.most >= max(agentCallLimitBytes, registrationLimitBytes))
}

/// The bodies that the shares read at once, the uploads, and the calls of `/health` that wait for the writer, leave connections for what has no body.
@Test func theBodiesReadAtOnceHoldFewerConnectionsThanThereAre() {
  let shares = [BodyShare.apps, .keyed, .oldFormat]
  let bodies = shares.map(\.most).reduce(0, +) / leastBytesHeld
  let places = maxConnections - placesKept
  #expect(bodies + mostUploads + mostWaitingForHealth < places, "\(bodies)")
}
