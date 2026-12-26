import Blobs
import Domain
import Foundation
import HTTPTypes
import HummingbirdCore
import Ingest
import NIOCore
import NIOEmbedded
import Store
import Synchronization
import Testing
import VigilHarness

@testable import HTTP
@testable import Service

private let example = "Vigil-Caller"

/// What a call counts for that brings `values` in the header, on a connection from `peer`.
private func read(_ values: [String], from peer: String = "127.0.0.1") throws -> (
  address: CallersAddress, fault: CallersAddressNotNamed.Fault?
) {
  let header = try CallerAddressHeader(example)
  var headers = HTTPFields()
  for value in values { headers.append(HTTPField(name: header.name, value: value)) }
  headers[try #require(HTTPField.Name("X-Forwarded-For"))] = "198.51.100.200"
  let (address, fault) = header.address(
    in: headers, onAConnectionFrom: try SocketAddress(ipAddress: peer, port: 50_000))
  return (address, fault)
}

/// The address that `text` names.
private func address(_ text: String) throws -> CallersAddress {
  let (address, fault) = try read([text])
  try #require(fault == nil, "\(text)")
  return address
}

@Test(arguments: ["127.0.0.1", "127.8.9.10", "::1", "::ffff:127.0.0.1"])
func theHeaderNamesTheAddressOnAConnectionFromThisMachine(peer: String) throws {
  let one = try read(["203.0.113.7"], from: peer)
  #expect(one.fault == nil)
  #expect(one.address == (try address("203.0.113.7")))
  #expect(one.address != (try address("203.0.113.8")))
}

/// Whoever reaches vigil past the proxy writes any header, and counts for the address it calls from.
@Test(arguments: ["198.51.100.9", "::ffff:198.51.100.9", "2001:db8::9", "::2", "128.0.0.1"])
func theHeaderIsNotReadOnAConnectionThatIsNotFromThisMachine(peer: String) throws {
  for values in [["203.0.113.7"], ["203.0.113.8"], ["rubbish"], [], ["1.1.1.1", "2.2.2.2"]] {
    let one = try read(values, from: peer)
    #expect(one.fault == nil, "\(values)")
    #expect(one.address == (try address(peer)), "\(values)")
  }
}

@Test(arguments: [
  ([], CallersAddressNotNamed.Fault.missing),
  (["203.0.113.7", "203.0.113.7"], .moreThanOnce),
  (["203.0.113.7", "203.0.113.8"], .moreThanOnce),
  (["203.0.113.7, 203.0.113.8"], .noAddress),
  (["203.0.113.7:443"], .noAddress),
  (["[2001:db8::1]:443"], .noAddress),
  (["[2001:db8::1]"], .noAddress),
  (["fe80::1%eth0"], .noAddress),
  (["rubbish"], .noAddress),
  ([""], .noAddress),
  (["203.0.113"], .noAddress),
  (["203.0.113.256"], .noAddress),
  (["2001:db8::1::2"], .noAddress),
  (["{http.request.remote.host}"], .noAddress),
  (["1" + String(repeating: "\u{301}", count: 40_000)], .noAddress),
])
func aCallWhoseAddressTheProxyDidNotNameCountsForThePartThatAllSuchShare(
  _ values: [String], _ fault: CallersAddressNotNamed.Fault
) throws {
  let one = try read(values)
  #expect(one.fault == fault)
  #expect(one.address == .notNamed)
}

@Test func anIPv6AddressCountsByItsFirst64BitsAndAnIPv4OneWrittenAsIPv6IsTheIPv4One() throws {
  let home = try address("2001:db8:1:2::1")
  #expect(home == (try address("2001:DB8:1:2:ffff:ffff:ffff:ffff")))
  #expect(home != (try address("2001:db8:1:3::1")))
  #expect(try address("::ffff:203.0.113.7") == address("203.0.113.7"))
  #expect(try address("::ffff:cb00:7107") == address("203.0.113.7"))
  #expect(try address("::ffff:203.0.113.7") != address("::ffff:203.0.113.8"))
}

@Test(arguments: ["203.0.113.7", "2001:db8:1:2::1"])
func anAddressGivesNoTextOfItself(text: String) throws {
  let one = try address(text)
  var dumped = ""
  dump([one: 1], to: &dumped)
  for said in ["\(one)", String(reflecting: one), "\([one: 1])", "\(Optional(one) as Any)", dumped]
  {
    // the numbers and hex groups of either, as their bits are printed too
    for part in ["203", "113", "2001", "db8", "3405803783", "2306139568115617794"] {
      #expect(!said.contains(part), "\(said)")
    }
  }
}

private let shop = IngestLimiter.Caller(project: ProjectID(rawValue: 1), kind: .app)

@Test func aCallPastThePartOfItsAddressTakesNothingOfTheProjectsBound() async throws {
  let limiter = IngestLimiter()
  let one = try address("203.0.113.1")
  for _ in 0..<callsPerAddressPerSecond {
    #expect(await limiter.admit(shop, from: one, at: 10) == .admitted)
  }
  #expect(await limiter.admit(shop, from: one, at: 10) == .refused(past: .address, isFirst: true))
  for _ in 0..<callsPerProjectPerSecond {
    #expect(
      await limiter.admit(shop, from: one, at: 10) == .refused(past: .address, isFirst: false))
  }
  // nine more addresses bring the project to its bound
  for number in 2...10 {
    let other = try address("203.0.113.\(number)")
    for _ in 0..<callsPerAddressPerSecond {
      #expect(await limiter.admit(shop, from: other, at: 10) == .admitted)
    }
  }
  let eleventh = try address("203.0.113.11")
  #expect(
    await limiter.admit(shop, from: eleventh, at: 10) == .refused(past: .project, isFirst: true))
  #expect(
    await limiter.admit(shop, from: eleventh, at: 10) == .refused(past: .project, isFirst: false))
  #expect(await limiter.admit(shop, from: one, at: 11) == .admitted)
}

