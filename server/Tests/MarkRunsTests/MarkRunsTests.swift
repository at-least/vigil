import Foundation
import Testing
import VigilWire

@testable import MarkRuns

private func text(_ values: [UInt32]) -> String {
  var scalars = String.UnicodeScalarView()
  scalars.append(contentsOf: values.compactMap(Unicode.Scalar.init))
  return String(scalars)
}

private func isMark(_ scalar: Unicode.Scalar) -> Bool {
  scalar.properties.canonicalCombiningClass != .notReordered
}

/// The longest run of marks a text holds once Foundation has decomposed it.
private func longestRun(_ text: String) -> Int {
  var longest = 0
  var run = 0
  for scalar in text.decomposedStringWithCanonicalMapping.unicodeScalars {
    run = isMark(scalar) ? run + 1 : 0
    longest = max(longest, run)
  }
  return longest
}

/// Marks whose classes are out of order, which cost a String's hash the square of their number.
private func marks(_ count: Int) -> String {
  text((0..<count).map { $0 < count / 2 ? 0x0301 : 0x0316 })
}

private func cutJSON(_ json: String) -> String {
  String(decoding: withoutLongMarkRuns(inJSON: Data(json.utf8)), as: UTF8.self)
}

/// Of a text as a String, as its Data and in place.
private func cutText(_ text: String) -> [String] {
  var bytes = Array(text.utf8)
  cutLongMarkRuns(inText: &bytes)
  return [
    withoutLongMarkRuns(text),
    String(decoding: withoutLongMarkRuns(inText: Data(text.utf8)), as: UTF8.self),
    String(decoding: bytes, as: UTF8.self),
  ]
}

/// By their bytes, as two Strings of one text decomposed and not are equal.
private func isSame(_ one: String, _ other: String) -> Bool {
  one.utf8.elementsEqual(other.utf8)
}

/// `escaped` of each scalar past ASCII, as a client that writes JSON in ASCII alone does.
private func escaped(_ text: String) -> String {
  text.utf16.map { unit in
    guard unit >= 0x80 else { return String(Unicode.Scalar(UInt8(unit))) }
    let hex = String(unit, radix: 16)
    return "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
  }.joined()
}

/// Each scalar's marks as Foundation's canonical decomposition has them: one that is all marks for as many, one that holds
/// a letter for those it ends with, at most `maxMarksOfALetter`. None holds a letter after a mark, so none ends one run and
/// begins with another's marks.
@Test func everyScalarOfUnicodeCountsForTheMarksItDecomposesTo() {
  var wrong: [String] = []
  for value in UInt32(0)...0x10FFFF {
    guard let scalar = Unicode.Scalar(value) else { continue }
    let decomposed = Array(
      String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars)
    let ending = decomposed.reversed().prefix(while: isMark).count
    let isAllMarks = ending == decomposed.count
    if marksDecomposed(scalar) != (isAllMarks ? ending : 0)
      || (!isAllMarks && (ending > maxMarksOfALetter || marksEnding(scalar) != ending))
      || (!isAllMarks && isMark(decomposed[0]))
      || (value < 0x300 && isAllMarks)
    {
      wrong.append("U+\(String(value, radix: 16)): \(decomposed.map(\.value))")
    }
  }
  #expect(wrong == [])
}

@Test(arguments: [
  "", "the cart did not load", "Die Straße ist gesperrt: Größe überschritten",
  "Không thể tải giỏ hàng",
  "Το καλάθι δεν φορτώθηκε, ᾂ", "Корзина не загрузилась, й", "カートを読み込めません、が、ガ", "購物車無法載入",
  "장바구니를 불러올 수 없습니다", "\u{1112}\u{1161}\u{11AB}", "कार्ट लोड नहीं हुआ", "ไม่สามารถโหลดตะกร้าได้ที่นี่",
  "لَمْ يَتِمَّ تَحْمِيلُ السَّلَّةِ", "הַסַּל לֹא נִטְעַן", "བོད་ཡིག་ཀཱི", "👩‍👩‍👧‍👦 👍🏽 🏳️‍🌈 🇹🇼 1️⃣",
  "a\u{301}\u{316}e\u{308}\u{304}", #"C:\temp\u0301 and \\u0301"#,
])
func plainTextStaysByteForByte(_ plain: String) throws {
  #expect(cutText(plain).allSatisfy { isSame($0, plain) })
  let json = try String(decoding: JSONEncoder().encode([plain: plain]), as: UTF8.self)
  #expect(isSame(cutJSON(json), json))
  #expect(isSame(cutJSON(escaped(json)), escaped(json)))
}

