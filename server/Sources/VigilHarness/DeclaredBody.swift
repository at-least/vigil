public import Foundation
import Synchronization

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

extension Server {
  /// Sends a POST's head that declares a body of `length` bytes and sends none of it, and answers the status the
  /// server gives before it reads any: what a limit on a declared length is asked with, without sending the bytes.
  public func statusOfPost(
    _ path: String, declaringBytes length: Int, headers: [(name: String, value: String)]
  ) throws -> Int {
    try status(
      ofHead: "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(length)\r\n"
        + headers.map { "\($0.name): \($0.value)\r\n" }.joined() + "\r\n")
  }

  /// The status that a POST is answered whose body is `chunk`, `count` times, each sent as a chunk of its own: it declares no
  /// length. The answer may come before the last of them is sent.
  public func statusOfPost(
    _ path: String, headers: [(name: String, value: String)], inChunksOf chunk: Data, count: Int
  ) throws -> Int {
    let connection = try connected(toPort: port)
    defer { close(connection) }
    let lines = headers.map { "\($0.name): \($0.value)\r\n" }.joined()
    try sendWhole(
      Array(
        "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\(lines)\r\n"
          .utf8),
      on: connection)
    let framed =
      Array("\(String(chunk.count, radix: 16))\r\n".utf8) + Array(chunk) + Array("\r\n".utf8)
    for _ in 0..<count {
      try sendWhole(framed, on: connection)
    }
    return try statusAnswered(toHead: Array("0\r\n\r\n".utf8), on: connection)
  }

  /// Runs `body` while `count` POSTs that each declare a body of `length` bytes, and send `beginning` alone of it, are under
  /// way at the server, as ones over a slow line are; each ends in the midst of its body once `body` returns, which runs on
  /// threads of its own. A GET is sent before each in the same bytes, and answered before `body` runs: the server then has the
  /// POST's head too.
  ///
  /// The server ends a body that brings too little within its `bodyStretch` (server/Sources/HTTP/Connections.swift). With
  /// `fedUpTo`, each brings what is asked for until it has sent that many bytes, less than it declares.
  public func whilePosting<T>(
    _ path: String, declaringBytes length: Int, headers: [(name: String, value: String)],
    sending beginning: Data = Data(), fedUpTo most: Int = 0, count: Int = 1,
    _ body: () async throws -> T
  ) async throws -> T {
    let lines = headers.map { "\($0.name): \($0.value)\r\n" }.joined()
    let post = Array(
      ("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        + "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(length)\r\n\(lines)\r\n")
        .utf8)
    let posts = HeldPosts(fedUpTo: most)
    defer { posts.end() }
    for _ in 0..<count {
      let connection = try connected(toPort: port)
      do {
        let status = try statusAnswered(toHead: post, on: connection)
        guard status == 200 else {
          throw HarnessError(description: "/health answered \(status) before the POST to \(path)")
        }
        try sendWhole(Array(beginning), on: connection)
      } catch {
        close(connection)
        throw error
      }
      posts.hold(connection, sent: beginning.count)
    }
    return try await onThreadsOfItsOwn(body)
  }

  /// Sends `count` POSTs of `body` on a connection each, the last byte of each once all the others are sent, and answers each
  /// one's status: they are all under way at once, however fast the server is, where `send`'s client takes a few connections
  /// at a time. The bodies go in turns of a part each, so none is silent while another's is sent whole, as the server ends a
  /// body that brings nothing. Each has the next of
  /// `headers`, whose first comes after its last. One whose connection the server closed before its answer was read has nil.
  /// `beforeTheLastBytes` runs once the rest of each body is sent.
  public func statuses(
    ofPostsAtOnce count: Int, _ path: String, headers: [[(name: String, value: String)]],
    body: Data,
    beforeTheLastBytes: () async throws -> Void = {}
  ) async throws -> [Int?] {
    let heads = headers.map { headers in
      "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(body.count)\r\n"
        + headers.map { "\($0.name): \($0.value)\r\n" }.joined() + "\r\n"
    }
    var connections: [Int32] = []
    defer {
      for connection in connections {
        close(connection)
      }
    }
    for number in 0..<count {
      let connection = try connected(toPort: port)
      connections.append(connection)
      try sendWhole(Array(heads[number % heads.count].utf8), on: connection)
    }
    let (most, last) = (Array(body.dropLast()), Array(body.suffix(1)))
    let turn = 1 << 20
    // one that the server closed takes no more, and its answer, where that came, is read below
    for sent in stride(from: 0, to: most.count, by: turn) {
      let part = Array(most[sent...].prefix(turn))
      for connection in connections { _ = try unlessClosed { try sendWhole(part, on: connection) } }
    }
    try await beforeTheLastBytes()
    for connection in connections { _ = try unlessClosed { try sendWhole(last, on: connection) } }
    return try connections.map { connection in
      try unlessClosed { try statusAnswered(toHead: [], on: connection) }
    }
  }

  /// Runs `body` with `count` connections open to the server that each sent `beginning`, nothing where it is left out, and
  /// read no answer.
  public func withSilentConnections<T>(
    _ count: Int, sending beginning: String = "", _ body: () async throws -> T
  ) async throws -> T {
    var connections: [Int32] = []
    defer {
      for connection in connections {
        close(connection)
      }
    }
    for _ in 0..<count {
      let connection = try connected(toPort: port)
      connections.append(connection)
      try sendWhole(Array(beginning.utf8), on: connection)
    }
    return try await body()
  }

  /// Sends a request's head as it is written, the blank line that ends it too, and answers the status: what a client of
  /// this language refuses to send, as a path that is not ASCII, a stranger's may.
  public func status(ofHead head: String) throws -> Int {
    let connection = try connected(toPort: port)
    defer { close(connection) }
    return try statusAnswered(toHead: Array(head.utf8), on: connection)
  }

  /// Sends `beginning` on a connection of its own and closes it.
  public func cutOff(after beginning: String) throws {
    let connection = try connected(toPort: port)
    defer { close(connection) }
    try sendWhole(Array(beginning.utf8), on: connection)
  }

  public var port: Int {
    get throws {
      guard let port = url.port else {
        throw HarnessError(description: "\(url.absoluteString) names no port")
      }
      return port
    }
  }
}

/// What a body that is held is fed at once, and how often: more than the server asks of one for a `bodyStretch`, 15 KiB in
/// 15 s, at least once in each, though the thread come seconds late.
private let feed = [UInt8](repeating: UInt8(ascii: " "), count: 16 << 10)
private let feedEvery: Duration = .seconds(10)

/// The connections of POSTs in the midst of their bodies, fed by a thread of its own until they are ended. A lock, as that thread
/// waits for no task.
private final class HeldPosts: Sendable {
  private struct State {
    var connections: [(connection: Int32, sent: Int)] = []
    var isEnded = false
  }