/// Calls of two seconds that come in turns count together, for both bounds: were each change of the second a new window, none of the last
/// calls would be refused.
@Test func callsOfTwoSecondsThatComeInTurnsAreCountedInOneWindow() async throws {
  let one = try address("203.0.113.1")
  for isOfAnAddress in [true, false] {
    let limiter = IngestLimiter()
    let (from, most, bound): (CallersAddress?, Int, CallsBound) =
      isOfAnAddress
      ? (one, callsPerAddressPerSecond, .address) : (nil, callsPerProjectPerSecond, .project)
    // the next second's first
    for number in 0..<most {
      #expect(
        await limiter.admit(shop, from: from, at: number.isMultiple(of: 2) ? 11 : 10) == .admitted)
    }
    #expect(await limiter.admit(shop, from: from, at: 10) == .refused(past: bound, isFirst: true))
    #expect(await limiter.admit(shop, from: from, at: 11) == .refused(past: bound, isFirst: false))
    // the second after them begins anew, and so does one of a clock that was set back, by two seconds or by many
    for second: Int64 in [12, 10, 3, 1_000, 999] {
      let isLate = second == 999
      for _ in 0..<(isLate ? 0 : most) {
        #expect(await limiter.admit(shop, from: from, at: second) == .admitted)
      }
      #expect(
        await limiter.admit(shop, from: from, at: second)
          == .refused(past: bound, isFirst: !isLate), "\(second)")
    }
  }
}

/// The look each second takes the windows of the second before: a call of that one that comes after it counts in the second that began.
@Test func aCallThatComesAfterItsSecondWasForgottenCountsInTheNext() async throws {
  let limiter = IngestLimiter()
  let one = try address("203.0.113.1")
  await limiter.forget(allBut: 11)
  for _ in 0..<callsPerAddressPerSecond {
    #expect(await limiter.admit(shop, from: one, at: 10) == .admitted)
  }
  #expect(await limiter.admit(shop, from: one, at: 11) == .refused(past: .address, isFirst: true))
}

/// The callers whose address is not known are many: they are told so, and their first refusal is said apart from an address's.
@Test func thePartOfCallersNotNamedIsABoundOfItsOwn() async throws {
  let limiter = IngestLimiter()
  let one = try address("203.0.113.1")
  for (from, bound) in [(one, CallsBound.address), (.notNamed, .notNamed)] {
    for _ in 0..<callsPerAddressPerSecond {
      #expect(await limiter.admit(shop, from: from, at: 10) == .admitted)
    }
    for isFirst in [true, false] {
      #expect(
        await limiter.admit(shop, from: from, at: 10) == .refused(past: bound, isFirst: isFirst))
    }
  }
}

