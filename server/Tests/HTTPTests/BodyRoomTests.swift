import Testing
import VigilWire

@testable import HTTP

/// A body that was read past its room, or refused one, as `holding` tells it.
private func taken(_ room: BodyRoom, _ bytes: Int, _ share: BodyShare) async -> BodyEnd? {
  do {
    try await room.holding(bytes, of: share) {}
    return nil
  } catch {
    return error as? BodyEnd
  }
}

@Test func aShareHoldsItsMostAndNoByteMoreAndTheOtherItsOwn() async throws {
  let room = BodyRoom()
  try await room.holding(BodyShare.apps.most - 1, of: .apps) {
    #expect(await taken(room, 1, .apps) == nil)
    #expect(await taken(room, 2, .apps) == .noRoom(asked: 2, .apps))
    #expect(await taken(room, BodyShare.keyed.most, .keyed) == nil)
  }
  #expect(await taken(room, BodyShare.apps.most, .apps) == nil)
}

@Test func theRoomOfAnAnswerThatFailedIsGivenBack() async throws {
  struct Failed: Error {}
  let room = BodyRoom()
  await #expect(throws: Failed.self) {
    try await room.holding(BodyShare.keyed.most, of: .keyed) { throw Failed() }
  }
  #expect(await taken(room, BodyShare.keyed.most, .keyed) == nil)
}

/// Each share holds at the least one body at every limit that is read in it, gzipped and inflated.
@Test func aShareHasRoomForTheLongestBody() {
  #expect(BodyShare.apps.most >= 2 * batchLimitBytes)
  #expect(
    BodyShare.keyed.most >= max(2 * batchLimitBytes, agentCallLimitBytes, registrationLimitBytes))
}

/// The bodies that both shares read at once leave connections for `/health` and for what has no body.
@Test func theBodiesReadAtOnceHoldFewerConnectionsThanThereAre() {
  let bodies = (BodyShare.apps.most + BodyShare.keyed.most) / leastBytesHeld
  #expect(bodies < maxConnections, "\(bodies)")
}
