public import Foundation

/// Whether a terminal, an editor or a browser acts on `scalar` rather than shows it, by its Unicode category: a
/// control but tab and line feed, a format character (a bidirectional override, a zero-width one), a line or a
/// paragraph separator.
public func isActingCharacter(_ scalar: Unicode.Scalar) -> Bool {
  if scalar == "\n" || scalar == "\t" { return false }
  switch scalar.properties.generalCategory {
  case .control, .format, .lineSeparator, .paragraphSeparator: return true
  default: return false
  }
}

/// `text` with a question mark for each character acted on rather than shown: what every surface shows of a text a
/// client or an agent wrote (the brief, a tool's answer), so the text is no longer than it was
/// and reorders, hides or erases nothing beside it.
public func withoutActingCharacters(_ text: String) -> String {
  guard text.unicodeScalars.contains(where: isActingCharacter) else { return text }
  return String(
    String.UnicodeScalarView(text.unicodeScalars.map { isActingCharacter($0) ? "?" : $0 }))
}

/// `text` with `replacement` for each `mark`, a quote or a backtick by which whoever reads the text parts it. It is looked for
/// by scalars: a combining mark after it, or a letter that joins what follows it before one, makes another Character of it, which
/// a String's own `replacing` passes over, and leaves its byte.
public func replacingEach(
  _ mark: Unicode.Scalar, in text: String, with replacement: String
) -> String {
  text.unicodeScalars.split(separator: mark, omittingEmptySubsequences: false).map(String.init)
    .joined(separator: replacement)
}

/// `json` with a question mark for each acting character of its strings, written raw or as an escape (`\u001b`,
/// `\r`), which a reader that decodes the JSON would print as the character: what every answer and
/// every line of the journal goes through. Outside its strings JSON holds none.
public func shownJSON(_ json: Data) -> Data {
  let bytes = Array(json)
  var shown: [UInt8] = []
  shown.reserveCapacity(bytes.count)
  var index = 0
  while index < bytes.count {
    guard bytes[index] == UInt8(ascii: "\\"), index + 1 < bytes.count else {
      shown.append(bytes[index])
      index += 1
      continue
    }
    // an escape is read whole, so the `u` after an escaped backslash starts none
    let escape = bytes[index + 1]
    var length = 2
    var isActing = [UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "r")].contains(escape)
    if escape == UInt8(ascii: "u"), index + 5 < bytes.count,
      let unit = UInt32(String(decoding: bytes[index + 2...index + 5], as: UTF8.self), radix: 16)
    {
      length = 6
      // a surrogate's half is no scalar; the encoder writes a character past U+FFFF raw, which the last pass reads
      isActing = Unicode.Scalar(unit).map(isActingCharacter) ?? false
    }
    if isActing {
      shown.append(UInt8(ascii: "?"))
    } else {
      shown += bytes[index..<index + length]
    }
    index += length
  }
  return Data(withoutActingCharacters(String(decoding: shown, as: UTF8.self)).utf8)
}

/// The first `bytes` UTF-8 bytes at most of `text`, whole scalars.
public func beginning(of text: String, atMost bytes: Int) -> String {
  guard text.utf8.count > bytes else { return text }
  var kept = String.UnicodeScalarView()
  var count = 0
  for scalar in text.unicodeScalars {
    count += scalar.utf8.count
    guard count <= bytes else { break }
    kept.append(scalar)
  }
  return String(kept)
}

/// `text` in at most `most` UTF-8 bytes: of a longer one its beginning, whole scalars, and after it how many bytes were left
/// out, `+N_bytes`, as an answer says it of what it quotes.
public func bounded(_ text: String, to most: Int) -> String {
  let bytes = text.utf8.count
  guard bytes > most else { return text }
  // no note is longer than the one of all its bytes
  let kept = beginning(of: text, atMost: most - "+\(bytes)_bytes".utf8.count)
  return kept + "+\(bytes - kept.utf8.count)_bytes"
}

/// The most characters of a project's, a token's or a server's service's name.
public let maxNameLength = 64

