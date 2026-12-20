#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// sd_notify(3)'s protocol: a datagram of `KEY=value` lines to the socket NOTIFY_SOCKET names (a path, or an abstract
/// name after `@`); `READY=1` once serve listens, `WATCHDOG=1` each time the passes complete, which systemd's
/// WatchdogSec waits for.
struct SystemdNotifier: Sendable {
  let socketName: String

  /// Why the socket did not take a state.
  struct NotTaken: Error {
    var reason: String
  }

  /// Sends `state`, throwing why where the socket did not take it.
  func send(_ state: String) throws(NotTaken) {
    #if canImport(Glibc)
      let datagram = Int32(SOCK_DGRAM.rawValue)
    #else
      let datagram = SOCK_DGRAM
    #endif
    let socket = socket(AF_UNIX, datagram, 0)
    guard socket >= 0 else {
      throw NotTaken(reason: "no socket could be made: \(errorWords(errno))")
    }
    defer { close(socket) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    var path = Array(socketName.utf8)
    if path.first == UInt8(ascii: "@") {
      path[0] = 0
    }
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard !path.isEmpty, path.count < capacity,
      let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)
    else {
      throw NotTaken(
        reason: "a socket's name is 1 to \(capacity - 1) bytes, and this one is \(path.count)")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      unsafe buffer.copyBytes(from: path)
    }
    let length = socklen_t(pathOffset + path.count)
    let bytes = Array(state.utf8)
    let sent = withUnsafePointer(to: &address) { pointer in
      unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
        unsafe sendto(socket, bytes, bytes.count, 0, target, length)
      }
    }
    guard sent >= 0 else { throw NotTaken(reason: errorWords(errno)) }
    guard sent == bytes.count else {
      throw NotTaken(reason: "it took \(sent) of \(bytes.count) bytes")
    }
  }
}

func errorWords(_ code: Int32) -> String {
  unsafe "\(String(cString: strerror(code))) (errno \(code))"
}
