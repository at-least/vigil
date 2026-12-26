import Testing

@testable import VigilServer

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

@Test(arguments: [
  // numbers of orders, times, ids and amounts
  "order 20261226000123 paid", "order 2026-0912345678", "order 0912345678-01", "A0912345678",
  "10912345678", "09123456789", "091234567", "id 4bf92f3577b34da6a3ce929d0e0e4736",
  "0f0912345678", "2026-12-26 09:12:34.567", "+1234567", "+1234567890123456", "3+4=7",
  "a@b", "@shop", "ann@", "git@host:repo", "user@10.0.0.7", "SELECT @x.y", "",
  String(repeating: "0912345678", count: 50), "+" + String(repeating: "7", count: 5_000),
])
func anOrdersNumberAndALongRunOfDigitsStay(_ text: String) {
  #expect(masked(text) == text)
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
