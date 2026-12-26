import Foundation
import Testing
import VigilWire

@testable import VigilSDK

private func opened(_ dir: URL, bound: Int = ringBytes) throws -> Ring {
  let ring = Ring(file: dir.appending(path: "ring.lines"), bound: bound, say: { _ in })
  _ = try ring.open()
  return ring
}

private func attributes(of dir: URL) throws -> [FileAttributeKey: Any] {
  try FileManager.default.attributesOfItem(atPath: dir.appending(path: "ring.lines").path)
}

/// Over launches the ring is the newest lines in its bound, whole and in order, the oldest gone; its file never passes the
/// bound by more than a quarter.
@Test(.ownFolder) func theNewestLinesInTheBoundAreKeptOverLaunches() throws {
  let dir = try temporaryDirectory()
  var logged = 0
  var longest = 0
  for launch in 1...4 {
    let ring = try opened(dir)
    try ring.beginLaunch()
    for _ in 0..<400 {
      try ring.append(line("line \(logged) \(String(repeating: "x", count: 1_500))"))
      logged += 1
      longest = max(longest, try attributes(of: dir)[.size] as? Int ?? .max)
    }
    let kept = try ring.all().lines.compactMap { Int($0.message.split(separator: " ")[1]) }
    #expect(kept == Array((kept.first ?? 0)..<logged), "launch \(launch)")
  }
  #expect(longest <= ringBytes / 4 * 5)
  let kept = try opened(dir).all().lines
  #expect(kept.count < 400, "the oldest went")
  #expect(kept.map(\.message.utf8.count).reduce(0, +) > ringBytes / 2)
}

/// A line costs its own writing: the file is written anew once in a quarter of the bound, not at each line.
@Test(.ownFolder) func theRingIsCutOnceInAQuarterOfItsBound() throws {
  let dir = try temporaryDirectory()
  let bound = 10_000
  let ring = try opened(dir, bound: bound)
  var written = 0
  var anew = 0
  var last = try attributes(of: dir)
  for n in 0..<1_500 {
    try ring.append(line("line \(n)"))
    let now = try attributes(of: dir)
    if now[.systemFileNumber] as? Int != last[.systemFileNumber] as? Int {
      anew += 1
    } else {
      written += (now[.size] as? Int ?? 0) - (last[.size] as? Int ?? 0)
    }
    last = now
  }
  #expect(anew > 0, "it was cut")
  #expect(anew <= written / (bound / 4))
}

/// Each line is with the system as `append` returns: a process killed then has written it.
@Test(.ownFolder) func aLineIsInItsFileAsItIsAppended() throws {
  let dir = try temporaryDirectory()
  try opened(dir).append(line("the last words"))
  #expect(try kept(in: dir) == ["the last words"])
}

/// The last lines are the newest 50, over launches or of the last launch alone.
@Test(.ownFolder) func theLastLinesAreFiftyAndThoseOfTheLastLaunchItsOwn() throws {
  let dir = try temporaryDirectory()
  let first = try opened(dir)
  try first.beginLaunch()
  for n in 1...60 { try first.append(line("first \(n)")) }
  #expect(try first.lastOfTheLastLaunch().messages == (11...60).map { "first \($0)" })
  let second = try opened(dir)
  try second.beginLaunch()
  #expect(try second.lastOfTheLastLaunch() == [], "one that logged nothing")
  for n in 1...3 { try second.append(line("second \(n)")) }
  let own = (1...3).map { "second \($0)" }
  #expect(try second.lastOfTheLastLaunch().messages == own)
  #expect(try second.last().messages == (14...60).map { "first \($0)" } + own)
}

/// The last lines before a time are those logged before it, however many came after it, and none where the ring has none.
@Test(.ownFolder) func theLastLinesBeforeATimeAreThoseLoggedBeforeIt() throws {
  let ring = try opened(try temporaryDirectory())
  for n in 1...200 { try ring.append(line("\(n)", at: Date(timeIntervalSince1970: Double(n)))) }
  let before = { try ring.last(before: Date(timeIntervalSince1970: $0)).messages }
  #expect(try before(100) == (50...99).map { "\($0)" })
  #expect(try before(3) == ["1", "2"])
  #expect(try before(1) == [])
}

/// A line that a kill cut goes, and what is written after it reads.
@Test(.ownFolder) func aCutLineIsTakenAwayAndSaid() throws {
  let dir = try temporaryDirectory()
  let file = dir.appending(path: "ring.lines")
  try opened(dir).append(line("whole"))
  // past what is held of a file at once, as the cut may be
  try cutLine(
    #"{"at"# + String(repeating: "x", count: 3 * blockBytes), atTheEndOf: "ring.lines", in: dir)
  let next = Ring(file: file, say: { _ in })
  #expect(try next.open())
  try next.append(line("after"))
  #expect(try kept(in: dir) == ["whole", "after"])
  #expect(try !Ring(file: file, say: { _ in }).open())
}

/// A line that does not read is left out, counted, and said with why and none of its text.
@Test(.ownFolder) func aLineThatDoesNotReadIsLeftOutAndCounted() throws {
  let file = try temporaryDirectory().appending(path: "ring.lines")
  try Data((#"{"at":1,"severity":"info"}"# + "\n{}\n").utf8).write(to: file)
  let said = Said()
  let ring = Ring(file: file, say: { said.append($0) })
  #expect(try !ring.open())
  try ring.append(line("whole"))
  let all = try ring.all()
  #expect(all.lines.messages == ["whole"])
  #expect(all.unreadable == 2)
  #expect(said.lines == ["vigil could not read 2 lines of ring.lines, the last: at: missing"])
}
