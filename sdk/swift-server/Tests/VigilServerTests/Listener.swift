import Dispatch
import Foundation
import Synchronization

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

struct ListenerError: Error {
  var call: String
  var code = errno
}

/// A port of this machine's that answers each connection's one request by what a test scripts, byte for byte: what a
/// server that hangs, or a proxy, may send and no HTTP library would.
///
/// The tests of the apps' Swift SDK compile this file too, by a link in sdk/swift/Tests/VigilSDKTests.
final class Listener: Sendable {
  /// What a connection is sent, and what comes of it then.
  struct Answer: Sendable {
    enum After: Sendable {
      case closes
      /// It stays open, and nothing more comes.
      case isSilent
      /// It stays open, and a byte more comes every few milliseconds.
      case trickles
    }
    var text: String
    var after = After.closes
    /// Whether it is written as the request's head was read, with nothing read of the body then or later, as a proxy does
    /// that refuses at once. A connection that then closes is reset, as bytes of the request are left in it.
    var isBeforeTheBody = false

    /// A whole answer.
    static func whole(_ status: String, headers: [String] = [], body: String = "") -> Answer {
      let head = ["HTTP/1.1 \(status)", "Content-Length: \(body.utf8.count)", "Connection: close"]
      return Answer(text: (head + headers + ["", body]).joined(separator: "\r\n"))
    }
  }

  private struct State {
    var answers: [Answer]
    var requests: [String] = []
    var bodies: [String] = []
    var headsWritten = 0
    var hangUps = 0
    var isStopped = false
  }

  let port: UInt16
  private let socket: Int32
  private let hangsUp: Bool
  private let state: Mutex<State>
  /// Left once `serve` has closed the socket.
  private let serving = DispatchGroup()

  var url: URL {
    get throws {
      guard let url = URL(string: "http://127.0.0.1:\(port)") else {
        throw ListenerError(call: "URL")
      }
      return url
    }
  }
  /// Each request's head, in the order they came.
  var requests: [String] { state.withLock { $0.requests } }
  /// Each request's body, in the same order.
  var bodies: [String] { state.withLock { $0.bodies } }

  /// How many answers were written. One whose connection then stays open counts once its text is written.
  var headsWritten: Int { state.withLock { $0.headsWritten } }

  /// How many connections were ended as they came.
  var hangUps: Int { state.withLock { $0.hangUps } }

  /// The first connection gets the first of `answers`, and one past the last is closed with none. One that `hangsUp` ends
  /// each connection as it comes, with nothing read of it.
  init(_ answers: [Answer], hangsUp: Bool = false) throws {
    // a client that hung up is a write that fails, and no end of the process
    signal(SIGPIPE, SIG_IGN)
    let socket = openSocket()
    guard socket >= 0 else { throw ListenerError(call: "socket") }
    // port 0: the system picks one that is free
    var address = thisMachine(port: 0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let isBound = withUnsafeMutablePointer(to: &address) { pointer in
      unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        unsafe bind(socket, $0, length) == 0 && listen(socket, 16) == 0
          && getsockname(socket, $0, &length) == 0
      }
    }
    guard isBound else {
      let error = ListenerError(call: "bind, listen or getsockname")
      close(socket)
      throw error
    }
    self.socket = socket
    self.hangsUp = hangsUp
    port = UInt16(bigEndian: address.sin_port)
    state = Mutex(State(answers: answers))
    serving.enter()
    Thread.detachNewThread { [self] in
      serve()
      // a process that another test starts holds the socket too until it runs its program, and `close` alone leaves it listening
      // there. An error is no matter: macOS may give one, and has no such copy
      _ = shutdown(socket, Int32(SHUT_RDWR))
      close(socket)
      serving.leave()
    }
  }

  /// Takes no connection more, and lets those that stay open go. The port is closed once it returns.
  func stop() {
    let wasStopped = state.withLock {
      defer { $0.isStopped = true }
      return $0.isStopped
    }
    // the port may be another's by now
    if !wasStopped {
      // wakes the `accept` that waits, on each system: on macOS `shutdown` of a listening socket may leave it waiting. An
      // error is no matter, as nothing waits then
      _ = connectionError(to: port)
    }
    serving.wait()
  }

