import Logging
import Testing

@testable import VigilServer

/// What of the whole text leaves the process.
private func masked(_ text: String) -> String { VigilServer.masked(text, first: .max).text }

/// Each text, and what of it leaves the process.
@Test(arguments: [
  ("no code for ann.lee+shop@mail.example.com, tried twice", "no code for [mail], tried twice"),
  ("<ann@example.com>", "<[mail]>"), ("to=ann@example.co.uk.", "to=[mail]."),
  ("ann@example.com,bob@example.org", "[mail],[mail]"),
  ("sent to +886912345678", "sent to [phone]"), ("+886 912-345-678 is busy", "[phone] is busy"),
  ("+1 415 555 2671", "[phone]"), ("(+81-90-1234-5678)", "([phone])"),
  ("phone 0912345678", "phone [phone]"), ("0912-345-678", "[phone]"), ("0912 345 678.", "[phone]."),
  ("電話0912345678號", "電話[phone]號"),
  ("ann@example.com or 0912345678", "[mail] or [phone]"),
])
func aPlainMailAddressAndAPlainPhoneNumberAreMasked(_ text: String, _ wanted: String) {
  #expect(masked(text) == wanted)
}

/// A person's number is often the name of their address, or a part of it.
@Test(arguments: [
  ("ann.0912345678.lee@example.com", "[mail]"), ("ann-0912345678-lee@example.com", "[mail]"),
  ("ann.+886912345678.lee@example.com", "[mail]"), ("0912345678@example.com", "[mail]"),
  ("0912345678.lee@example.com", "[mail]"), ("+886912345678.lee@example.com", "[mail]"),
  ("ann.0912345678@example.com", "[mail]"), ("0912-345-678@example.com", "[mail]"),
  ("to ann.0912345678.lee@example.com, 0912345678", "to [mail], [phone]"),
  ("a@example.com ann.0912345678@example.com", "[mail] [mail]"),
])
func anAddressIsMaskedWholeWhateverItsNameHolds(_ text: String, _ wanted: String) {
  #expect(masked(text) == wanted)
}

/// Of a number with spaces the last digits may be an address's name: they go with the address, and those before them by
/// themselves.
@Test(arguments: [
  ("0912 345 678@example.com", "[phone] [mail]"),
  ("+886 912 345 678.lee@example.com", "[phone] [mail]"),
  ("0912 345 678lee@example.com", "[phone] [mail]"),
  ("0912 345 678-01@example.com", "[phone] [mail]"),
  ("0912 345-678@example.com", "[phone] [mail]"),
  ("+886 912 345 678 3rd@example.com", "[phone] [mail]"),
])
func aNumberThatEndsInAnAddresssNameLeavesNoDigit(_ text: String, _ wanted: String) {
  #expect(masked(text) == wanted)
}

/// Of a name longer than is masked the last bytes alone are the address's, and they may begin in the midst of a number:
/// the number's mask then reaches the address.
@Test func aNumberThatALongAddresssNameBeginsInLeavesNoDigit() {
  let name = "0912345678." + String(repeating: "n", count: 250)
  #expect(masked(name + "@example.com") == "[phone][mail]")
}

/// An @ with no host behind it makes no address, and hides no number before it.
@Test(arguments: [
  ("ann.0912345678.lee@b", "ann.[phone].lee@b"), ("0912345678@shop", "[phone]@shop"),
  ("0912 345 678@shop", "[phone]@shop"), ("0912345678 ann@b", "[phone] ann@b"),
  ("+886912345678 3rd@b", "[phone] 3rd@b"), ("ann.0912345678.lee", "ann.[phone].lee"),
])
func aNumberInNoAddressIsMaskedByItself(_ text: String, _ wanted: String) {
  #expect(masked(text) == wanted)
}

@Test(arguments: [
  // numbers of orders, times, ids and amounts
  "order 20261226000123 paid", "order 2026-0912345678", "order 0912345678-01", "A0912345678",
  "10912345678", "09123456789", "091234567", "id 4bf92f3577b34da6a3ce929d0e0e4736",
  "0f0912345678", "2026-12-26 09:12:34.567", "+1234567", "+1234567890123456", "3+4=7",
  // times with their distance from UTC: no country's code begins with 0
  "09:00:00 +0000 2026-12-27", "2026-12-27 09:00:00 +0900 20261227", "+0930 2026 12", "+0012345678",
  "a@b", "@shop", "ann@", "git@host:repo", "user@10.0.0.7", "SELECT @x.y", "",
  String(repeating: "0912345678", count: 50), "+" + String(repeating: "7", count: 5_000),
])
func anOrdersNumberAndALongRunOfDigitsStay(_ text: String) {
  #expect(masked(text) == text)
}