/// What a name begins with, and what follows.
let nameFirst = "abcdefghijklmnopqrstuvwxyz"
let nameRest = "abcdefghijklmnopqrstuvwxyz0123456789-"

/// Whether `text` can name a project, a token or a server's service: one of `nameFirst`, then those of `nameRest`,
/// `maxNameLength` at most. A name stands bare in a URL's query, in `setup-<slug>`, in a shell command the brief prints
/// and in the journal, so it holds nothing any of those reads as more than a name.
public func isName(_ text: String) -> Bool {
  guard let first = text.utf8.first, nameFirst.utf8.contains(first),
    text.utf8.count <= maxNameLength
  else { return false }
  return text.utf8.allSatisfy(nameRest.utf8.contains)
}

/// The deploys of each kind `unsettledFixWords` names where there is room; the rest it counts.
public let maxListedNumbers = 10

/// `numbers` as prose: "3", "3 and 4", "3, 4 and 5"; past `naming` of them, "1, 2, …, 10 and 2 more".
func listed(_ numbers: [String], naming: Int) -> String {
  if numbers.count > naming {
    return numbers.prefix(naming).joined(separator: ", ") + " and "
      + "\(numbers.count - naming) more"
  }
  guard numbers.count > 1, let last = numbers.last else { return numbers.first ?? "" }
  return numbers.dropLast().joined(separator: ", ") + " and " + last
}

/// A setup item's id is this and the project's slug.
public let setupPrefix = "setup-"

/// Why an error may have been read without a symbol file that is there, as each text that says one was missing or could not
/// be read says it too.
public let orOnADayThatReadsNone =
  "or the error came when the project's day stored counts alone, when no symbol file is read"

/// Why an error may be in no group for want of no symbol file that is missing.
public let orOnAFullDay =
  "\(orOnADayThatReadsNone), or had made its \(maxNewGroupsPerDay) new groups"

/// Why errors that lacked no symbol file are in no group: the one cause there is.
public let asTheDayHadMadeItsGroups =
  "as the project's day had made its \(maxNewGroupsPerDay) new groups"

/// What errors lacked of which no row names a file, as the day had `maxMissingListsPerDay` rows that do, with the call that
/// lists what may be missing.
public func lackedFilesOfNoName(project: String) -> String {
  "lacked symbol files that vigil has no name of (\(orOnAFullDay)), as the project's day had named its \(maxMissingListsPerDay) lists of them: "
    + "vigil brief --id \(setupPrefix)\(project) \(listsWhatTheStepsLeftOut)"
}

/// Beside the files that are named, where a row names none of its files or fewer than it lacked.
public let andSomeLackedFilesOfNoName = "and some lacked files that vigil has no name of"

/// What a setup item does for errors that lacked a symbol file, whose files it does not always name.
private let listsWhatTheStepsLeftOut = "lists what the release steps left out"

/// The deploys `unsettledFixWords` names: the first `naming` of each kind.
public func deploysNamed(_ unsettled: [UnsettledFix], naming: Int) -> [DeployID] {
  var named: [DeployID] = []
  var seen: [(kind: UnsettledFix.Why, count: Int)] = []
  for one in unsettled {
    let kind = one.why.kind
    let place = seen.firstIndex { $0.kind == kind } ?? seen.endIndex
    if place == seen.endIndex { seen.append((kind, 0)) }
    guard seen[place].count < naming else { continue }
    seen[place].count += 1
    named.append(one.deploy)
  }
  return named
}

