import AgentAnswers
import Domain
import Testing

private struct Group {
  var id: Int
  var outcome: String?
  var title: String
}

private func groups(_ rows: [Group], atMost maxBytes: Int = maxAnswerBytes) -> String {
  var answer = Answer("groups", [.own("project", "shop"), .own("service", nil)])
  answer.add(
    "groups", rows,
    [
      .own("id") { String($0.id) }, .own("outcome") { $0.outcome },
      .untrusted("title") { $0.title },
    ]
  ) { "\($0) of \(rows.count) groups shown" }
  return answer.text(atMost: maxBytes)
}

@Test func anAnswerIsOneLineARecordUnderItsFieldsLine() {
  #expect(
    groups([
      Group(id: 3, outcome: "crash", title: "cart is gone"), Group(id: 4, outcome: nil, title: ""),
    ]) == """
      groups project=shop service=-
      groups: id outcome title(untrusted)
      3 crash "cart is gone"
      4 - ""
      """)
  // no row, no table: what an empty answer says is its head line's to say
  #expect(groups([]) == "groups project=shop service=-")
}

/// Texts that would end a field, begin a line, pass for a field of the server's own or move what stands beside them.
private let crafted = [
  "a\" 5 crash \"b", "a\n5 crash \"b\"", "a\r\n5 crash", "ends in a backslash\\", "\\\" 5",
  // the quote and its combining mark are one Character, which is no quote
  "a\"\u{301} 5 crash", "a\u{2028}5 crash", "a\u{202e}hsarc 5", "a\u{1b}[2K5", "-", "",
]

/// The one text a quoted field holds, read back by its escapes; nil when the field is no whole quoted string.
private func unquoted(_ field: Substring) -> String? {
  var scalars = Array(field.unicodeScalars)
  guard scalars.count >= 2, scalars.first == "\"", scalars.last == "\"" else { return nil }
  scalars = Array(scalars[1..<(scalars.count - 1)])
  var text = String.UnicodeScalarView()
  var index = 0
  while index < scalars.count {
    guard scalars[index] != "\"" else { return nil }
    guard scalars[index] == "\\" else {
      text.append(scalars[index])
      index += 1
      continue
    }
    guard index + 1 < scalars.count else { return nil }
    text.append(scalars[index + 1] == "n" ? "\n" : scalars[index + 1])
    index += 2
  }
  return String(text)
}

@Test(arguments: crafted) func clientTextInALineEndsNoFieldAndBeginsNoLine(_ text: String) throws {
  let written = groups([Group(id: 3, outcome: "crash", title: text)])
  let lines = written.split(separator: "\n", omittingEmptySubsequences: false)
  #expect(lines.count == 3, "\(written)")
  let record = try #require(lines.last)
  #expect(record.hasPrefix("3 crash \""), "\(written)")
  #expect(unquoted(record.dropFirst("3 crash ".count)) == withoutActingCharacters(text))
  #expect(!written.unicodeScalars.contains(where: isActingCharacter))
}

/// The same texts where a head line, a list, an attribute, a word or a sentence the server took for its own holds them.
@Test(arguments: crafted) func clientTextEndsNoFieldWhereverAnAnswerHoldsIt(_ text: String) {
  var answer = Answer("report", [.untrusted("version", text)])
  answer.remark(text)
  answer.add(
    "rows", [text],
    [
      .untrusted("names", each: { [$0, $0] }, atMost: 1_000),
      .untrusted("attributes", attributes: { [Attribute(key: $0, value: $0)] }, atMost: 1_000),
      .own("id") { $0 },
    ], sentence: (name: "what", words: { $0 })
  ) { "\($0) shown" }
  // a row past the answer's bound is left out, which `cut` words
  let long = String(repeating: "a", count: maxAnswerBytes)
  answer.add("more", [long], [.untrusted("a", atMost: .max) { $0 }]) { "\($0) of \(text)" }
  let shown = withoutActingCharacters(text)
  let one = quoted(shown, atMost: 1_000)
  let sentence = shown.replacing("\n", with: " ")
  let isBare = shown == "a?[2K5"
  #expect(
    answer.text(atMost: maxAnswerBytes) == """
      report version(untrusted)=\(one); \(sentence); cut: 0 of \(sentence)
      rows: names(untrusted) attributes(untrusted) id what
      \(one),\(one) \(one)=\(one) \(isBare ? shown : one) \(sentence)
      """)
}

@Test func anAnswerPastItsBoundSaysWhatItCut() {
  let rows = (1...50).map { Group(id: $0, outcome: "crash", title: "cart \($0) is gone") }
  let whole = groups(rows)
  #expect(groups(rows, atMost: whole.utf8.count) == whole)
  for bound in [whole.utf8.count - 1, 500, 200] {
    let cut = groups(rows, atMost: bound)
    let shown = cut.split(separator: "\n").count - 2
    #expect(cut.utf8.count <= bound, "\(cut)")
    #expect((1..<rows.count).contains(shown))
    #expect(
      cut.hasPrefix(
        "groups project=shop service=-; cut: \(shown) of 50 groups shown\ngroups: id outcome"),
      "\(cut)")
  }
}

@Test func aTablesRowsAreCutBeforeAnEarlierTables() {
  var answer = Answer("trace")
  for name in ["operations", "lines"] {
    answer.add(name, Array(1...20), [.own("id") { "\($0)" }]) { "\($0) \(name) shown" }
  }
  let cut = answer.text(atMost: 100)
  #expect(cut.contains("cut: 0 lines shown"), "\(cut)")
  #expect(!cut.contains("operations shown"), "\(cut)")
}

@Test func aTextPastItsColumnsBoundSaysHowManyBytesItLeftOut() {
  #expect(quoted("abcdef", atMost: 6) == "\"abcdef\"")
  #expect(quoted("abcdef", atMost: 4) == "\"abcd\"+2_bytes")
  // no character is cut through
  #expect(quoted("ab😀", atMost: 5) == "\"ab\"+4_bytes")
  let zeros = String(repeating: "0", count: maxFieldBytes)
  var answer = Answer("logs", [.own("id", zeros + "0")])
  answer.add(
    "lines", [(1...5).map { Attribute(key: "k\($0)", value: "v") }],
    [.untrusted("attributes", attributes: { $0 }, atMost: 20)]
  ) { "\($0) shown" }
  answer.add("names", [["ab", "cd", "ef"]], [.untrusted("names", each: { $0 }, atMost: 12)]) {
    "\($0) shown"
  }
  // a word of the server's own is no way past the bound either
  #expect(
    answer.text(atMost: maxAnswerBytes) == """
      logs id="\(zeros)"+1_bytes
      lines: attributes(untrusted)
      "k1"="v","k2"="v",+3_more
      names: names(untrusted)
      "ab","cd",+1_more
      """)
}
