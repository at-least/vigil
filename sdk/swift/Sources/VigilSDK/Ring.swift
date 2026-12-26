import Foundation
import VigilWire

/// The bytes of the last lines that a device keeps: a guess, measured on no app.
let ringBytes = 512 << 10

/// The most lines that come with a problem, the last before it: a guess, measured on no app.
let linesBefore = 50

/// The last lines that the app logged, over launches, in one file of one JSON a line: they stay on the device, and go with a
/// problem that they came before, or whole where the app asks for it (`Vigil.sendLines`). Each write reaches the system
/// before `append` returns, which outlives the process.
///
/// The ring is the last `bound` bytes of the file, from the first line that begins in them. The file grows a quarter past
/// that before it is cut to it, so that a line costs its own writing, and one in some hundreds that of the ring.
///
/// An empty line stands where a launch began: the lines after the last one are the last launch's, as no other thing in the
/// file says whose a line is.
///
/// Not Sendable: Recorder holds it in its actor.
final class Ring {
  private let file: URL
  private let bound: UInt64
  private let say: (String) -> Void
  private var out: FileHandle?
  private var length: UInt64 = 0

  init(file: URL, bound: Int = ringBytes, say: @escaping (String) -> Void) {
    self.file = file
    self.bound = UInt64(bound)
    self.say = say
  }

  /// Takes what the launches before left, and answers whether a kill had cut the last line, which is gone.
  func open() throws -> Bool {
    let wasCut = try cutAtLastNewline(file)
    if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
    try openToAppend()
    return wasCut
  }

  private func openToAppend() throws {
    let handle = try FileHandle(forWritingTo: file)
    length = try handle.seekToEnd()
    out = handle
  }

  /// From here on the lines are of the launch that runs.
  func beginLaunch() throws { try write(Data([newline])) }

  func append(_ line: API.LineBefore) throws { try write(try jsonLine(line)) }

  private func write(_ bytes: Data) throws {
    guard let out else { fatalError("Ring was given a line before open") }
    try out.write(contentsOf: bytes)
    length += UInt64(bytes.count)
    if length > bound + bound / 4 { try cut() }
  }

  /// Writes the file anew with the ring alone, a block at a time.
  private func cut() throws {
    try out?.close()
    out = nil
    let shorter = file.appendingPathExtension("tmp")
    let whole = try FileHandle(forReadingFrom: file)
    defer { try? whole.close() }
    try goToTheRing(of: whole)
    try Data().write(to: shorter)
    let kept = try FileHandle(forWritingTo: shorter)
    defer { try? kept.close() }
    while let block = try whole.read(upToCount: blockBytes), !block.isEmpty {
      try kept.write(contentsOf: block)
    }
    try rename(shorter, to: file)
    try openToAppend()
  }

  /// Goes to where the first line of the ring begins, past what is left of one cut in two.
  private func goToTheRing(of whole: FileHandle) throws {
    let size = try whole.seekToEnd()
    guard size > bound else {
      try whole.seek(toOffset: 0)
      return
    }
    var place = size - bound - 1
    try whole.seek(toOffset: place)
    while let block = try whole.read(upToCount: blockBytes), !block.isEmpty {
      if let first = [UInt8](block).firstIndex(of: newline) {
        try whole.seek(toOffset: place + UInt64(first) + 1)
        return
      }
      place += UInt64(block.count)
    }
  }

  /// Lines read, oldest first, and how many there do not read.
  struct Lines {
    var lines: [API.LineBefore] = []
    var unreadable = 0
  }

  /// The whole ring.
  func all() throws -> Lines { try newest(.max) }

  /// The last `linesBefore`, whichever launch wrote them.
  func last() throws -> [API.LineBefore] { try newest(linesBefore).lines }

  /// The last `linesBefore` of those that were logged before `end` by the device's clock.
  func last(before end: Date) throws -> [API.LineBefore] {
    try newest(linesBefore) { $0.at < end }.lines
  }

  /// The last `linesBefore` of those that the last launch wrote.
  func lastOfTheLastLaunch() throws -> [API.LineBefore] {
    try newest(linesBefore, ofTheLastLaunch: true).lines
  }

  /// The newest `most` of the lines that `isWanted`, read back from the end. Those that do not read are left out, and said
  /// with why the last does not.
  private func newest(
    _ most: Int, ofTheLastLaunch: Bool = false, _ isWanted: (API.LineBefore) -> Bool = { _ in true }
  ) throws -> Lines {
    let ring = try bytes()
    var newestFirst: [API.LineBefore] = []
    var unreadable = 0
    var why: OneRPCMisfit?
    var end = ring.count
    while end > 0, newestFirst.count < most {
      let start = ring[..<(end - 1)].lastIndex(of: newline).map { $0 + 1 } ?? 0
      if start == end - 1 {
        if ofTheLastLaunch { break }
      } else {
        do {
          let line = try OneRPCWire.read(
            API.LineBefore.self, from: Data(ring[start..<(end - 1)]), nameOfTheWhole: "a line")
          if isWanted(line) { newestFirst.append(line) }
        } catch {
          unreadable += 1
          why = why ?? error
        }
      }
      end = start
    }
    if let why {
      say(
        "vigil could not read \(unreadable) lines of \(file.lastPathComponent), the last: \(why.inWords)"
      )
    }
    return Lines(lines: newestFirst.reversed(), unreadable: unreadable)
  }

  /// The bytes of the ring, which begin with a line and end with one.
  private func bytes() throws -> [UInt8] {
    let whole = try FileHandle(forReadingFrom: file)
    defer { try? whole.close() }
    try goToTheRing(of: whole)
    // the file is no longer than the ring and a quarter
    return [UInt8](try whole.readToEnd() ?? Data())
  }
}
