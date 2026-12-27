import Foundation
import Synchronization
import Testing

@testable import VigilHarness

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// The body's own stop and the one behind it are both answered: the first closes the socket, and the second returns at once.
@Test func aNotifySocketKeepsEachStateAndIsStoppedTwice() async throws {
  try await withFolder { folder in
    let notify = try FakeNotifySocket(path: folder.appending(path: "n").path)
    let receiver = Thread { notify.receive() }
    receiver.start()
    let stopped = Mutex(0)
    // a failure before the body's own stop ends the thread and the socket too; behind one that returned, a second that never
    // does would hang here and hide what the test says of it
    defer { if stopped.withLock({ $0 }) == 0 { notify.stop() } }
    let states = ["READY=1", "WATCHDOG=1", "STOPPING=1"]
    for state in states { try send(state, to: notify.path) }
    let isTaken = try await becomesTrue { notify.taken == states }
    #expect(isTaken, "\(notify.taken)")
    let stopping = Thread {
      for _ in 0..<2 {
        notify.stop()
        stopped.withLock { $0 += 1 }
      }
    }
    stopping.start()
    let haveReturned = try await becomesTrue { stopped.withLock { $0 } == 2 }
    #expect(haveReturned, "a second stop of the notify socket did not return")
  }
}

/// Sends `state` to the datagram socket at `path`, as a server does by `NOTIFY_SOCKET`.
private func send(_ state: String, to path: String) throws {
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  withUnsafeMutableBytes(of: &address.sun_path) { unsafe $0.copyBytes(from: Array(path.utf8)) }
  #if canImport(Glibc)
    let datagram = Int32(SOCK_DGRAM.rawValue)
  #else
    let datagram = SOCK_DGRAM
  #endif
  let client = socket(AF_UNIX, datagram, 0)
  defer { close(client) }
  let bytes = Array(state.utf8)
  let sent = withUnsafePointer(to: &address) { pointer in
    unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      unsafe sendto(client, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  guard sent == bytes.count else {
    throw HarnessError(
      description: unsafe "\(state) was not sent to \(path): \(String(cString: strerror(errno)))")
  }
}
