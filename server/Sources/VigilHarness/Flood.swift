import Dispatch
public import Foundation
import Synchronization

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// How the calls of a flood go on once each has sent its head and what its body begins with.
public enum FloodOfBodies: Sendable, CaseIterable {
  /// They send no more.
  case silent
  /// Each brings a quarter more than the 1 KiB a second that the server asks of a body at the least
  /// (`leastBodyBytesPerSecond` in server/Sources/HTTP/Connections.swift).
  case trickling
  /// They send no more, and for each that the server ends or answers another is sent at once. Where what they began with is their
  /// whole body, the flood ends once the server has answered the last of them.
  case sentAnew
}

extension Server {
  /// Runs `body` while `count` POSTs, each with the next of `headers`, go on, as many as the server does not end: each has sent
  /// `beginning` of a body of `length` bytes. It runs once each was sent. No more than `mostSentAnew` in a second are sent anew, and
  /// `eachSecond` runs before the first of a second's.
  public func whileFlooded<T>(
    _ path: String, declaringBytes length: Int, sending beginning: Data,
    headers: [[(name: String, value: String)]], by flood: FloodOfBodies, count: Int,
    mostSentAnew: Int, eachSecond: @escaping @Sendable () throws -> Void,
    _ body: () async throws -> T
  ) async throws -> T {
    let heads = headers.map { headers in
      Array(
        ("POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(length)\r\n"
          + headers.map { "\($0.name): \($0.value)\r\n" }.joined() + "\r\n").utf8)
        + beginning
    }
    let port = try port
    let allSent = Mutex(false)
    return try await whileAThreadRuns { isOver in
      try eachSecond()
      var calls = try (0..<count).map { number in
        let connection = try connected(toPort: port)
        try sendWhole(heads[number % heads.count], on: connection)
        return (connection: connection, head: heads[number % heads.count])
      }
      defer { for call in calls { close(call.connection) } }
      allSent.withLock { $0 = true }
      var (second, inThisSecond) = (ContinuousClock.now, 0)
      while !isOver() {
        if ContinuousClock.now - second >= .seconds(1) {
          try eachSecond()
          (second, inThisSecond) = (.now, 0)
          if flood == .trickling {
            for call in calls {
              sendWhatFits([UInt8](repeating: 32, count: 1_280), on: call.connection)
            }
          }
        }
        var asked = calls.map { pollfd(fd: $0.connection, events: Int16(POLLIN), revents: 0) }
        guard unsafe poll(&asked, nfds_t(asked.count), 10) > 0 else { continue }
        var going: [(connection: Int32, head: [UInt8])] = []
        for (call, asked) in zip(calls, asked) {
          let isEnded = asked.revents != 0
          if isEnded, flood != .sentAnew {
            close(call.connection)
          } else if isEnded, inThisSecond < mostSentAnew {
            close(call.connection)
            inThisSecond += 1
            let connection = try connected(toPort: port)
            going.append((connection, call.head))
            sendWhatFits(call.head, on: connection)
          } else {
            going.append(call)
          }
        }
        calls = going
        // those that wait to be sent anew are ended: `poll` answers at once
        if inThisSecond >= mostSentAnew { Thread.sleep(forTimeInterval: 0.01) }
      }
      guard beginning.count == length else { return }
      for call in calls {
        var first: UInt8 = 0
        guard unsafe recv(call.connection, &first, 1, 0) > 0 else {
          throw HarnessError(description: "a whole POST to \(path) was not answered")
        }
      }
    } _: {
      guard try await becomesTrue({ allSent.withLock { $0 } }) else {
        throw HarnessError(
          description: "\(count) calls were not sent within \(waitedBeforeGivingUp)")
      }
      return try await body()
    }
  }

  /// The status of a POST of `body` that brings `bytesASecond` evenly, by itself for `alone` and then until `others` returned,
  /// and all that is left at once then. One that the server ends in its midst throws.
  public func statusOfASteadyPost(
    _ path: String, headers: [(name: String, value: String)], body: Data, bytesASecond: Int,
    alone: Duration, _ others: () async throws -> Void
  ) async throws -> Int {
    let head =
      "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(body.count)\r\n"
      + headers.map { "\($0.name): \($0.value)\r\n" }.joined() + "\r\n"
    let connection = try connected(toPort: port)
    defer { close(connection) }
    let sent = Mutex(0)
    try sendWhole(Array(head.utf8), on: connection)
    let every = 0.25
    try await whileAThreadRuns { isOver in
      while !isOver() {
        let begin = sent.withLock { $0 }
        let part = Array(body.dropFirst(begin).prefix(Int(Double(bytesASecond) * every)))
        try sendWhole(part, on: connection)
        sent.withLock { $0 += part.count }
        Thread.sleep(forTimeInterval: every)
      }
    } _: {
      try await pause(for: alone)
      try await others()
    }
    return try statusAnswered(
      toHead: Array(body.dropFirst(sent.withLock { $0 })), on: connection)
  }
}