/// Each address a call of its own, far more of them than the project's calls a second.
@Test func noMoreAddressesAreHeldThanAProjectsCallsASecondAndNoneOnceTheSecondHasPassed()
  async throws
{
  let limiter = IngestLimiter()
  var admitted = 0
  for number in 0..<10_000 {
    let one = try address("2001:db8:\(String(number, radix: 16))::1")
    if await limiter.admit(shop, from: one, at: 10) == .admitted { admitted += 1 }
  }
  #expect(admitted == callsPerProjectPerSecond)
  #expect(await limiter.addressesHeld == callsPerProjectPerSecond)
  // the next second's first call has the last one's gone, and so has the server's own look with no call at all
  #expect(await limiter.admit(shop, from: try address("203.0.113.1"), at: 11) == .admitted)
  #expect(await limiter.addressesHeld == 1)
  await limiter.forget(allBut: 11)
  #expect(await limiter.addressesHeld == 1)
  await limiter.forget(allBut: 12)
  #expect(await limiter.addressesHeld == 0)
}

/// By the routes, on a connection from another machine: a header that the caller writes anew with each call makes it no other
/// address. A server's key has no part of an address.
@Test func aCallerPastTheProxyIsCountedByItsConnectionWhateverItWrites() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    let now = Timestamp(rawValue: 1_765_400_000_000_000)
    let (_, app) = try await service.createProject(slug: "shop", now: now)
    let server = try await service.createKey(slug: "shop", kind: .server, now: now)
    let routes = Routes(
      service: service, version: "test", callerAddressHeader: try CallerAddressHeader(example),
      reportsStored: {}, clock: { now })
    let connection = CallersConnection(
      channel: NIOAsyncTestingChannel(),
      from: try SocketAddress(ipAddress: "198.51.100.9", port: 50_000))
    func status(_ path: String, key: String, claiming address: String) async throws -> Int {
      var head = HTTPRequest(method: .post, scheme: "http", authority: "vigil", path: path)
      head.headerFields[.authorization] = "Bearer \(key)"
      head.headerFields[try #require(HTTPField.Name(example))] = address
      let request = Request(head: head, body: RequestBody(buffer: ByteBuffer(string: "{}")))
      return await routes.respond(to: request, on: connection).status.code
    }
    // a body that is no batch is answered 400 where the call is admitted
    for (path, key, last) in [(sendRecordsPath, app, 429), (sendServerRecordsPath, server, 400)] {
      for number in 1...callsPerAddressPerSecond {
        #expect(try await status(path, key: key, claiming: "203.0.113.\(number)") == 400)
      }
      #expect(try await status(path, key: key, claiming: "203.0.113.99") == last, "\(path)")
    }
    await service.close()
  }
}

/// A clock that stands at second 10 until it is told to pass to the next. An atomic, as `Routes.clock` waits for no owner.
private final class SecondsClock: Sendable {
  private let second = Atomic<Int64>(10)

  var time: Timestamp { Timestamp(rawValue: second.load(ordering: .relaxed) * 1_000_000) }

  func pass() { second.add(1, ordering: .relaxed) }
}

/// The server lets go of a second's addresses once it has passed, with no call after it.
@Test func aServerWithNoCallAfterASecondHoldsNoneOfItsAddresses() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    let clock = SecondsClock()
    let routes = Routes(
      service: service, version: "test", callerAddressHeader: try CallerAddressHeader(example),
      reportsStored: {}, clock: { clock.time })
    let (untilItListens, listens) = AsyncStream.makeStream(of: Void.self)
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        try await serve(
          routes, host: "127.0.0.1", port: 0, listening: { listens.finish() }, stopping: {})
      }
      for await _ in untilItListens {}
      let one = try address("203.0.113.1")
      #expect(await routes.limiter.admit(shop, from: one, at: 10) == .admitted)
      #expect(await routes.limiter.addressesHeld == 1)
      clock.pass()
      let isGone = try await becomesTrue { await routes.limiter.addressesHeld == 0 }
      #expect(isGone)
      group.cancelAll()
    }
    await service.close()
  }
}
