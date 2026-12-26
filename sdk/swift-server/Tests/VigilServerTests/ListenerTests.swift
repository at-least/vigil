import Foundation
import Testing

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// A listener that a test has stopped keeps no port and no thread, and counts nothing for what woke its thread.
@Test(arguments: [false, true]) func aStoppedListenerTakesNoConnection(hangsUp: Bool) async throws {
  let listener = try Listener([], hangsUp: hangsUp)
  // as another test's process, which runs on
  let process = try startSleep()
  defer {
    kill(process, SIGKILL)
    waitpid(process, nil, 0)
  }
  listener.stop()
  // one connection alone, after the whole second: one made sooner would itself wake an `accept` that still waits
  try await Task.sleep(for: .seconds(1))
  #expect(connectionError(to: listener.port) == ECONNREFUSED)
  #expect(listener.hangUps == 0)
  #expect(listener.requests == [])
}

/// A process with every descriptor of this one that is not closed as it starts: Foundation's own closes them all.
private func startSleep() throws -> pid_t {
  var process: pid_t = 0
  var arguments: [UnsafeMutablePointer<CChar>?] = unsafe [strdup("sleep"), strdup("30"), nil]
  defer { for unsafe argument in unsafe arguments { unsafe free(argument) } }
  let status = unsafe posix_spawn(&process, "/bin/sleep", nil, nil, &arguments, nil)
  guard status == 0 else { throw ListenerError(call: "posix_spawn", code: status) }
  return process
}