/// A text, and what stays of it.
private struct Cut: CustomTestStringConvertible {
  var name: String
  var text: String
  var kept: String
  var testDescription: String { name }
}

private let cuts = [
  Cut(name: "30 marks", text: "a" + marks(30) + "b", kept: "a" + marks(30) + "b"),
  Cut(
    name: "31 marks", text: "a" + marks(30) + "\u{327}b", kept: "a" + marks(30) + "b"),
  Cut(
    name: "100,000 marks", text: "a" + marks(100_000) + "b\u{301}",
    kept: "a" + marks(60).unicodeScalars.prefix(30).map(String.init).joined() + "b\u{301}"),
  Cut(name: "marks alone, to the end", text: marks(30) + "\u{327}", kept: marks(30)),
  Cut(
    name: "two runs", text: marks(30) + "\u{327}x" + marks(30) + "\u{327}\u{327}y",
    kept: marks(30) + "x" + marks(30) + "y"),
  Cut(
    name: "fifteen of U+0F73, two marks each", text: text(Array(repeating: 0x0F73, count: 15)),
    kept: text(Array(repeating: 0x0F73, count: 15))),
  Cut(
    name: "sixteen of U+0F73", text: "k" + text(Array(repeating: 0x0F73, count: 16)),
    kept: "k" + text(Array(repeating: 0x0F73, count: 15))),
  Cut(
    name: "thirty of U+0F73", text: "k" + text(Array(repeating: 0x0F73, count: 30)) + "k",
    kept: "k" + text(Array(repeating: 0x0F73, count: 15)) + "k"),
  Cut(
    name: "29 marks and a U+0F73", text: "k" + marks(29) + "\u{F73}\u{301}k",
    kept: "k" + marks(29) + "k"),
  Cut(
    name: "U+00E9 and 29 marks", text: "\u{E9}" + marks(29) + "b",
    kept: "\u{E9}" + marks(29) + "b"),
  Cut(
    name: "U+00E9 and 30 marks", text: "\u{E9}" + marks(29) + "\u{327}b",
    kept: "\u{E9}" + marks(29) + "b"),
  Cut(
    name: "U+1F82, which ends with three, and 28 marks",
    text: "\u{1F82}" + marks(27) + "\u{327}b", kept: "\u{1F82}" + marks(27) + "b"),
  Cut(
    name: "marks past U+FFFF", text: "a" + text(Array(repeating: 0x1D165, count: 31)),
    kept: "a" + text(Array(repeating: 0x1D165, count: 30))),
]

@Test(arguments: cuts)
private func aRunIsCutPastItsThirtiethMark(_ cut: Cut) {
  #expect(cutText(cut.text).allSatisfy { isSame($0, cut.kept) })
  #expect(longestRun(cut.kept) <= maxMarksInARow)
  #expect(isSame(cutJSON("{\"m\":\"\(cut.text)\"}"), "{\"m\":\"\(cut.kept)\"}"))
  #expect(
    isSame(cutJSON("{\"m\":\"\(escaped(cut.text))\"}"), "{\"m\":\"\(escaped(cut.kept))\"}"))
}

