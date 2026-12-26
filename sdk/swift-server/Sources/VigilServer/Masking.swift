/// What of `text` leaves the process, of its first `limit` bytes: `[mail]` in the place of what is plainly a mail address and
/// `[phone]` in that of what is plainly a phone number: a `+` and `phoneDigits`, the first no 0 as no country's code begins
/// with one (`+0000` is a time's), or a Taiwanese mobile number, `mobileDigits` that begin with `09`, each with single spaces or
/// hyphens between. A person's data in a line of a server's log is a mistake of its code, and this keeps the plainest from leaving the
/// process. An order's number, an id and a longer run of digits stay as they are.
///
/// It reads no more of a text than `maxMaskedBytes` past `limit`, as it runs on a request's path: what begins before `limit` is
/// masked whole, as it would be with all of the text read, so no part of an address or a number stands at the end. It is one pass
/// over the bytes: a place looks no further ahead than a number is long, and an @ no further than a host is.
func masked(_ text: String, first limit: Int) -> CutText {
  let all = text.utf8.count
  let read = text.utf8.prefix(min(limit, all) + maxMaskedBytes)
  guard mayHoldAny(read) else {
    let kept = cutBytes(text, to: limit)
    return CutText(text: kept, leftOut: all - kept.utf8.count)
  }
  let bytes = Array(read)
  /// Where the text is cut, at a code point's start.
  var cut = min(limit, all)
  while cut > 0, cut < bytes.count, bytes[cut] & 0xC0 == 0x80 { cut -= 1 }
  var kept: [UInt8] = []
  /// What of `bytes` is in `kept`, or stands masked there.
  var done = 0
  /// Where the run of bytes that a mail address may have before its @ began.
  var nameStart = 0
  var place = 0
  func mask(from start: Int, to end: Int, as word: String) {
    kept += bytes[done..<start]
    kept += word.utf8
    (done, place, nameStart) = (end, end, end)
  }
  // past the cut only for an address whose name began before it
  while place < bytes.count, place < cut || nameStart < cut {
    let byte = bytes[place]
    if byte == UInt8(ascii: "@"), nameStart < place, let end = endOfHost(bytes, from: place + 1) {
      let start = max(nameStart, place - maxMailNameBytes)
      if start >= cut { break }
      mask(from: start, to: end, as: "[mail]")
      continue
    }
    if let end = endOfPhone(bytes, from: place) {
      if place >= cut { break }
      mask(from: place, to: end, as: "[phone]")
      continue
    }
    place += 1
    if !isOfAMailsName(byte) { nameStart = place }
  }
  let end = max(done, cut)
  kept += bytes[done..<end]
  return CutText(text: String(decoding: kept, as: UTF8.self), leftOut: all - end)
}

/// Next to no text holds an address or a number.
private func mayHoldAny(_ bytes: Substring.UTF8View) -> Bool {
  var before: UInt8 = 0
  for byte in bytes {
    if byte == UInt8(ascii: "@") || byte == UInt8(ascii: "+")
      || (byte == UInt8(ascii: "9") && before == UInt8(ascii: "0"))
    {
      return true
    }
    before = byte
  }
  return false
}

/// The most bytes before the @ of a mail address and after it, over what mail allows of either (64 and 255): of a longer run
/// the last ones alone are masked.
private let maxMailNameBytes = 256
private let maxHostBytes = 256
/// The most bytes that one address or number is told by, with the byte that ends it.
private let maxMaskedBytes = maxMailNameBytes + maxHostBytes + 2

/// The most digits of a phone number, and the fewest that one after a `+` has.
private let phoneDigits = 8...15
/// Those of a Taiwanese mobile number, its `09` among them.
private let mobileDigits = 10

private func isDigit(_ byte: UInt8) -> Bool {
  (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
}

private func isLetter(_ byte: UInt8) -> Bool {
  (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
}

private func isOfAMailsName(_ byte: UInt8) -> Bool {
  isLetter(byte) || isDigit(byte) || "._%+-".utf8.contains(byte)
}

/// Where a phone number that begins at `start` ends, nil where none does.
private func endOfPhone(_ bytes: [UInt8], from start: Int) -> Int? {
  let isPlus = bytes[start] == UInt8(ascii: "+")
  guard isPlus || bytes[start] == UInt8(ascii: "0") else { return nil }
  if isPlus, start + 1 < bytes.count, bytes[start + 1] == UInt8(ascii: "0") { return nil }
  // neither the rest of a word or of a longer number (`A0912345678`, `10912345678`), nor a part of one with hyphens or a
  // point in it, as an order's number or a date is (`2026-0912345678`), nor the digits behind a `+`, which it begins
  if start > 0 {
    let last = bytes[start - 1]
    if isDigit(last) || isLetter(last) || last == UInt8(ascii: "_") { return nil }
    if !isPlus, last == UInt8(ascii: "+") { return nil }
    if last == UInt8(ascii: "-") || last == UInt8(ascii: "."), start > 1,
      isDigit(bytes[start - 2])
    {
      return nil
    }
  }
  var count = 0
  var place = isPlus ? start + 1 : start
  /// The furthest end of a whole group of digits up to which it is a number.
  var end: Int?
  while place < bytes.count, isDigit(bytes[place]) {
    count += 1
    if count > (isPlus ? phoneDigits.upperBound : mobileDigits) { break }
    if !isPlus, count == 2, bytes[place] != UInt8(ascii: "9") { return nil }
    place += 1
    let isGroupsEnd = place == bytes.count || !isDigit(bytes[place])
    if isGroupsEnd, isPlus ? phoneDigits.contains(count) : count == mobileDigits { end = place }
    if place + 1 < bytes.count,
      bytes[place] == UInt8(ascii: " ") || bytes[place] == UInt8(ascii: "-"),
      isDigit(bytes[place + 1])
    {
      place += 1
    }
  }
  guard let end else { return nil }
  if end < bytes.count {
    let next = bytes[end]
    // the beginning of a word, or of a mail address, which is masked whole
    if isLetter(next) || next == UInt8(ascii: "_") || next == UInt8(ascii: "@") { return nil }
    // an order's number again: `0912345678-01`
    if !isPlus, next == UInt8(ascii: "-"), end + 1 < bytes.count, isDigit(bytes[end + 1]) {
      return nil
    }
  }
  return end
}

/// Where the name of a host that begins at `start` ends: labels with points between, the last of two letters or more. nil
/// where none does.
private func endOfHost(_ bytes: [UInt8], from start: Int) -> Int? {
  var end: Int?
  var label = start
  var hasLettersAlone = true
  var place = start
  while place < min(bytes.count, start + maxHostBytes) {
    let byte = bytes[place]
    if byte == UInt8(ascii: ".") {
      guard place > label else { break }
      (label, hasLettersAlone) = (place + 1, true)
    } else if isLetter(byte) || isDigit(byte) || byte == UInt8(ascii: "-") {
      hasLettersAlone = hasLettersAlone && isLetter(byte)
    } else {
      break
    }
    place += 1
    let isLabelsEnd =
      place == bytes.count
      || !(isLetter(bytes[place]) || isDigit(bytes[place]) || bytes[place] == UInt8(ascii: "-"))
    if isLabelsEnd, label > start, hasLettersAlone, place - label >= 2 { end = place }
  }
  return end
}
