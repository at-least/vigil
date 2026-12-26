import Foundation
import SwiftParser
import SwiftSyntax

/// One file of the checkout, as git lists it.
public struct RepositoryFile: Sendable {
  /// Relative to the repository's root.
  public var path: String
  public var bytes: [UInt8]
  /// Whether git has it (`git ls-files --cached`): a file not yet added and not ignored is read by every check but
  /// the one of whose decision a sentence is.
  public var isCommitted: Bool

  public init(path: String, bytes: [UInt8], isCommitted: Bool) {
    self.path = path
    self.bytes = bytes
    self.isCommitted = isCommitted
  }

  public init(path: String, text: String, isCommitted: Bool = true) {
    self.init(path: path, bytes: Array(text.utf8), isCommitted: isCommitted)
  }

  var text: String { String(decoding: bytes, as: UTF8.self) }
  var name: String { String(path.split(separator: "/").last ?? "") }
  /// With its dot, or empty.
  var fileExtension: String {
    guard let dot = name.lastIndex(of: ".") else { return "" }
    return String(name[dot...])
  }
  var isUnderTestdata: Bool { path.split(separator: "/").dropLast().contains("testdata") }
  /// Another project's text, and files a test reads as they were recorded.
  var isRecordedOrOthers: Bool { path == "THIRD_PARTY_NOTICES.md" || isUnderTestdata }
}

/// The checks of the repository's texts and build files (server/SPEC.md section 8): no text marks whose decision a
/// sentence is, a symbol file has one name, every ported Swift file is in the notices, no fixture names an account,
/// no build file takes anything of Sentry's, the SDKs and the gate take only their allowed dependencies, the servers' SDK
/// is tested with the packages the server is built with, the two SDKs
/// offer one surface, a value written in two files is one in both, no document gives a constant's value, nor the doc comment
/// of an SDK's public declaration a number, texts point at
/// what exists, RUNBOOK.md lists the journal's lines and the settings as the server has them, the servers' SDK shows a
/// server its set-up alone, an admin command is named as it is run, no key stands in a program's words, the SDKs cut a text by its bytes, the Android one passes over no failure of a file, the apps' read the wall clock as `start` gives it alone, a test makes nothing in the temporary folder but
/// by its package's one way, a test that Linux leaves out is in a target that macOS runs, the iOS app's test says how the
/// app is built as the gate builds it, and each limit of a body is met by a test.
public func check(_ files: [RepositoryFile]) async -> [Finding] {
  let checks: [@Sendable ([RepositoryFile]) -> [Finding]] = [
    ownerMarks, otherSymbolFileNames, unnoticedPorts, accountsInFixtures, sentryInBuildFiles,
    sdkDependencies, serverSDKPins, gateDependencies, sdkSurfaces, swiftLimits, sharedValueChecks,
    constantsInDocuments, numbersInPublicDocs, danglingPointers, runbook,
    { serverSDKSurface($0, setUp: serverSDKDeclarations) }, adminCommands,
    testFolders, swiftSDKWaits, cutsByCharacters, silentFileCalls, wallClocksInTheSDKs,
    { hazardNumbers($0, gone: goneHazards) }, keysInWords,
    testsThatRunNowhere, buildOfTheIOSApp, limitsNoTestMeets,
  ]
  // side by side: one after another they took 1.6 s of the gate
  return await withTaskGroup(of: (Int, [Finding]).self) { group in
    for (index, check) in checks.enumerated() {
      group.addTask { (index, check(files)) }
    }
    var perCheck = [[Finding]](repeating: [], count: checks.count)
    for await (index, findings) in group {
      perCheck[index] = findings
    }
    return perCheck.flatMap { $0 }
  }
}

func finding(_ path: String, _ line: Int, _ message: String) -> Finding {
  Finding(place: "\(path):\(line)", message: message)
}

/// Each line of `text` with its number from 1.
func numberedLines(_ text: String) -> [(number: Int, text: Substring)] {
  text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map {
    ($0.offset + 1, $0.element)
  }
}

extension [UInt8] {
  /// Every offset `needle` begins at; with `foldingCase`, a lower-case `needle` in any letter case.
  func offsets(of needle: String, foldingCase: Bool = false) -> [Int] {
    let wanted = Array(needle.utf8)
    guard let first = wanted.first, count >= wanted.count else { return [] }
    var found: [Int] = []
    withUnsafeBufferPointer { bytes in
      var at = 0
      let last = bytes.count - wanted.count
      while at <= last {
        if unsafe folded(bytes[at], foldingCase) == first {
          var matched = 1
          while matched < wanted.count,
            unsafe folded(bytes[at + matched], foldingCase) == wanted[matched]
          {
            matched += 1
          }
          if matched == wanted.count { found.append(at) }
        }
        at += 1
      }
    }
    return found
  }

  /// Whether `needle` begins at `offset`; with `foldingCase`, a lower-case `needle` in any letter case.
  func holds(_ needle: String, at offset: Int, foldingCase: Bool = false) -> Bool {
    var at = offset
    for byte in needle.utf8 {
      guard at < count, folded(self[at], foldingCase) == byte else { return false }
      at += 1
    }
    return true
  }

  /// The number of the line `offset` is on, from 1.
  func line(of offset: Int) -> Int {
    var line = 1
    for byte in self[..<offset] where byte == UInt8(ascii: "\n") {
      line += 1
    }
    return line
  }
}

private func folded(_ byte: UInt8, _ foldingCase: Bool) -> UInt8 {
  foldingCase && byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte | 0x20 : byte
}

/// A letter, a digit or `_`.
func isWord(_ byte: UInt8) -> Bool {
  (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
    || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
    || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: "_")
}

private func isSpace(_ byte: UInt8) -> Bool {
  byte == UInt8(ascii: " ") || (byte >= 9 && byte <= 13)
}

// MARK: - Whose decision a sentence is

/// The words a mark of whose decision a sentence is holds. Written in pieces, as each mark in this file and its
/// tests is, so these files hold none.
private let markWords = ["own" + "er", "(us" + "er 20"]