private let longestPiece: String = {
  let (name, host) = (String(repeating: "n", count: 254), String(repeating: "h", count: 252))
  return "+8 8 6 9 1 2 3 4 5 6 7 8 9 0 1.\(name)@\(host).com"
}()

/// A text that is cut on a request's path before all of it is read: what stands at its end is what stands there with all of it
/// read, and no part of an address or a number that begins before the cut.
@Test(arguments: [
  "ann.lee+shop@mail.example.com", "+886 912-345-678", "0912 345 678", "ann@example.com.tw,",
  "a@b.co+886912345678", "+0000 2026-12-27", "é家族",
  "ann.0912345678.lee@example.com", "0912 345 678@example.com",
  // the furthest that one address or number is told by: the longest number, name and host
  longestPiece,
  String(repeating: "n", count: 700) + "@example.com",
])
func aTextsEndIsMaskedAsAllOfItWouldBe(_ piece: String) throws {
  let limit = 2_000
  for shift in 0..<(piece.utf8.count + 20) {
    let text =
      String(repeating: ". ", count: (limit - shift) / 2) + piece + " "
      + String(repeating: "x y ", count: 900)
    let (sent, whole) = (VigilServer.masked(text, first: limit), masked(text))
    #expect(whole.hasPrefix(sent.text), "\(shift): \(sent.text.suffix(60))")
    // all behind the cut is counted, but for what of an address lies there: up to three bytes more, of a character
    let behind = text.utf8.count - limit
    #expect((behind - piece.utf8.count...behind + 3).contains(sent.leftOut), "\(shift)")
  }
}

/// A server may log a text of any length, on the path of a request that waits for it: no more of one is read than can be sent.
@Test func aLongLineTakesNoLongerThanOneThatIsSentWhole() {
  let logger = Logger(label: "shop") { _ in VigilLogHandler(recorder: makeRecorder()) }
  func taken(_ bytes: Int) -> Duration {
    let text = String(repeating: "asked by ann@example.com ", count: bytes / 25)
    let pairs: Logger.Metadata = ["who": .string(text), "all": [.string(text)]]
    // the least of three, as another thread's work may be in one of them
    return (0..<3).map { _ in processorTime { logger.info("\(text)", metadata: pairs) } }.min()
      ?? .zero
  }
  let (short, long) = (taken(maxMessageBytes * 2), taken(maxMessageBytes * 100))
  // read whole, it would take fifty times as long
  #expect(long < short * 10, "\(short), then \(long) for fifty times the bytes")
}

/// One pass: a text of ten times the bytes takes about ten times as long, whatever it is made of.
@Test(arguments: [
  "a", "0", "9", "09", "+", "@", "a@", "@a.", "+8 ", "0-9-", "a.b@c.", "+88691234567", "é",
])
func theMasksTimeFollowsTheTextsLength(_ piece: String) {
  func taken(_ bytes: Int) -> Duration {
    let text = String(repeating: piece, count: bytes / piece.utf8.count)
    // the least of three, as another thread's work may be in one of them
    return (0..<3).map { _ in processorTime { _ = masked(text) } }.min() ?? .zero
  }
  let (short, long) = (taken(20_000), taken(200_000))
  // a pass over all that is left at each place would take a hundred times as long
  #expect(long < short * 30, "\(short), then \(long) for ten times the bytes")
}

/// Bytes that count how often one of them is read.
private struct CountedBytes: RandomAccessCollection {
  final class Reads { var count = 0 }
  let bytes: [UInt8]
  let reads = Reads()
  var startIndex: Int { bytes.startIndex }
  var endIndex: Int { bytes.endIndex }
  subscript(place: Int) -> UInt8 {
    reads.count += 1
    return bytes[place]
  }
}

/// Numbers one behind the other are one run of the bytes that an address's name may have: were that run read again to its end
/// at each number, the reads would grow with its square.
@Test(
  arguments: ["0912345678.", "+886912345678.", "a.0912345678.", "0912 345 678 "],
  ["", "@", "@example.com"])
func noByteIsReadMoreThanAFewTimes(_ number: String, _ end: String) {
  for count in [100, 1_000] {
    let text = String(repeating: number, count: count) + end
    let bytes = CountedBytes(bytes: Array(text.utf8))
    #expect(!masks(in: bytes, before: bytes.count).isEmpty)
    #expect(bytes.reads.count < bytes.count * 10, "\(count) numbers")
  }
}