  /// Takes connections until it is stopped.
  private func serve() {
    while true {
      let connection = accept(socket, nil, nil)
      guard connection >= 0 else { return }
      if state.withLock({ $0.isStopped }) {
        close(connection)
        return
      }
      if hangsUp {
        state.withLock { $0.hangUps += 1 }
        close(connection)
        continue
      }
      Thread.detachNewThread { [self] in
        answer(connection)
        close(connection)
      }
    }
  }

  private func answer(_ connection: Int32) {
    var received = Data()
    let head = readHead(connection, &received)
    let answer = state.withLock { $0.answers.isEmpty ? nil : $0.answers.removeFirst() }
    if answer?.isBeforeTheBody != true { readBody(connection, &received, to: bodyLength(head)) }
    state.withLock {
      $0.requests.append(head)
      $0.bodies.append(String(decoding: received, as: UTF8.self))
    }
    guard let answer, write(answer.text, to: connection) else { return }
    state.withLock { $0.headsWritten += 1 }
    while answer.after != .closes, !state.withLock({ $0.isStopped }) {
      Thread.sleep(forTimeInterval: 0.005)
      if answer.after == .trickles, !write("x", to: connection) { return }
    }
  }

  /// Answers the request's head, and leaves in `received` what came of the body with it: what came at all is the head where
  /// the connection ended before the head did.
  private func readHead(_ connection: Int32, _ received: inout Data) -> String {
    while true {
      if let end = received.firstRange(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: received[..<end.lowerBound], as: UTF8.self)
        received = Data(received[end.upperBound...])
        return head
      }
      guard receive(connection, &received) else {
        defer { received = Data() }
        return String(decoding: received, as: UTF8.self)
      }
    }
  }

  /// Reads until `received` has `length` bytes, or the connection ends.
  private func readBody(_ connection: Int32, _ received: inout Data, to length: Int) {
    while received.count < length, receive(connection, &received) {}
  }

  private func receive(_ connection: Int32, _ received: inout Data) -> Bool {
    var buffer = [UInt8](repeating: 0, count: 65_536)
    let count = unsafe recv(connection, &buffer, buffer.count, 0)
    guard count > 0 else { return false }
    received += buffer[..<count]
    return true
  }

  private func bodyLength(_ head: String) -> Int {
    head.lowercased().split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
      .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
  }

  private func write(_ text: String, to connection: Int32) -> Bool {
    let bytes = Array(text.utf8)
    return bytes.withUnsafeBytes { unsafe send(connection, $0.baseAddress, $0.count, 0) }
      == bytes.count
  }
}

/// Connects to `port` of this machine and closes the connection at once. Answers the system's error where that failed, nil
/// where it did not.
func connectionError(to port: UInt16) -> Int32? {
  let connection = openSocket()
  guard connection >= 0 else { return errno }
  defer { close(connection) }
  var address = thisMachine(port: port)
  let status = withUnsafePointer(to: &address) { pointer in
    unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      unsafe connect(connection, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  return status == 0 ? nil : errno
}

private func thisMachine(port: UInt16) -> sockaddr_in {
  var address = sockaddr_in()
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = unsafe inet_addr("127.0.0.1")
  address.sin_port = port.bigEndian
  return address
}

/// A socket that is closed in a process started once this returned, which would else hold the port open for as long as it runs. macOS
/// has no way to open one so: a process that is started between the two calls there, and is given every descriptor that is not
/// marked, has it. So a test starts such a process only where no other test opens a socket (`startSleep`).
// free: inside Listener, `socket` is its own property and not the C library's function
private func openSocket() -> Int32 {
  #if canImport(Glibc)
    return socket(AF_INET, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
  #else
    let opened = socket(AF_INET, SOCK_STREAM, 0)
    _ = fcntl(opened, F_SETFD, FD_CLOEXEC)
    return opened
  #endif
}