/// A behavior that is wanted is held by a test named for it, and a document says why the code is as it is: a sentence
/// tagged as someone's decision, with its date, is neither, and goes stale beside the code with nothing failing.
func ownerMarks(_ files: [RepositoryFile]) -> [Finding] {
  let kinds: Set<String> = [
    ".md", ".kt", ".swift", ".sh", ".yml", ".gradle", ".service",
  ]
  let read = files.filter {
    $0.isCommitted && !$0.isRecordedOrOthers && kinds.contains($0.fileExtension)
  }
  let who = markWords[0]
  let mark: Regex<AnyRegexOutput>
  do {
    mark = try Regex(
      #"(?i)\*"# + who + #"\*|\("# + who + #"(?:\)|,? 20\d\d|'s)|"# + who + "'s" + " decision|"
        + #"\("# + "user" + #" 20\d\d"#)
  } catch {
    fatalError("the pattern of a decision's mark is no regex: \(error)")
  }
  var findings: [Finding] = []
  for file in read
  where markWords.contains(where: { !file.bytes.offsets(of: $0, foldingCase: true).isEmpty }) {
    for line in numberedLines(file.text) {
      guard let found = line.text.firstMatch(of: mark) else { continue }
      findings.append(
        finding(
          file.path, line.number,
          "holds \"\(line.text[found.range])\", a mark of whose decision a sentence is: remove the mark and keep "
            + "the sentence's reason, since a test named for the behavior holds it"))
    }
  }
  if read.isEmpty {
    findings.append(
      Finding(
        place: "git ls-files",
        message:
          "names no committed text file, so the check of whose decision a sentence is reads none: run "
          + "RunGateChecks from the repository's root"))
  }
  return findings
}

// MARK: - A symbol file's one name

/// Where the other name of a symbol file that opens at `start` ends: its two words with spaces, `_`, `-` or a
/// comment's line break between them, in any letter case, and its plural. The second word is written in pieces, so
/// this file holds no such name.
private func otherNameEnd(_ bytes: [UInt8], from start: Int) -> Int? {
  var at = start
  while at < bytes.count,
    isSpace(bytes[at]) || bytes[at] == UInt8(ascii: "_") || bytes[at] == UInt8(ascii: "-")
  {
    at += 1
  }
  // the mark that opens a comment's next line, a doc comment's `///` among them
  if bytes.holds("//", at: at) {
    at += 2
    while at < bytes.count, bytes[at] == UInt8(ascii: "/") {
      at += 1
    }
  } else if at < bytes.count, bytes[at] == UInt8(ascii: "#") || bytes[at] == UInt8(ascii: "*") {
    at += 1
  }
  while at < bytes.count, isSpace(bytes[at]) {
    at += 1
  }
  guard bytes.holds("fi" + "le", at: at, foldingCase: true) else { return nil }
  at += 4
  return bytes.holds("s", at: at, foldingCase: true) ? at + 1 : at
}

/// What an app's release step uploads is a symbol file in every text a person or an agent reads and every name the
/// code gives it; the id inside one stays a debug id.
func otherSymbolFileNames(_ files: [RepositoryFile]) -> [Finding] {
  let kinds: Set<String> = [".md", ".kt", ".swift", ".c", ".sh", ".gradle", ".yml"]
  let read = files.filter { !$0.isRecordedOrOthers && kinds.contains($0.fileExtension) }
  let firstWord = "debug"
  var findings: [Finding] = []
  for file in read {
    for start in file.bytes.offsets(of: firstWord, foldingCase: true) {
      guard let end = otherNameEnd(file.bytes, from: start + firstWord.utf8.count) else { continue }
      let said = String(decoding: file.bytes[start..<end], as: UTF8.self)
      findings.append(
        finding(
          file.path, file.bytes.line(of: start),
          "says \"\(said)\": say symbol file, as the setup, the help and the upload route do, since one thing has "
            + "one name"))
    }
  }
  if read.count < 100 {
    findings.append(
      Finding(
        place: "git ls-files",
        message:
          "names \(read.count) text files, want the documents, both SDKs and the sources, so the check "
          + "of a symbol file's name reads too little: run RunGateChecks from the repository's root"
      ))
  }
  return findings
}

// MARK: - Keys in a program's words

/// A program's words are every user's of the machine to read while it runs, so no text shows or runs one with a key or a
/// token among them: an `Authorization` header as a word of `-H`, or kept in a variable or first in a list, from where it
/// becomes one; curl's own word for a token; and a key's variable that is set among the words of another program.
///
/// It reads one line, and those that a `\` joins to it, up to `longestLine` before the variable, and knows no shell. So it
/// does not tell a header that a function takes and gives on, a list of words that goes on over lines, a key's variable by
/// another name, one that another program than those of `programsThatSet` is given, or a program whose name stands in a
/// variable; and `environment:` anywhere before the variable clears it.
///
/// It may refuse a sound line too, as it takes neither `$(…)`, `` `…` ``, `>(…)` nor `{ …; }` for a command of its own, and
/// a word that is a program's name for that program wherever the command has it. Such a line is written in two: the inner
/// command first, on a line of its own, its output kept in a file or a variable that the second one takes.
func keysInWords(_ files: [RepositoryFile]) -> [Finding] {
  let why =
    "puts a key in a program's words, which every user of the machine can read while it runs: "
  let inAFile =
    ": give curl the header in a file, as bash does by -H @<(printf 'Authorization: Bearer %s\\n' \"$VIGIL_TOKEN\"), or on "
    + "its input by -H @-"
  // in two parts, as this file is read by the check too
  let ofCurl = "--oauth2" + "-bearer"
  let read = files.filter { !$0.isRecordedOrOthers }
  var findings: [Finding] = []
  for file in read {
    let headers = file.bytes.offsets(of: "authorization:", foldingCase: true).compactMap { start in
      wayToBeAWord(headerAt: start, in: file.bytes).map { (start, $0 + inAFile) }
    }
    let tokens = file.bytes.offsets(of: ofCurl).map {
      ($0, "a token is curl's \(ofCurl)" + inAFile)
    }
    let variables = ["VIGIL_TOKEN", "VIGIL_KEY"].flatMap { name in
      file.bytes.offsets(of: name + "=").compactMap { start in
        programWhoseWordsSet(name, at: start, in: file.bytes).map {
          (
            start,
            "\(name) is set among the words of \($0.program): write \($0.fix(name))"
          )
        }
      }
    }
    findings += (headers + tokens + variables).map {
      finding(file.path, file.bytes.line(of: $0.0), why + $0.1)
    }
  }
  if read.count < 100 {
    findings.append(
      Finding(
        place: "git ls-files",
        message:
          "names \(read.count) files, want the documents, the scripts and the sources, so the check of keys in a "
          + "program's words reads too little: run RunGateChecks from the repository's root"))
  }
  return findings
}

/// How the header that begins at `start` is a program's word, or is to be one; nil where it is none.
private func wayToBeAWord(headerAt start: Int, in bytes: [UInt8]) -> String? {
  let before = String(decoding: bytes[..<start].suffix(40), as: UTF8.self)
  if before.contains(/(?:^|[\s"'\[(,])(?:-\w*H|--header)["']?,?[\s=\\]*(?:\$?["'])?$/) {
    return "a header is a word of -H"
  }
  let after = String(
    decoding: bytes[start...].dropFirst("authorization:".count).prefix(10), as: UTF8.self)
  guard after.contains(/^\\?\s*bearer/.ignoresCase()),
    before.contains(/(?:[^=!]=\s*(?:\$?["'])?|\[\s*["']|=\(\s*(?:\$?["'])?)$/)
  else { return nil }
  return "a header is kept in a variable or a list, from where it becomes a word"
}

/// A program that sets a variable for another by its words, or has a shell run them.
private struct ProgramThatSets: Sendable {
  let program: String
  /// How the variable of a name is handed on instead, with the program's words free of it.
  let fix: @Sendable (_ name: String) -> String
}

private let programsThatSet = [
  ProgramThatSets(program: "env") { "\($0)=… <program>" },
  ProgramThatSets(program: "docker") { "\($0)=… docker run -e \($0) …" },
  ProgramThatSets(program: "sudo") { "\($0)=… sudo --preserve-env=\($0) <program>" },
  // what -E sets is a property of the unit, which every user can read
  ProgramThatSets(program: "systemd-run") {
    "systemd-run -p EnvironmentFile=<a file that root alone reads and that sets \($0)> <program>"
  },
  // its own environment stays on this machine
  ProgramThatSets(program: "ssh") {
    "in bash: ssh <host> 'IFS= read -r \($0) && export \($0) && <program>' <<<\"$\($0)\""
  },
]

/// A line is read from its start, and from this many bytes before the variable where it is longer, which none is that
/// anybody wrote.
private let longestLine = 1 << 16

/// The program among whose words the variable `name` is set at `start`; nil where it is set for the program itself.
private func programWhoseWordsSet(_ name: String, at start: Int, in bytes: [UInt8])
  -> ProgramThatSets?
{
  let (lineEnd, backslash) = (UInt8(ascii: "\n"), UInt8(ascii: "\\"))
  var first = start
  while first > 0, start - first < longestLine,
    bytes[first - 1] != lineEnd || (first > 1 && bytes[first - 2] == backslash)
  { first -= 1 }
  let line = String(decoding: bytes[first..<start], as: UTF8.self).replacing("\\\n", with: " ")
  let value = String(
    decoding: bytes[start...].dropFirst(name.utf8.count + 1).prefix(8), as: UTF8.self)
  return programThatSets(after: line, value: value)
}

/// The program whose words the end of `before` stands in, where `value` comes next. A value that the shell which reads
/// this line hands on as it stands, in single quotes or behind a `\`, is judged as the shell reads it that it is handed to.
/// A shell reads bytes, so a quote or a sign is one whatever mark is combined with it.
private func programThatSets(after text: String, value: String) -> ProgramThatSets? {
  let before = text.unicodeScalars
  var quote: Unicode.Scalar?
  // what follows the last separator that is not quoted, and what follows the quote that is open
  var command = before.startIndex
  var quoted = before.startIndex
  // the command that a `<(` stands in, which goes on after its `)`
  var outer: String.Index?
  // whether the word of a `<<<` is being read, which is the input and no word
  var isInput = false
  var at = before.startIndex
  while at < before.endIndex {
    let next = before.index(after: at)
    let rest = before[at...]
    switch (before[at], quote) {
    case ("\\", nil), ("\\", "\""):
      at = next < before.endIndex ? before.index(after: next) : next
      continue
    case ("'", nil), ("\"", nil): (quote, quoted) = (before[at], next)
    case (let ending, let open?) where ending == open: quote = nil
    case ("<", nil) where rest.starts(with: "<<<".unicodeScalars):
      isInput = true
      at = rest.dropFirst(3).firstIndex { $0 != " " } ?? before.endIndex
      continue
    case ("<", nil) where rest.starts(with: "<(".unicodeScalars):
      (outer, command) = (command, before.index(after: next))
    case (")", nil):
      if let resumed = outer { (command, outer) = (resumed, nil) }
    case (" ", nil): isInput = false
    case (";", nil), ("|", nil): (command, isInput) = (next, false)
    // no `>&`, `<&` or `&>`, and no `&output` of Swift's
    case ("&", nil)
    where !(before[..<at].last.map { "<>".unicodeScalars.contains($0) } ?? false)
      && (before[next...].first.map { " &".unicodeScalars.contains($0) } ?? true):
      (command, isInput) = (next, false)
    default: break
    }
    at = next
  }
  guard !isInput else { return nil }
  if quote == "'", value.contains(/^[\\"]*\$/.matchingSemantics(.unicodeScalar)) {
    return programThatSets(after: String(before[quoted...]), value: value)
  }
  if quote == "\"", value.contains(/^(?:\\")?\\\$/.matchingSemantics(.unicodeScalar)) {
    return programThatSets(
      after: unescaped(String(before[quoted...])), value: unescaped(value))
  }
  let words = String(before[command...])
  // what a function is given as the environment is no word
  guard !words.contains("environment:") else { return nil }
  // a name before `:` or `=` is a variable's or an argument's
  for word in words.matches(of: /(?:^|[^.\w])([a-z]+(?:-run)?)\b(?!\s*[:=])/) {
    if let known = programsThatSet.first(where: { $0.program == word.output.1 }) { return known }
  }
  // an option may take a word of its own, as `-o pipefail` does
  let ofAShell =
    /(?:^|[^.\w])((?:ba|da|z|k)?sh)\b["',\s]+(?:[-+]+\w[\w-]*["',\s]+(?:[^\-+\s"',][^\s"',]*["',\s]+)?)*-\w*c\b/
  guard let shell = words.firstMatch(of: ofAShell).map({ String($0.output.1) }) else { return nil }
  return ProgramThatSets(program: shell) { "\($0)=… \(shell) -c '<program>'" }
}

/// What double quotes make of `text`.
private func unescaped(_ text: String) -> String {
  text.replacing(/\\([\\"$`])/.matchingSemantics(.unicodeScalar)) { $0.output.1 }
}

// MARK: - The notices

/// What the first line of a Swift file translated from another project's source ends with, after its copyright and
/// licence.
let portMark = "(THIRD_PARTY_NOTICES.md)."

/// A Swift file translated from another project's source says so in its first line, and THIRD_PARTY_NOTICES.md names
/// it in its upstream's row: the file, `{A,B}.swift` or `*.swift` of its folder, in backticks.
func unnoticedPorts(_ files: [RepositoryFile]) -> [Finding] {
  let noticesPath = "THIRD_PARTY_NOTICES.md"
  guard let notices = files.first(where: { $0.path == noticesPath }) else {
    return [
      Finding(
        place: noticesPath,
        message:
          "is not among the files read, and each ported file's upstream and licence are named there: "
          + "restore it")
    ]
  }
  let noticed = #/`((?:server|sdk)/[\w\/]+/)(\{[\w,+]+\}|[\w*+]+)\.swift`/#
  var named: Set<String> = []
  for match in notices.text.matches(of: noticed) {
    for name in match.output.2.split(whereSeparator: { "{},".contains($0) }) {
      named.insert("\(match.output.1)\(name).swift")
    }
  }
  var findings: [Finding] = []
  var ported = 0
  for file in files where file.fileExtension == ".swift" && !file.isRecordedOrOthers {
    let firstLine = file.bytes.prefix { $0 != UInt8(ascii: "\n") }
    guard firstLine.starts(with: "//".utf8),
      firstLine.suffix(portMark.utf8.count).elementsEqual(portMark.utf8)
    else { continue }
    ported += 1
    let folder = file.path.split(separator: "/").dropLast().joined(separator: "/")
    if !named.contains(file.path), !named.contains("\(folder)/*.swift") {
      findings.append(
        finding(
          file.path, 1,
          "says it is ported and \(noticesPath) does not name it: add `\(file.path)` to its upstream's row "
            + "there"))
    }
  }
  if ported == 0 {
    findings.append(
      Finding(
        place: "git ls-files",
        message:
          "names no Swift file whose first line ends \(portMark), so the check of the notices reads "
          + "none: run RunGateChecks from the repository's root"))
  }
  return findings
}

// MARK: - Fixtures

/// A binary built for a test holds the paths it was built at, and a file under a testdata folder names no person's
/// account: one built before that was held has the path overwritten in place by a neutral one padded to its length, so
/// its addresses and ids are those its recorded reports name.
func accountsInFixtures(_ files: [RepositoryFile]) -> [Finding] {
  // directories that are no person's
  let allowed: Set<String> = ["shared", "Shared"]
  // a home directory in a path: an account's name follows
  let homes = ["/Users/", "/home/", "-home-"]
  let fixtures = files.filter(\.isUnderTestdata)
  var findings: [Finding] = []
  for file in fixtures {
    let bytes = file.bytes
    var first: Range<Int>?
    for home in homes {
      for start in bytes.offsets(of: home) where start < first?.lowerBound ?? bytes.count {
        let account = bytes[(start + home.utf8.count)...].prefix {
          isWord($0) || $0 == UInt8(ascii: ".")
        }
        if account.isEmpty || allowed.contains(String(decoding: account, as: UTF8.self)) {
          continue
        }
        first = start..<account.endIndex
      }
    }
    guard let first else { continue }
    let path = String(decoding: bytes[first], as: UTF8.self)
    findings.append(
      Finding(
        place: file.path,
        message:
          "holds the path \(path), which names an account: build it from a path that names none"))
  }
  if fixtures.isEmpty {
    findings.append(
      Finding(
        place: "git ls-files",
        message:
          "names no file under a testdata folder, so the check of the fixtures reads none: run "
          + "RunGateChecks from the repository's root"))
  }
  return findings
}

// MARK: - Sentry

/// The build files the server, the gate, the SDKs and the end-to-end app are built from, which the check must read.
let buildFilesRead = [
  "Package.swift", "sdk/swift/Package.swift", "server/Package.swift",
  "server/Package.resolved",
  "checks/Package.swift", "checks/Package.resolved", "sdk/swift-server/Package.swift",
  "sdk/swift-server/Package.resolved", "sdk/android/build.gradle",
  "sdk/android/settings.gradle", "e2e/android/build.gradle", "e2e/android/settings.gradle",
  "e2e/android/app/build.gradle",
]

/// An app takes vigil's own SDK and the server answers its own wire format: no build file takes a module, a
/// plugin or a package of Sentry's. The ported files name their source in their headers, which this does not read.
func sentryInBuildFiles(_ files: [RepositoryFile]) -> [Finding] {
  let buildNames: Set<String> = ["Package.swift", "Package.resolved"]
  let read = files.filter {
    !$0.isUnderTestdata && (buildNames.contains($0.name) || $0.fileExtension == ".gradle")
  }
  var findings: [Finding] = []
  for file in read where !file.bytes.offsets(of: "sentry", foldingCase: true).isEmpty {
    for line in numberedLines(file.text) where line.text.lowercased().contains("sentry") {
      findings.append(
        finding(
          file.path, line.number,
          "names sentry: remove the line, since no SDK, service or wire format of Sentry's is used, in an app, "
            + "in CI or here"))
    }
  }
  for path in buildFilesRead where !read.contains(where: { $0.path == path }) {
    findings.append(
      Finding(
        place: path,
        message:
          "is not among the build files read, so the check of Sentry's reads too little: run "
          + "RunGateChecks from the repository's root, or correct buildFilesRead in "
          + "checks/Sources/GateChecks/RepositoryChecks.swift if the file moved"))
  }
  return findings
}

// MARK: - The SDKs' and the gate's dependencies

/// An app that takes the SDK takes nothing with it but Kotlin's own serialization, which depends on the Kotlin
/// standard library alone (server/SPEC.md 5.1): the SDK serves other apps too, and one library brings its own (a
/// Connect client brought five into an app). The Swift SDK takes nothing beyond VigilWire, its own module, and so
/// does VigilWireServer, the server's side of the API, which the SDK's own package holds and the root's leaves out, as it
/// does that of the servers' API. The servers' SDK takes `serverSDKPackages` alone, and in the root's package, which an
/// app takes too, under the trait Server.
func sdkDependencies(_ files: [RepositoryFile]) -> [Finding] {
  var findings: [Finding] = []
  let gradlePath = "sdk/android/build.gradle"
  if let gradle = files.first(where: { $0.path == gradlePath }) {
    findings += gradleDependencies(gradle.text, path: gradlePath)
  } else {
    findings.append(missingManifest(gradlePath, "the Android SDK's"))
  }
  for wanted in [SwiftSDKManifest.root, .sdk] {
    let path = wanted.path
    if let manifest = files.first(where: { $0.path == path }) {
      findings += swiftSDKManifest(manifest.text, wanted)
    } else {
      findings.append(missingManifest(path, "the Swift SDK's"))
    }
  }
  if let manifest = files.first(where: { $0.path == SwiftSDKManifest.servers.path }) {
    findings += serverSDKManifest(manifest.text)
  } else {
    findings.append(missingManifest(SwiftSDKManifest.servers.path, "the servers' SDK's"))
  }
  return findings
}

private let kotlinFileCalls = kotlinSDKFolder + "java/vigil/sdk/Files.kt"

/// The calls of java.io.File that change files or list a folder and answer a failure by a false or a null, in the Android SDK's sources but the one file
/// that reads what they answer: a call whose answer nobody reads takes a batch that stays for one that went, and a folder
/// that does not list for an empty queue. Known by the name alone, after a `.` where a parenthesis or a brace opens
/// behind it, as a property may have the name too, and after a `::` always; so one inside `with(file)` passes.
func silentFileCalls(_ files: [RepositoryFile]) -> [Finding] {
  let call =
    #/(?:::|\.(?=\w+\s*[({]))(delete|deleteRecursively|mkdirs?|renameTo|listFiles|list|createNewFile)\b/#
  let fixes = [
    "delete": "deleteOrThrow(file)", "deleteRecursively": "deleteOrThrow(file)",
    "mkdir": "makeFolder(dir)", "mkdirs": "makeFolder(dir)", "renameTo": "renameOrThrow(from, to)",
    "listFiles": "filesIn(dir)", "list": "filesIn(dir)",
    "createNewFile": "writeAtomically(file, bytes)",
  ]
  return files.filter {
    $0.path.hasPrefix(kotlinSDKFolder) && $0.fileExtension == ".kt" && $0.path != kotlinFileCalls
  }.flatMap { file in
    numberedLines(kotlinCodeOf(file.text)).flatMap { line in
      line.text.matches(of: call).map {
        let name = String($0.1)
        return finding(
          file.path, line.number,
          "\(name) answers a failure of the disk by a value that a caller can pass over: write "
            + "\(fixes[name] ?? "a call that throws"), of \(kotlinFileCalls), which throws, and the recorder says it and stops"
        )
      }
    }
  }
}

private func missingManifest(_ path: String, _ whose: String) -> Finding {
  Finding(
    place: path,
    message:
      "is not among the files read, and \(whose) dependencies are read from it: run RunGateChecks from "
      + "the repository's root")
}

/// The Android SDK's dependencies, in every top-level `dependencies {` block (Gradle takes them all), each a line of
/// the block's own, and the plugins it applies, by `id`, `alias`, `kotlin(…)` or `apply` in any spelling.
func gradleDependencies(_ gradle: String, path: String) -> [Finding] {
  var findings: [Finding] = []
  let lines = numberedLines(gradle)
  // the word anywhere in a line but in a comment after `//` (an address's `://` begins none): a block inside
  // `subprojects {`, on one line, after a block comment or given as a variable is refused below, as its dependencies
  // are the SDK's too. A simple boundary, as Unicode's has none at the point of `project.dependencies`
  let opening = #/(?::\/\/|(?!\/\/).)*\bdependencies\b/#.wordBoundaryKind(.simple)
  let opens = lines.indices.filter { lines[$0].text.prefixMatch(of: opening) != nil }
  guard !opens.isEmpty else {
    return [
      Finding(
        place: path,
        message:
          "has no line `dependencies {`, so the check of the Android SDK's dependencies reads none: "
          + "write its dependencies in that block")
    ]
  }
  let serialization =
    #/implementation 'org\.jetbrains\.kotlinx:kotlinx-serialization-json:[0-9.]+'/#
  var taken = 0
  for open in opens {
    guard lines[open].text.wholeMatch(of: #/dependencies\s*\{\s*/#) != nil else {
      findings.append(
        finding(
          path, lines[open].number,
          "opens a dependencies block as `\(lines[open].text)`, which the check of the Android SDK's dependencies "
            + "does not read: write `dependencies {` alone, at the start of its line, and each dependency on a "
            + "line of its own"
        ))
      continue
    }
    // the braces open at the start of each line: 1 is the block's own, more a dependency's own block
    var depth = 1
    for line in lines[(open + 1)...] {
      let isTheBlocks = depth == 1
      depth += line.text.count { $0 == "{" } - line.text.count { $0 == "}" }
      if depth <= 0 { break }
      let words = line.text.drop { $0 == " " || $0 == "\t" }
      if !isTheBlocks || words.isEmpty || words.hasPrefix("testImplementation ")
        || words.hasPrefix("//")
      {
        continue
      }
      if words.wholeMatch(of: serialization) != nil {
        taken += 1
        continue
      }
      findings.append(
        finding(
          path, line.number,
          "takes `\(words)`: remove it, since an app gets the SDK with no dependency but "
            + "kotlinx-serialization-json"))
    }
  }
  if taken != 1 {
    findings.append(
      Finding(
        place: path,
        message:
          "takes kotlinx-serialization-json \(taken) times, want once: the SDK encodes its batches with "
          + "it"))
  }
  // the words anywhere in a line, as `dependencies` above; `kotlin {` is the language's settings and no plugin
  let applying = #/(?::\/\/|(?!\/\/).)*\b(?:id|apply|alias|kotlin(?=\s*\())\b/#
    .wordBoundaryKind(.simple)
  let plugins = lines.map(\.text).filter { $0.prefixMatch(of: applying) != nil }
  let pluginID = #/['"]([^'"]+)['"]/#
  let wanted = ["com.android.library", "org.jetbrains.kotlin.plugin.serialization"]
  // every id of a line, as one line may apply two
  if plugins.map({ $0.matches(of: pluginID).map { String($0.output.1) } }) != wanted.map({ [$0] }) {
    findings.append(
      Finding(
        place: path,
        message:
          "applies the plugins \(plugins.map { $0.drop { $0 == " " } }.joined(separator: ", ")), "
          + "want com.android.library then org.jetbrains.kotlin.plugin.serialization alone: a plugin is a dependency "
          + "of the app's build"))
  }
  return findings
}

/// The calls a manifest makes, read as Swift: `.package(…)` and `.target(name:dependencies:)`.
/// A dependency of a target, as a manifest writes it.
private enum TargetDependency {
  /// `"Name"` or `.byName(name: "Name")`, two spellings of one: a target of the package, or a product of one it takes.
  case name(String)
  /// `.product(…)`, which `ManifestCalls.products` holds.
  case product
  /// Anything else, a constant's name among it: what it takes is not known.
  case unread

  init(_ expression: ExprSyntax) {
    if let name = stringLiteral(expression) {
      self = .name(name)
      return
    }
    let call = expression.as(FunctionCallExprSyntax.self)
    let member = call?.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
    let name = call?.arguments.first { $0.label?.text == "name" }?.expression
    if member == "byName", let name = name.flatMap(stringLiteral) {
      self = .name(name)
    } else if member == "product" {
      self = .product
    } else {
      self = .unread
    }
  }

  var name: String? {
    guard case .name(let name) = self else { return nil }
    return name
  }

  var isProduct: Bool {
    guard case .product = self else { return false }
    return true
  }
}

private final class ManifestCalls: SyntaxVisitor {
  /// Each `.package(…)`: its line, and its `url:` or `path:` when that is one string literal.
  var packages: [(line: Int, source: String?)] = []
  /// Each `.product(name:package:condition:)`: its line, its names when both are string literals, and its condition as
  /// it is written, without its spaces.
  var products: [(line: Int, name: String?, package: String?, condition: String?)] = []
  /// Each target of any kind but a test's, with its dependencies.
  var targets: [(name: String, dependencies: [TargetDependency])] = []
  /// Each `.default(enabledTraits:)`: its line, and the traits as they are written, without their spaces.
  var defaultTraits: [(line: Int, enabled: String)] = []
  let converter: SourceLocationConverter

  init(_ tree: SourceFileSyntax, path: String) {
    converter = SourceLocationConverter(fileName: path, tree: tree)
    super.init(viewMode: .sourceAccurate)
  }

  override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
    // with its type written out too: `Package.Dependency.package(…)` is the same call as `.package(…)`
    guard let member = node.calledExpression.as(MemberAccessExprSyntax.self) else {
      return .visitChildren
    }
    func argument(_ label: String) -> ExprSyntax? {
      node.arguments.first { $0.label?.text == label }?.expression
    }
    switch member.declName.baseName.text {
    case "package":
      let source = (argument("url") ?? argument("path")).flatMap(stringLiteral)
      packages.append((node.startLocation(converter: converter).line, source))
    case "product":
      products.append(
        (
          node.startLocation(converter: converter).line, argument("name").flatMap(stringLiteral),
          argument("package").flatMap(stringLiteral),
          (argument("condition")?.trimmedDescription).map { $0.filter { !$0.isWhitespace } }
        ))
    case "target", "executableTarget", "macro", "plugin", "binaryTarget", "systemLibrary":
      let dependencies = argument("dependencies").map { list in
        list.as(ArrayExprSyntax.self)?.elements.map { TargetDependency($0.expression) } ?? [.unread]
      }
      targets.append((argument("name").flatMap(stringLiteral) ?? "", dependencies ?? []))
    case "default":
      if let enabled = argument("enabledTraits") {
        defaultTraits.append(
          (
            node.startLocation(converter: converter).line,
            enabled.trimmedDescription.filter { !$0.isWhitespace }
          ))
      }
    default:
      break
    }
    return .visitChildren
  }
}

func stringLiteral(_ expression: ExprSyntax) -> String? {
  guard let literal = expression.as(StringLiteralExprSyntax.self) else { return nil }
  var text = ""
  for segment in literal.segments {
    guard let plain = segment.as(StringSegmentSyntax.self) else { return nil }
    text += plain.content.text
  }
  return text
}

private func calls(of manifest: String, path: String) -> ManifestCalls {
  let tree = Parser.parse(source: manifest)
  let calls = ManifestCalls(tree, path: path)
  calls.walk(tree)
  return calls
}

/// A manifest of a Swift SDK's, and the targets it holds beside its tests', in any order.
struct SwiftSDKManifest {
  let path: String
  /// Each target, with the names it depends on: its API's own types, which take nothing themselves, and neither API's the
  /// other's. The servers' SDK also takes the target that refuses it without its trait, and products, which
  /// `serversPackages` reads.
  let targets: [(name: String, takes: [String])]
  /// Why, in the refusal.
  let said: String

  /// The package an app and a server take.
  static let root = SwiftSDKManifest(
    path: "Package.swift",
    targets: [
      ("VigilWire", []), ("VigilSDK", ["VigilWire"]), ("VigilServerWire", []),
      ("VigilServerTrait", []), (Role.serversSDK, ["VigilServerTrait", "VigilServerWire"]),
    ],
    said:
      "VigilWire, VigilSDK, VigilServerWire, VigilServerTrait and VigilServer alone: an app's batch's types and its "
      + "SDK, and a server's, with what refuses a build of its SDK without the trait"
  )
  /// The SDK's own package, which also holds the server's side of the API and the servers' API, as OneRPC writes them
  /// beside the types; the root's leaves the servers' sides out.
  static let sdk = SwiftSDKManifest(
    path: "sdk/swift/Package.swift",
    targets: [
      ("VigilWire", []), ("VigilSDK", ["VigilWire"]), ("VigilWireServer", ["VigilWire"]),
      ("VigilServerWire", []), ("VigilServerWireServer", ["VigilServerWire"]),
    ],
    said:
      "VigilWire, VigilSDK, VigilWireServer, VigilServerWire and VigilServerWireServer alone: the batch's types, "
      + "which the server takes too, the SDK, the server's side of the API, which OneRPC writes beside the types, and "
      + "the servers' API, its types and its server's side")
  /// The servers' SDK's own package, which takes the servers' API as a product of the one above.
  static let servers = SwiftSDKManifest(
    path: "sdk/swift-server/Package.swift",
    targets: [("VigilServerTrait", []), (Role.serversSDK, ["VigilServerTrait"])],
    said:
      "VigilServerTrait and VigilServer alone: the servers' SDK, with what refuses a build of it without the trait"
  )
}

/// The condition each product of a package has in the root's manifest: SwiftPM then resolves no package for one who
/// takes it without the trait.
private let underTheTrait = #".when(traits:["Server"])"#

func swiftSDKManifest(_ manifest: String, _ wanted: SwiftSDKManifest) -> [Finding] {
  let path = wanted.path
  let calls = calls(of: manifest, path: path)
  var findings =
    path == SwiftSDKManifest.root.path
    ? serversPackages(
      calls, path: path, of: serverSDKPackages.filter { $0.source.hasPrefix("https:") },
      areUnderTheTrait: true)
    : calls.packages.map {
      finding(
        path, $0.line,
        "names a package with .package(…): remove it, since an app gets the SDK with no dependency")
    }
  findings += calls.defaultTraits.filter { $0.enabled != "[]" }.map {
    finding(
      path, $0.line,
      "enables the traits \($0.enabled) by default: write .default(enabledTraits: []), or every app that takes vigil's "
        + "SDK resolves and pins the servers' packages")
  }
  return findings + sdkTargets(calls, wanted)
}

/// The manifest declares the targets `wanted` and no other, and each depends on those of its own alone: a further one of
/// either is one more in every build that takes the SDK.
private func sdkTargets(_ calls: ManifestCalls, _ wanted: SwiftSDKManifest) -> [Finding] {
  let path = wanted.path
  var findings: [Finding] = []
  let names = calls.targets.map(\.name)
  if names.sorted() != wanted.targets.map(\.name).sorted() {
    findings.append(
      Finding(place: path, message: "has the targets \(names), want \(wanted.said)"))
  }
  for target in calls.targets {
    let own = wanted.targets.first { $0.name == target.name }?.takes ?? []
    let isServersSDK = target.name == Role.serversSDK
    let dependencies = target.dependencies.filter { !isServersSDK || !$0.isProduct }.map(\.name)
    guard Set(dependencies) != Set(own), isServersSDK || !dependencies.isEmpty else { continue }
    findings.append(
      Finding(
        place: path,
        message:
          "\(target.name) depends on \(dependencies.map { $0 ?? "<not a string literal>" }), want "
          + (own.isEmpty
            ? "none" : "nothing but \(own.map { "\"\($0)\"" }.joined(separator: " and "))")
          + (["VigilWire", "VigilSDK"].contains(target.name)
            ? ": an app gets the SDK with no dependency"
            : isServersSDK
              ? " and products: the first says which trait is off where a server forgot it, and is compiled before "
                + "VigilServer as that depends on it"
              : ": each API is of its own types, and neither side of one takes a package or the other API")
      ))
  }
  return findings
}

/// The packages the servers' SDK takes, each with the products of it (server/SPEC.md 5.4): the two APIs every server's
/// library logs and traces through, the client it sends with, that client's own base, whose types its requests and
/// answers are, and the servers' API.
let serverSDKPackages: [(source: String, name: String, products: Set<String>)] = [
  ("../swift", "swift", ["VigilServerWire"]),
  ("https://github.com/apple/swift-log.git", "swift-log", ["Logging"]),
  (
    "https://github.com/apple/swift-distributed-tracing.git", "swift-distributed-tracing",
    ["Tracing"]
  ),
  (
    "https://github.com/swift-server/async-http-client.git", "async-http-client",
    ["AsyncHTTPClient"]
  ),
  ("https://github.com/apple/swift-nio.git", "swift-nio", ["NIOCore", "NIOHTTP1"]),
]

/// A server builds the SDK in its own process: a package the SDK takes is one more of that server's, resolved with its
/// own.
func serverSDKManifest(_ manifest: String) -> [Finding] {
  let wanted = SwiftSDKManifest.servers
  let calls = calls(of: manifest, path: wanted.path)
  return serversPackages(
    calls, path: wanted.path, of: serverSDKPackages, areUnderTheTrait: false)
    + sdkTargets(calls, wanted)
}

/// The manifest at `path` takes the packages `taken` and the products of each that the servers' SDK does, and no other:
/// `areUnderTheTrait`, each product under the condition that an app's build does not meet.
private func serversPackages(
  _ calls: ManifestCalls, path: String,
  of taken: [(source: String, name: String, products: Set<String>)], areUnderTheTrait: Bool
) -> [Finding] {
  var findings = calls.packages.filter { package in
    !taken.contains { $0.source == package.source }
  }.map {
    finding(
      path, $0.line,
      "takes the package \($0.source ?? "<not a string literal>"): remove it, since a server gets the SDK with "
        + "\(taken.map(\.source).joined(separator: ", ")) alone"
        + (areUnderTheTrait ? ", and an app with none" : ""))
  }
  for wanted in taken where !calls.packages.contains(where: { $0.source == wanted.source }) {
    findings.append(
      Finding(
        place: path,
        message:
          "names no .package of \"\(wanted.source)\", so the check of the servers' SDK's dependencies reads less than "
          + "there is: write it as one string literal, or remove it from serverSDKPackages in "
          + "checks/Sources/GateChecks/RepositoryChecks.swift if the SDK takes it no more"))
  }
  for product in calls.products {
    let name = product.name ?? "<not a string literal>"
    let package = product.package ?? "<not a string literal>"
    guard taken.contains(where: { $0.name == package && $0.products.contains(name) }) else {
      // the library the package itself offers is a `.library`, so each `.product` is one it takes
      findings.append(
        finding(
          path, product.line,
          "takes the product \(name) of \(package): remove it, since the SDK takes "
            + taken.flatMap { $0.products.sorted() }.joined(separator: ", ") + " alone"))
      continue
    }
    if areUnderTheTrait, product.condition != underTheTrait {
      findings.append(
        finding(
          path, product.line,
          "takes the product \(name) of \(package) "
            + (product.condition.map { "under the condition \($0)" } ?? "with no condition")
            + ": write condition: .when(traits: [\"Server\"]) in it, or every app that takes vigil's SDK resolves and "
            + "pins \(package) with all it takes"))
    }
  }
  return findings
}

/// A Package.resolved, what this reads of it.
private struct ResolvedPackages: Decodable {
  struct Pin: Decodable {
    struct State: Decodable, Equatable {
      var version: String?
      /// None of a package a registry gave.
      var revision: String?
    }
    var identity: String
    var state: State
  }
  var pins: [Pin]
}

/// The servers' SDK asks for its packages by their floors, so SwiftPM resolves its own tests to whatever is newest on the
/// day: each package the server's build has too is pinned as there, or one run of the gate would test the SDK on two sets
/// of versions, its unit tests and the root's build, which takes these pins (one-gate.json, `root-build`), on one and the
/// acceptance tests on the other.
func serverSDKPins(_ files: [RepositoryFile]) -> [Finding] {
  let sdk = "sdk/swift-server/Package.resolved"
  let server = "server/Package.resolved"
  var resolved: [[ResolvedPackages.Pin]] = []
  for path in [sdk, server] {
    guard let file = files.first(where: { $0.path == path }),
      let read = try? JSONDecoder().decode(ResolvedPackages.self, from: Data(file.bytes))
    else {
      return [
        Finding(
          place: path,
          message:
            "is no Package.resolved this reads, so the servers' SDK's packages are not compared with the server's: run "
            + "swift package --package-path \(path.split(separator: "/").dropLast().joined(separator: "/")) resolve"
        )
      ]
    }
    resolved.append(read.pins)
  }
  var findings: [Finding] = []
  var compared = 0
  for pin in resolved[0] {
    guard let own = resolved[1].first(where: { $0.identity == pin.identity }) else { continue }
    compared += 1
    guard own.state != pin.state else { continue }
    // a tag made again is one version of two revisions
    func said(_ state: ResolvedPackages.Pin.State) -> String {
      [state.version, state.revision.map { "revision \($0)" }].compactMap { $0 }
        .joined(separator: ", ")
    }
    findings.append(
      Finding(
        place: sdk,
        message:
          "pins \(pin.identity) at \(said(pin.state)), and \(server) at \(said(own.state)): write the \"state\" of "
          + "\(server) there, as the SDK is tested on the versions the server's acceptance tests run it with"
      ))
  }
  if compared == 0 {
    findings.append(
      Finding(
        place: sdk,
        message:
          "names no package \(server) does, so none is compared: correct serverSDKPins in checks/Sources/GateChecks/RepositoryChecks.swift if either moved"
      ))
  }
  return findings
}

/// The packages checks/, the gate's own package, takes, kept from the server's build by being a package of its own:
/// swift-syntax for its checks, OneRPC for GenerateAPI, and ProcessRunner, which starts and ends the programs they run.
let gatePackages = [
  "https://github.com/swiftlang/swift-syntax.git", "https://github.com/at-least/one-rpc.git",
  "https://github.com/at-least/process-runner.git",
]

/// The server's dependencies are those server/SPEC.md section 10 lists and no other. The server package's are held
/// by the manifest check, which reads what `swift package dump-package` gives; checks/, the gate's own package, which this
/// reads as Swift, takes `gatePackages` alone.
func gateDependencies(_ files: [RepositoryFile]) -> [Finding] {
  let path = "checks/Package.swift"
  guard let manifest = files.first(where: { $0.path == path }) else {
    return [missingManifest(path, "checks/'s")]
  }
  let packages = calls(of: manifest.text, path: path).packages
  var findings = packages.filter { !gatePackages.contains($0.source ?? "") }.map {
    finding(
      path, $0.line,
      "takes the package \($0.source ?? "<not a string literal>"): remove it, since checks/ takes "
        + "\(gatePackages.joined(separator: " and ")) alone and is otherwise its own code")
  }
  for wanted in gatePackages where !packages.contains(where: { $0.source == wanted }) {
    findings.append(
      Finding(
        place: path,
        message:
          "names no .package(url: \"\(wanted)\", …), so the check of the dependencies of checks/ reads "
          + "none: write the package's URL as one string literal"))
  }
  return findings
}

// MARK: - The tests' folders

/// A package's tests, and the one way that each of them has a folder of its own.
private struct TestsOfAPackage: Sendable {
  /// What the path of each of its tests begins with.
  var place: String
  /// The names by which a test takes the temporary folder itself, or makes something there.
  var names: [String]
  /// The one file of `place` that may take it, as it gives the others their folders; nil where that is none of the tests'.
  var givesTheFolders: String?
  /// The mend as the text to write, in the test target of a name.
  var mend: @Sendable (_ target: String) -> String
}

private let swiftNames = [".temporaryDirectory", "NSTemporaryDirectory", "mkdtemp"]
private let kotlinNames = [
  "createTempDirectory", "createTempFile", "createTempDir(", "java.io.tmpdir",
  // JUnit's rule made so says nothing of a folder it could not delete
  "TemporaryFolder()",
]

private let kotlinRule: @Sendable (String) -> String = { _ in
  "`import org.junit.Rule`, `import org.junit.rules.TemporaryFolder`, in the class "
    + "`@get:Rule val folder: TemporaryFolder = TemporaryFolder.builder().assureDeletion().build()`, and `folder.root` in the test"
}

private let testsOfThePackages = [
  TestsOfAPackage(
    place: "server/Tests/", names: swiftNames,
    mend: {
      "`import VigilHarness`, `try await withFolder { folder in … }` in the test, and \"VigilHarness\" among the "
        + "dependencies of \($0) in server/Package.swift"
    }),
  TestsOfAPackage(
    place: "checks/Tests/", names: swiftNames,
    mend: {
      "`import TestFolder`, `try withFolder { folder in … }` in the test, and \"TestFolder\" among the dependencies of "
        + "\($0) in checks/Package.swift"
    }),
  TestsOfAPackage(
    place: "sdk/swift/Tests/", names: swiftNames,
    givesTheFolders: "sdk/swift/Tests/VigilSDKTests/Support.swift",
    mend: { _ in
      "`@Test(.ownFolder)` before the test's `func` and `let folder = try temporaryDirectory()` in it, both of the "
        + "target's own Support.swift"
    }),
  // its tests make no file yet, and it can depend on neither of the packages that have a `withFolder`
  TestsOfAPackage(
    place: "sdk/swift-server/Tests/", names: swiftNames,
    givesTheFolders: "sdk/swift-server/Tests/VigilServerTests/TestFolder.swift",
    mend: { _ in
      "`try withFolder { folder in … }` in the test, and, where the package has none yet, that function in "
        + "sdk/swift-server/Tests/VigilServerTests/TestFolder.swift, the one file there that may take the temporary "
        + "folder: a copy of checks/Sources/TestFolder/TestFolder.swift without its two `public`"
    }),
  TestsOfAPackage(place: "sdk/android/src/test/", names: kotlinNames, mend: kotlinRule),
  TestsOfAPackage(place: "e2e/trace/", names: kotlinNames, mend: kotlinRule),
]

/// A test that makes a file or a folder in the temporary folder by itself leaves it there where it fails, or always, and
/// each run adds to it: a folder of the test's own is deleted at its end, by one way a package. It goes by the names of
/// `swiftNames` and `kotlinNames` alone.
func testFolders(_ files: [RepositoryFile]) -> [Finding] {
  testsOfThePackages.flatMap { tests -> [Finding] in
    let read = files.filter {
      $0.path.hasPrefix(tests.place) && [".swift", ".kt"].contains($0.fileExtension)
    }
    guard !read.isEmpty else {
      return [
        Finding(
          place: tests.place,
          message:
            "holds no test among the files read, so the check of the tests' folders reads too little: run RunGateChecks "
            + "from the repository's root, or correct testsOfThePackages in "
            + "checks/Sources/GateChecks/RepositoryChecks.swift if the tests moved")
      ]
    }
    return read.filter { $0.path != tests.givesTheFolders }.flatMap { file in
      let target = file.path.dropFirst(tests.place.count).prefix { $0 != "/" }
      return tests.names.flatMap { name in
        file.bytes.offsets(of: name).map {
          finding(
            file.path, file.bytes.line(of: $0),
            "\(name) in a test, whose files may stay in the temporary folder after it: make them in a folder of the test's "
              + "own, deleted at its end. Write \(tests.mend(String(target)))")
        }
      }
    }
  }
}
