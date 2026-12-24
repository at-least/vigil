import Domain
import Testing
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
        == .noRoom(asked: 2, owner.share, isProjectAtItsHalf: false))
    for other in [shop, .keyed, .oldFormat] where other != owner {
      #expect(await refusal(room, leastBytesHeld, other) == nil, "\(other)")
    }
  }
  #expect(await refusal(room, most, owner) == nil)
}

/// Whoever has the key of one app shuts out that project's apps, and it takes two to shut out all.
@Test func oneProjectsAppsHoldHalfOfTheirShareAndNoByteMore() async throws {
  let room = BodyRoom()
  try await room.holding(appBytesHeldOfAProject - 1, of: shop) { _ in
    #expect(await refusal(room, 1, shop) == nil)
    #expect(
      await refusal(room, 2, shop) == .noRoom(asked: 2, .apps, isProjectAtItsHalf: true))
    try await room.holding(appBytesHeldOfAProject, of: bank) { _ in
      #expect(await refusal(room, 1, news) == nil)
      // the share is full: no project's apps have room, those of one at its half neither
      for owner in [shop, bank, news] {
        #expect(
          await refusal(room, 2, owner) == .noRoom(asked: 2, .apps, isProjectAtItsHalf: false))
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
  await #expect(throws: BodyEnd.noRoom(asked: leastBytesHeld, .keyed, isProjectAtItsHalf: false)) {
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

/// Each share has room for one body at the least at every limit that is read in it, gzipped and inflated, and so has the
/// part of one project's apps.
@Test func aShareHasRoomForTheLongestBody() {
  #expect(appBytesHeldOfAProject >= 2 * batchLimitBytes)
  #expect(
    BodyShare.keyed.most >= max(2 * batchLimitBytes, agentCallLimitBytes, registrationLimitBytes))
}

/// The bodies that the shares read at once, the uploads, and the calls of `/health` that wait for the writer, leave connections for what has no body.
@Test func theBodiesReadAtOnceHoldFewerConnectionsThanThereAre() {
  let shares = [BodyShare.apps, .keyed, .oldFormat]
  let bodies = shares.map(\.most).reduce(0, +) / leastBytesHeld
  #expect(bodies + mostUploads + mostWaitingForHealth < maxConnections, "\(bodies)")
}
