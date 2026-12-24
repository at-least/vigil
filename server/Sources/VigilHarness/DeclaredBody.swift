import Foundation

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

  /// Runs `body` while a POST that declares a body of `length` bytes, and sends none of it, is under way at the server, as
  /// one over a slow line is. A GET is sent before it in the same bytes, and answered before `body` runs: the server then
  /// has the POST's head too.
  public func whilePosting<T>(
    _ path: String, declaringBytes length: Int, headers: [(name: String, value: String)],
    _ body: () async throws -> T
  ) async throws -> T {
    let lines = headers.map { "\($0.name): \($0.value)\r\n" }.joined()
    let connection = try connected(toPort: port)
    defer { close(connection) }
    let status = try statusAnswered(
      toHead: Array(
        ("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
          + "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(length)\r\n\(lines)\r\n")
          .utf8),
      on: connection)
    guard status == 200 else {
      throw HarnessError(description: "/health answered \(status) before the POST to \(path)")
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

  private var port: Int {
    get throws {
      guard let port = url.port else {
        throw HarnessError(description: "\(url.absoluteString) names no port")
      }
      return port
    }
  }
}

/// A connection to the port of this machine, which the caller closes.
private func connected(toPort port: Int) throws -> Int32 {
  #if canImport(Glibc)
    let stream = Int32(SOCK_STREAM.rawValue)
  #else
    let stream = SOCK_STREAM
  #endif
  let connection = socket(AF_INET, stream, 0)
  guard connection >= 0 else {
    throw HarnessError(description: "no socket to port \(port)")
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
private func statusAnswered(toHead head: [UInt8], on connection: Int32) throws -> Int {
  let asked = String(decoding: head.prefix(80), as: UTF8.self)
  guard head.withUnsafeBytes({ unsafe send(connection, $0.baseAddress, $0.count, 0) }) == head.count
  else {
    throw HarnessError(description: "the request's head was not sent")
  }
  var received: [UInt8] = []
  var buffer = [UInt8](repeating: 0, count: 4_096)
  while !received.contains(UInt8(ascii: "\n")) {
    let count = unsafe recv(connection, &buffer, buffer.count, 0)
    guard count >= 0 else {
      throw HarnessError(
        description:
          unsafe "no answer to the head \(asked) within \(hangLimit), or its read failed: \(String(cString: strerror(errno)))"
      )
    }
    guard count > 0 else {
      throw HarnessError(description: "the connection ended before an answer to the head \(asked)")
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