  private let state = Mutex(State())

  init(fedUpTo most: Int) {
    guard most > 0 else { return }
    Thread.detachNewThread { [self] in
      while feedEach(upTo: most) {
        Thread.sleep(forTimeInterval: Double(feedEvery.components.seconds))
      }
    }
  }

  func hold(_ connection: Int32, sent: Int) {
    state.withLock { $0.connections.append((connection, sent)) }
  }

  func end() {
    state.withLock { state in
      for (connection, _) in state.connections { close(connection) }
      state = State(isEnded: true)
    }
  }

  /// Feeds each that has not sent `most` bytes, and answers whether they are held still. One that the server has ended or refused
  /// takes nothing, and is passed over: `MSG_NOSIGNAL` has such a write fail, and not end this process.
  private func feedEach(upTo most: Int) -> Bool {
    state.withLock { state in
      for index in state.connections.indices {
        let (connection, sent) = state.connections[index]
        let part = feed.prefix(max(0, most - sent))
        guard !part.isEmpty else { continue }
        let count = part.withUnsafeBytes {
          unsafe send(
            connection, $0.baseAddress, $0.count, Int32(MSG_DONTWAIT) | Int32(MSG_NOSIGNAL))
        }
        state.connections[index].sent += max(0, count)
      }
      return !state.isEnded
    }
  }
}

/// `Server.status(ofHead:)` of whatever listens on the port of this machine. `head` may go on with a body.
public func status(ofHead head: String, toPort port: Int) throws -> Int {
  let connection = try connected(toPort: port)
  defer { close(connection) }
  return try statusAnswered(toHead: Array(head.utf8), on: connection)
}

/// Sends the head of a request to the port of this machine, and resets the connection once `isHeard` returns: neither side keeps a
/// half of it, as after a close that leaves nothing to be taken.
public func reset(ofHead head: String, toPort port: Int, once isHeard: () async -> Void)
  async throws
{
  let connection = try connected(toPort: port)
  defer { close(connection) }
  try sendWhole(Array(head.utf8), on: connection)
  await isHeard()
  var atOnce = linger(l_onoff: 1, l_linger: 0)
  unsafe setsockopt(
    connection, SOL_SOCKET, SO_LINGER, &atOnce, socklen_t(MemoryLayout<linger>.size))
}

/// The server closed the connection before all was sent, or before an answer came.
struct ServerClosed: Error, CustomStringConvertible {
  var description: String
}

/// What `body` answers, nil where the server closed its connection.
private func unlessClosed<T>(_ body: () throws -> T) throws -> T? {
  do {
    return try body()
  } catch is ServerClosed {
    return nil
  }
}

/// `ServerClosed` of a call on a socket that failed so, else the harness's own error.
private func failure(_ description: String) -> any Error {
  [EPIPE, ECONNRESET].contains(errno)
    ? ServerClosed(description: description) : HarnessError(description: description)
}

/// A connection to the port of this machine, which the caller closes.
/// `receiving` is the size asked for its receive buffer, the system's own where it is nil.
func connected(toPort port: Int, receiving buffer: Int32? = nil) throws -> Int32 {
  #if canImport(Glibc)
    let stream = Int32(SOCK_STREAM.rawValue)
  #else
    let stream = SOCK_STREAM
  #endif
  let connection = socket(AF_INET, stream, 0)
  guard connection >= 0 else {
    throw HarnessError(description: "no socket to port \(port)")
  }
  if var buffer {
    // before it connects, as the window that the other side is told then is never taken back
    unsafe setsockopt(
      connection, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
  }
  var address = sockaddr_in()
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = unsafe inet_addr("127.0.0.1")
  address.sin_port = UInt16(port).bigEndian
  let connected = withUnsafePointer(to: &address) { pointer in
    unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
      unsafe connect(connection, target, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
    }
  }
  guard connected else {
    close(connection)
    throw HarnessError(description: "port \(port) took no connection")
  }
  // an answer that never comes fails the test at this bound instead of holding it
  var bound = timeval(tv_sec: numericCast(hangLimit.components.seconds), tv_usec: 0)
  unsafe setsockopt(
    connection, SOL_SOCKET, SO_RCVTIMEO, &bound, socklen_t(MemoryLayout<timeval>.size))
  return connection
}

// a free function: inside Server, `send` is its own method and not the C library's
func sendWhole(_ bytes: [UInt8], on connection: Int32) throws {
  var sent = 0
  while sent < bytes.count {
    let count = bytes.withUnsafeBytes { all in
      let rest = unsafe UnsafeRawBufferPointer(rebasing: all[sent...])
      return unsafe send(connection, rest.baseAddress, rest.count, Int32(MSG_NOSIGNAL))
    }
    guard count > 0 else {
      throw failure(
        unsafe "\(sent) of \(bytes.count) bytes were sent: \(String(cString: strerror(errno)))")
    }
    sent += count
  }
}

func statusAnswered(toHead head: [UInt8], on connection: Int32) throws -> Int {
  let asked = String(decoding: head.prefix(80), as: UTF8.self)
  try sendWhole(head, on: connection)
  var received: [UInt8] = []
  var buffer = [UInt8](repeating: 0, count: 4_096)
  while !received.contains(UInt8(ascii: "\n")) {
    let count = unsafe recv(connection, &buffer, buffer.count, 0)
    guard count >= 0 else {
      throw failure(
        unsafe "no answer to the head \(asked) within \(hangLimit), or its read failed: \(String(cString: strerror(errno)))"
      )
    }
    guard count > 0 else {
      throw ServerClosed(description: "the connection ended before an answer to the head \(asked)")
    }
    received += buffer[..<count]
  }
  // "HTTP/1.1 400 Bad Request"
  let words = String(decoding: received, as: UTF8.self).split(separator: " ")
  guard words.count > 1, let status = Int(words[1]) else {
    throw HarnessError(description: "no status in the answer to the head \(asked)")
  }
  return status
}