@Test func aRunHalfInEscapesIsOne() {
  let written = #"{"k\#(marks(20))\#(escaped(marks(20)))\u0301":1}"#
  #expect(
    isSame(
      cutJSON(written),
      #"{"k\#(marks(20))\#(escaped(String(marks(20).unicodeScalars.prefix(10))))":1}"#))
  let letterEscaped = #"["\u00e9\#(marks(30))"]"#
  #expect(
    isSame(cutJSON(letterEscaped), #"["\u00e9\#(String(marks(30).unicodeScalars.prefix(29)))"]"#))
}

@Test func anEscapedBackslashBeforeU0301IsNoMark() {
  let written = #"["\#(String(repeating: #"\\u0301"#, count: 40))"]"#
  #expect(isSame(cutJSON(written), written))
  // nor is an escape one in a text that is no JSON
  let plain = String(repeating: #"\u0301"#, count: 40)
  #expect(cutText(plain).allSatisfy { isSame($0, plain) })
}

@Test func halfASurrogatePairAndBytesOfNoUTF8StayAndEndARun() {
  let half = #"["\#(marks(30))\ud834\#(marks(30))\udd65\#(marks(30))\u12"#
  #expect(isSame(cutJSON(half), half))
  for bad in [[0xFF], [0xCC], [0xE0, 0x80], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80]]
    as [[UInt8]]
  {
    let written = Array(marks(30).utf8) + bad + Array(marks(30).utf8) + bad
    #expect(Array(withoutLongMarkRuns(inJSON: Data(written))) == written)
    var bytes = written
    cutLongMarkRuns(inText: &bytes)
    #expect(bytes == written)
  }
}

@Test func jsonOfAnotherEncodingIsKnown() throws {
  let json = #"{"a":1}"#
  #expect(isUTF8(json: Array(json.utf8)))
  #expect(isUTF8(json: [0xEF, 0xBB, 0xBF] + Array(json.utf8)))
  #expect(isUTF8(json: []))
  for encoding in [
    String.Encoding.utf16, .utf16BigEndian, .utf16LittleEndian, .utf32BigEndian, .utf32LittleEndian,
  ] {
    let body = try #require(json.data(using: encoding))
    // the decoder takes it, so that nothing else would refuse it
    #expect(try JSONDecoder().decode([String: Int].self, from: body) == ["a": 1])
    #expect(!isUTF8(json: body), "\(encoding)")
  }
}

/// SplitMix64, whose numbers are the same at each run from the same seed.
private struct SeededNumbers: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

/// Any JSON, of which it looks at no part: what does not read as this, OneRPC refuses before it decodes it.
private struct AnyJSON: Decodable {}

private func whyUnread(_ json: String) -> OneRPCMisfit? {
  do throws(OneRPCMisfit) {
    _ = try OneRPCWire.read(AnyJSON.self, from: Data(json.utf8), nameOfTheWhole: "the JSON")
    return nil
  } catch {
    return error
  }
}

/// What OneRPC says of a text and of the JSON it is a key and a value of, written plainly and in escapes, each as the cut
/// gives it back; empty where it takes them all.
private func refusals(of text: String) throws -> [String] {
  let plain = try String(decoding: JSONEncoder().encode([text: [text]]), as: UTF8.self)
  let whyText = cutText(text).map { OneRPCWire.whyCostly(text: $0, nameOfTheWhole: "the text") }
  let whyJSON = [plain, escaped(plain)].map { whyUnread(cutJSON($0)) }
  return (whyText + whyJSON).compactMap { $0.map { "\($0)" } }
}

/// OneRPC refuses a method's body for a run by a count of its own, so a crash whose run was cut is refused by neither: what
/// the cut gives back passes OneRPC's check, for the cuts above and for texts that a generator makes of every mark there is.
@Test func whatTheCutGivesBackPassesOneRPCsCheck() throws {
  for cut in cuts {
    #expect(try refusals(of: cut.text) == [], "\(cut)")
  }
  let everyMark = (UInt32(0)...0x10FFFF).compactMap(Unicode.Scalar.init).filter {
    marksDecomposed($0) > 0
  }
  let twoInOne: [Unicode.Scalar] = ["\u{344}", "\u{F73}", "\u{F75}", "\u{F81}"]
  let others: [Unicode.Scalar] = [
    "a", " ", "\"", "\\", "/", "\n", "\u{E9}", "\u{1F82}", "\u{1EBF}", "\u{30AC}", "\u{AC01}",
    "\u{200D}",
    "\u{1F468}",
  ]
  var numbers = SeededNumbers(state: 20_261_224)
  var costly = 0
  for _ in 0..<2_000 {
    var made = String.UnicodeScalarView()
    for _ in 0..<Int.random(in: 1...5, using: &numbers) {
      made.append(others[Int.random(in: 0..<others.count, using: &numbers)])
      // about the bound on either side of it
      for _ in 0..<Int.random(in: 0...40, using: &numbers) {
        let marks = Int.random(in: 0..<8, using: &numbers) == 0 ? twoInOne : everyMark
        made.append(marks[Int.random(in: 0..<marks.count, using: &numbers)])
      }
    }
    let text = String(made)
    if OneRPCWire.whyCostly(text: text, nameOfTheWhole: "the text") != nil { costly += 1 }
    let refused = try refusals(of: text)
    #expect(refused == [], "\(made.map { String($0.value, radix: 16) })")
  }
  // the check is asked of texts it refuses uncut
  #expect(costly > 500)
}

/// A key of two texts tells where the first of them ends.
@Test func twoTextsHashByWhereTheFirstEnds() {
  func hash(_ texts: String...) -> Int {
    var hasher = Hasher()
    for text in texts { hasher.combine(TextByItsBytes(text)) }
    return hasher.finalize()
  }
  #expect(hash("a", "bc") != hash("ab", "c"))
  #expect(hash("a", "bc") == hash("a", "bc"))
}
