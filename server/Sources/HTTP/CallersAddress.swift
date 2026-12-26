import HTTPTypes
import Journal
import NIOCore

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif

/// What the calls of one address are counted by: an IPv4 address, or the /64 of an IPv6 one, which is what one line is given. It is
/// held for the second of its calls (`IngestLimiter`) and written nowhere, so no text of it says which it is.
struct CallersAddress: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  private enum Network: Hashable {
    case v4(UInt32)
    case v6(UInt64)
    case notNamed
  }

  private let network: Network

  /// The one that all calls share whose address is not known.
  static let notNamed = CallersAddress(network: .notNamed)

  private init(network: Network) { self.network = network }

  fileprivate init(_ address: IPAddress) {
    switch address {
    case .v4(let bits): network = .v4(bits)
    case .v6(let upper, _): network = .v6(upper)
    }
  }

  var description: String { "a caller's address" }
  var debugDescription: String { description }
  var customMirror: Mirror { Mirror(self, children: []) }
}

/// An address as it is read, of which `CallersAddress` alone is kept. An IPv4 address written as IPv6 (`::ffff:192.0.2.1`) is that
/// IPv4 address.
private enum IPAddress {
  case v4(UInt32)
  case v6(upper: UInt64, lower: UInt64)

  /// `text` where it is one address and nothing else: no port, brackets, zone or space, and no second one. It is read by its bytes, as a
  /// header holds up to 80 KiB.
  init?(_ text: String) {
    // the longest is an IPv6 address that ends as an IPv4 one is written
    guard text.utf8.count <= 45,
      text.utf8.allSatisfy({ byte in
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
          || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
          || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(byte)
          || byte == UInt8(ascii: ".") || byte == UInt8(ascii: ":")
      }),
      let address = try? SocketAddress(ipAddress: text, port: 0)
    else { return nil }
    self.init(address)
  }

  init?(_ address: SocketAddress) {
    switch address {
    case .v4(let address):
      self = .v4(UInt32(bigEndian: address.address.sin_addr.s_addr))
    case .v6(let address):
      let halves = withUnsafeBytes(of: address.address.sin6_addr) { bytes in
        unsafe (
          UInt64(bigEndian: bytes.loadUnaligned(as: UInt64.self)),
          UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        )
      }
      if halves.0 == 0, halves.1 >> 32 == 0xFFFF {
        self = .v4(UInt32(truncatingIfNeeded: halves.1))
      } else {
        self = .v6(upper: halves.0, lower: halves.1)
      }
    case .unixDomainSocket:
      return nil
    }
  }

  /// 127.0.0.0/8 or ::1.
  var isOfThisMachine: Bool {
    switch self {
    case .v4(let bits): bits >> 24 == 127
    case .v6(let upper, let lower): upper == 0 && lower == 1
    }
  }
}

/// The header in which the proxy in front of vigil writes a call's address, in place of whatever the caller sent under its name.
public struct CallerAddressHeader: Sendable {
  let name: HTTPField.Name

  public enum Refusal: Error {
    case noHeadersName
    /// `X-Forwarded-For`: behind a content network its last address is that network's, which many callers share, and the ones before
    /// it may be the caller's own words.
    case forwardedFor
  }

  public init(_ name: String) throws(Refusal) {
    guard let name = HTTPField.Name(name) else { throw .noHeadersName }
    guard name.canonicalName != "x-forwarded-for" else { throw .forwardedFor }
    self.name = name
  }

  /// The address that a call counts for, and what was wrong with the header where the proxy did not name it. The header is read on a
  /// connection from this machine alone, where the proxy is: any other caller could write it, and counts for its connection's address.
  func address(in headers: HTTPFields, onAConnectionFrom peer: SocketAddress?)
    -> (CallersAddress, CallersAddressNotNamed.Fault?)
  {
    guard let peer = peer.flatMap({ IPAddress($0) }) else {
      // the caller has closed the connection, and hears no answer
      return (.notNamed, nil)
    }
    guard peer.isOfThisMachine else { return (CallersAddress(peer), nil) }
    let values = headers[values: name]
    guard let value = values.first else { return (.notNamed, .missing) }
    guard values.count == 1 else { return (.notNamed, .moreThanOnce) }
    guard let address = IPAddress(value) else { return (.notNamed, .noAddress) }
    return (CallersAddress(address), nil)
  }
}

/// Calls with an app's key on which the proxy did not name the address: they share the part of one.
struct CallersAddressNotNamed: JournalEvent, CallersLine {
  enum Fault: String, Encodable {
    case missing
    case moreThanOnce
    case noAddress
  }

  var level: JournalLevel { .warning }
  var msg = "ingest: caller's address not named"
  /// The header's name, as the setting has it.
  var header: String
  /// Never the value, which may be an address or a caller's words.
  var found: Fault
  var fix =
    "have the proxy in front write the header once, with the caller's address alone (RUNBOOK.md, Install step 4): until then "
    + "these calls share the part of one address"
  /// How many calls the line stands for.
  var calls = 1

  mutating func takeIn(_ earlier: Self) {
    calls += earlier.calls
  }
}

/// Said at a start with no `CallerAddressHeader`.
struct CallsCountedByProjectAlone: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "serve: calls counted by project alone"
  var fix =
    "set CALLER_ADDRESS_HEADER to the header in which the proxy in front writes the caller's address (RUNBOOK.md, Install step "
    + "4): until then one machine with an app's key can use up the calls of all phones of its project"
}
