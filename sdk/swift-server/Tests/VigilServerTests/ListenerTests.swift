import Foundation
import Testing

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// A listener that a test has stopped keeps no port, from the moment `stop` returns, and counts nothing for what woke its thread.
///
/// Each case is a process of its own, whose one listener has its socket marked before the `sleep` starts: in the tests' own process
/// that `sleep` would have the socket of any other listener that is opened meanwhile, on macOS (`openSocket`), and hold its port open.
@Test(arguments: [false, true]) func aStoppedListenerTakesNoConnection(hangsUp: Bool) async {
  await #expect(processExitsWith: .success) { [hangsUp] in
    let listener = try Listener([], hangsUp: hangsUp)
    // a process that runs on: one that had the socket would hold the port open
    let process = try startSleep()
    defer {
      kill(process, SIGKILL)
      waitpid(process, nil, 0)
    }
    listener.stop()
    #expect(connectionError(to: listener.port) == ECONNREFUSED)
    #expect(listener.hangUps == 0)
    #expect(listener.requests == [])
  }
}

#if os(Linux)
  /// A process that another test starts holds a copy of every descriptor until it runs its program, which closes them: so what
  /// `stop` ends is the listening, whoever holds the socket still. macOS starts a process with no such copy.
  @Test func aStoppedListenerTakesNoConnectionWhileACopyOfItsSocketIsHeld() throws {
    let listener = try Listener([])
    let copy = dup(try listeningSocket(at: listener.port))
    defer { close(copy) }
    listener.stop()
    #expect(connectionError(to: listener.port) == ECONNREFUSED)
  }

  /// This process's descriptor of the socket that listens at `port`.
  private func listeningSocket(at port: UInt16) throws -> Int32 {
    for name in try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd") {
      guard let descriptor = Int32(name) else { continue }
      var address = sockaddr_in()
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let status = withUnsafeMutablePointer(to: &address) { pointer in
        unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          unsafe getsockname(descriptor, $0, &length)
        }
      }
      if status == 0, address.sin_family == sa_family_t(AF_INET),
        UInt16(bigEndian: address.sin_port) == port
      {
        return descriptor
      }
    }
    throw ListenerError(call: "no descriptor listens at \(port)", code: 0)
  }
#endif

/// A process with every descriptor of this one that is not marked to be closed as it starts: Foundation's `Process` and the
/// processes of `#expect(processExitsWith:)` get none on macOS, marked or not. So it is started only in a process that opens no
/// socket meanwhile, and never in the tests' own.
private func startSleep() throws -> pid_t {
  var process: pid_t = 0
  var arguments: [UnsafeMutablePointer<CChar>?] = unsafe [strdup("sleep"), strdup("30"), nil]
  defer { for unsafe argument in unsafe arguments { unsafe free(argument) } }
  let status = unsafe posix_spawn(&process, "/bin/sleep", nil, nil, &arguments, nil)
  guard status == 0 else { throw ListenerError(call: "posix_spawn", code: status) }
  return process
}
