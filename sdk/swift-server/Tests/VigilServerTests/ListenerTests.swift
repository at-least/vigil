import Foundation
import Testing

/// A listener that a test has stopped keeps no port and no thread, and counts nothing for what woke its thread.
@Test(arguments: [false, true]) func aStoppedListenerTakesNoConnection(hangsUp: Bool) async throws {
  let listener = try Listener([], hangsUp: hangsUp)
  listener.stop()
  // one connection alone, after the whole second: one made sooner would itself wake an `accept` that still waits
  try await Task.sleep(for: .seconds(1))
  #expect(connectionError(to: listener.port) == ECONNREFUSED)
  #expect(listener.hangUps == 0)
  #expect(listener.requests == [])
}