/// Runs `body` while `count` calls of `ask`, to the port of this machine, are not taken: each caller's receive buffer is small, and it
/// takes `bytesASecond` of its answer. `body` runs once `ask` was sent on each.
public func whileAnswersAreUntaken<T>(
  toPort port: Int, ask: String, count: Int, bytesASecond: Int, _ body: () async throws -> T
) async throws -> T {
  let allSent = Mutex(false)
  return try await whileAThreadRuns { isOver in
    var connections: [Int32] = []
    defer { for connection in connections { close(connection) } }
    for _ in 0..<count {
      let connection = try connected(toPort: port, receiving: 2_048)
      connections.append(connection)
      try sendWhole(Array(ask.utf8), on: connection)
    }
    allSent.withLock { $0 = true }
    var part = [UInt8](repeating: 0, count: max(1, bytesASecond / 4))
    while !isOver() {
      Thread.sleep(forTimeInterval: 0.25)
      guard bytesASecond > 0 else { continue }
      for connection in connections {
        _ = unsafe recv(connection, &part, part.count, Int32(MSG_DONTWAIT))
      }
    }
  } _: {
    guard try await becomesTrue({ allSent.withLock { $0 } }) else {
      throw HarnessError(description: "\(count) calls were not sent within \(waitedBeforeGivingUp)")
    }
    return try await body()
  }
}

/// Runs `body` while `count` connections, to the port of this machine, each send `ask` every so often and take what answers it. For
/// each that the server closes another is opened at once. `body` runs once `ask` was sent on each.
public func whileConnectionsAsk<T>(
  toPort port: Int, _ ask: String, count: Int, every: Duration, _ body: () async throws -> T
) async throws -> T {
  let allSent = Mutex(false)
  return try await whileAThreadRuns { isOver in
    var connections: [Int32] = []
    defer { for connection in connections { close(connection) } }
    for _ in 0..<count {
      let connection = try connected(toPort: port)
      connections.append(connection)
      sendWhatFits(Array(ask.utf8), on: connection)
    }
    allSent.withLock { $0 = true }
    var asked = ContinuousClock.now
    var answer = [UInt8](repeating: 0, count: 64 << 10)
    while !isOver() {
      if ContinuousClock.now - asked >= every {
        asked = .now
        for connection in connections { sendWhatFits(Array(ask.utf8), on: connection) }
      }
      var ready = connections.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
      guard unsafe poll(&ready, nfds_t(ready.count), 10) > 0 else { continue }
      for (place, ready) in ready.enumerated() where ready.revents != 0 {
        let taken = unsafe recv(ready.fd, &answer, answer.count, Int32(MSG_DONTWAIT))
        if taken > 0 || (taken < 0 && errno == EAGAIN) { continue }
        close(ready.fd)
        connections[place] = try connected(toPort: port)
        sendWhatFits(Array(ask.utf8), on: connections[place])
      }
    }
  } _: {
    guard try await becomesTrue({ allSent.withLock { $0 } }) else {
      throw HarnessError(
        description: "\(count) connections did not ask within \(waitedBeforeGivingUp)")
    }
    return try await body()
  }
}

/// How many bytes answer `ask`, its head among them, where the caller takes `bytesASecond` for `slowly` and then all that is
/// left, until the server closes the connection.
public func bytesAnswered(
  to ask: String, onPort port: Int, bytesASecond: Int, slowly: Duration
) async throws -> Int {
  try await onThreadsOfItsOwn {
    let connection = try connected(toPort: port, receiving: 2_048)
    defer { close(connection) }
    try sendWhole(Array(ask.utf8), on: connection)
    var taken = 0
    var part = [UInt8](repeating: 0, count: 1 << 20)
    let began = ContinuousClock.now
    while true {
      let isSlow = ContinuousClock.now - began < slowly
      let count = unsafe recv(connection, &part, isSlow ? bytesASecond / 4 : part.count, 0)
      guard count > 0 else { return taken }
      taken += count
      if isSlow { try await pause(for: .milliseconds(250)) }
    }
  }
}

/// Runs `body` beside a thread that runs `work` until `work`'s argument says that `body` is over, and throws what either threw.
/// The caller's sockets are closed once both ended.
private func whileAThreadRuns<T>(
  _ work: @escaping @Sendable (_ isOver: () -> Bool) throws -> Void, _ body: () async throws -> T
) async throws -> T {
  let over = Over()
  let thread = Task {
    try await withCheckedThrowingContinuation { ended in
      Thread.detachNewThread {
        ended.resume(with: Result { try work { over.isSo.withLock { $0 } } })
      }
    }
  }
  let ran: Result<T, any Error>
  do {
    ran = .success(try await onThreadsOfItsOwn(body))
  } catch {
    ran = .failure(error)
  }
  over.isSo.withLock { $0 = true }
  try await thread.value
  return try ran.get()
}

/// A lock, as the thread that asks waits for no task.
private final class Over: Sendable {
  let isSo = Mutex(false)
}

/// Sends what the socket takes at once. One that the server has ended takes nothing: `MSG_NOSIGNAL` has the write fail, and not
/// end this process.
private func sendWhatFits(_ bytes: [UInt8], on connection: Int32) {
  _ = bytes.withUnsafeBytes {
    unsafe send(connection, $0.baseAddress, $0.count, Int32(MSG_DONTWAIT) | Int32(MSG_NOSIGNAL))
  }
}