/// Why no deploy settled a fix, in the one wording the status tool and the brief show: the deploys that held its
/// commit, by what kept each from judging it; with none, the question whether the commit ever shipped.
public func unsettledFixWords(
  _ unsettled: [UnsettledFix], project: String, naming: Int
) -> String {
  guard !unsettled.isEmpty else {
    return "No deploy's release registered the commit. Was it merged and released?"
  }
  func deploys(_ ids: [DeployID]) -> String {
    (ids.count == 1 ? "Deploy " : "Deploys ")
      + listed(ids.map { String($0.rawValue) }, naming: naming)
  }
  var sentences: [String] = []
  let unread = unsettled.filter { if case .unsymbolicated = $0.why { true } else { false } }
  if !unread.isEmpty {
    sentences.append(
      "\(deploys(unread.map(\.deploy))) held the commit, but \(unread.count == 1 ? "its window" : "their windows") "
        + "held unsymbolicated errors (a symbol file was missing or could not be read, \(orOnAFullDay)), any of which may be "
        + "the error it fixed: vigil brief --id \(setupPrefix)\(project) \(listsWhatTheStepsLeftOut)."
    )
  }
  let ungrouped = unsettled.filter {
    if case .pastTheDaysGroups = $0.why { true } else { false }
  }
  if !ungrouped.isEmpty {
    sentences.append(
      "\(deploys(ungrouped.map(\.deploy))) held the commit, but \(ungrouped.count == 1 ? "its window" : "their windows") "
        + "held errors that are in no group, \(asTheDayHadMadeItsGroups), any of which may be the error it fixed."
    )
  }
  let pending = unsettled.compactMap { one -> (DeployID, Int)? in
    if case .pendingReports(let reports) = one.why { (one.deploy, reports) } else { nil }
  }
  if !pending.isEmpty {
    sentences.append(
      "\(deploys(pending.map(\.0))) held the commit, but decided with reports still to be read "
        + "(\(listed(pending.map { String($0.1) }, naming: naming))), any of which may be of the error it fixed: one read since is an event "
        + "of its group, which vigil groups --group lists, and while reads fail vigil status has a reportsFailed line."
    )
  }
  let few = unsettled.compactMap { one -> (DeployID, units: String, words: String)? in
    if case .tooFewUnits(let kind, let have, let need) = one.why {
      (one.deploy, kind.units, "\(have) of \(need)")
    } else {
      nil
    }
  }
  // every deploy here is of the finding's one service
  if let units = few.first?.units {
    sentences.append(
      "\(deploys(few.map(\.0))) held the commit, but decided on too few \(units) to judge this "
        + "fix on (\(listed(few.map(\.words), naming: naming)))."
    )
  }
  let fewRuns = unsettled.filter { $0.why == .tooFewOperations }
  if !fewRuns.isEmpty {
    sentences.append(
      "\(deploys(fewRuns.map(\.deploy))) held the commit, but decided on too few runs of its operation to judge this "
        + "fix on, or on a window between what a fix leaves and what reopens it.")
  }
  let underADay = unsettled.filter { $0.why == .noWholeDay }
  if !underADay.isEmpty {
    sentences.append(
      "\(deploys(underADay.map(\.deploy))) held the commit, but served no whole day, which a fix of a fall in runs is "
        + "judged on alone: the next deploy, or a share of the runs answered by another release, came within it."
    )
  }
  let quietDay = unsettled.filter { $0.why == .tooFewRunsInItsDay }
  if !quietDay.isEmpty {
    sentences.append(
      "\(deploys(quietDay.map(\.deploy))) held the commit, but served a day with too few runs "
        + "of its operation to judge this fix on, or with a count between what a fix leaves and what reopens it. To "
        + "dismiss the finding accepts the level its runs had fallen to: a later fall reopens it only at half of that "
        + "level or less, and no fall does where that level was under \(Int(holding: fellMinExpected)) runs."
    )
  }
  let close = unsettled.filter { $0.why == .tooCloseToTell }
  if !close.isEmpty {
    sentences.append(
      "\(deploys(close.map(\.deploy))) held the commit, but decided on a window between what a fix leaves and "
        + "what reopens it.")
  }
  let before = unsettled.filter { $0.why == .decidedBefore }
  if !before.isEmpty {
    sentences.append(
      "\(deploys(before.map(\.deploy))) \(before.count == 1 ? "was" : "were") registered with the commit after "
        + "\(before.count == 1 ? "its verdict" : "their verdicts"), which judged no fix.")
  }
  return sentences.joined(separator: " ") + " A later deploy that holds the commit can settle it; "
    + "where none will, vigil dismiss closes the finding."
}
