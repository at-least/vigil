import Budget
import Domain
import Foundation

/// The most causes read of one exception.
let maxCauses = 64

/// The most bytes of frames that the `... N more` lines of a trace copy, for each byte of it: each cause may copy all that
/// the one before it did, so a crafted trace of one long frame would be 64 of them. A real one copies its first frames once
/// for each cause, of which it has a few.
let copiedBytesPerByte = 8

/// printStackTrace's text: the exception thrown, then each cause, nearest first, each cause's frames written out in
/// full. A suppressed exception, indented under the one it was suppressed by, is no part of the chain.
/// Draws a step for each line's bytes, which its patterns read, and for each frame copied. Past `copiedBytesPerByte` no
/// more is copied, and a cause has the frames of its own lines.
func readStackTrace(_ text: String, budget: inout WorkBudget) throws(TooMuchWork)
  -> [SentException]
{
  // a module before the class ("java.base/") is left out
  let frameLine = /^\tat (?:[^\/(]+\/)?([^(]+)\.([^.(]+)\(([^)]*)\)$/
  let moreLine = /^\t\.\.\. ([0-9]+) more$/
  var chain: [SentException] = []
  var inFrames = false
  // only the first `... N more` of an exception is printStackTrace's: a second would copy the frames again
  var tookMore = false
  var mayCopy = text.utf8.count * copiedBytesPerByte
  for line in lines(text) {
    try budget.step(1 + line.utf8.count)
    if !chain.isEmpty, let match = line.wholeMatch(of: frameLine) {
      if chain[chain.count - 1].frames.count < maxFramesPerException {
        chain[chain.count - 1].frames.append(
          javaFrame(String(match.1), String(match.2), String(match.3)))
      }
      inFrames = true
    } else if chain.count > 1, !tookMore, let match = line.wholeMatch(of: moreLine),
      let count = Int(match.1), count <= chain[chain.count - 2].frames.count
    {
      let room = maxFramesPerException - chain[chain.count - 1].frames.count
      for frame in chain[chain.count - 2].frames.suffix(count).prefix(room) {
        try budget.step()
        mayCopy -= lineBytes(frame)
        guard mayCopy >= 0 else { break }
        chain[chain.count - 1].frames.append(frame)
      }
      tookMore = true
    } else if line.hasPrefix("Caused by: ") {
      guard chain.count <= maxCauses else { break }
      chain.append(header(String(line.dropFirst("Caused by: ".count))))
      inFrames = false
      tookMore = false
    } else if line.hasPrefix("\t") || line.isEmpty {
      continue
    } else if chain.isEmpty {
      chain.append(header(line))
    } else if !inFrames {
      // appended in place: a copy per line is quadratic in a message of many lines
      chain[chain.count - 1].message = (chain[chain.count - 1].message ?? "")
      chain[chain.count - 1].message?.append("\n" + line)
    }
  }
  return chain
}

/// The bytes of the line that a trace writes a Java frame in, its line number left out.
private func lineBytes(_ frame: SentFrame) -> Int {
  guard case .java(let java) = frame else { return 0 }
  return "\tat .()\n".utf8.count + java.className.utf8.count + java.method.utf8.count
    + (java.file?.utf8.count ?? 0)
}

/// An ANR's thread dump: its subject and the main thread's Java frames; nil for text with no main thread.
/// Draws a step for each line's bytes, which its patterns read.
func readANR(_ text: String, budget: inout WorkBudget) throws(TooMuchWork) -> SentException? {
  let dumpFrameLine = /^  at ([^(]+)\.([^.(]+)\(([^)]*)\)$/
  var subject: String?
  var frames: [SentFrame] = []
  var inMain = false
  var found = false
  for line in lines(text) {
    try budget.step(1 + line.utf8.count)
    if subject == nil, line.hasPrefix("Subject: ") {
      subject = String(line.dropFirst("Subject: ".count))
    } else if !found, line.hasPrefix("\"main\" ") {
      inMain = true
      found = true
    } else if inMain, line.isEmpty {
      inMain = false
    } else if inMain, frames.count < maxFramesPerException,
      let match = line.wholeMatch(of: dumpFrameLine)
    {
      frames.append(javaFrame(String(match.1), String(match.2), String(match.3)))
    }
  }
  return found ? SentException(type: "ANR", message: subject, frames: frames) : nil
}

/// "\r\n" is one Character, so it is a separator of its own.
private func lines(_ text: String) -> [String] {
  text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map(String.init)
}

/// `location` is what stands in the parentheses: "CartLoader.kt:8", "SourceFile", "Native Method" (ART's dump writes
/// "Native method"), "Unknown Source:8".
private func javaFrame(_ className: String, _ method: String, _ location: String) -> SentFrame {
  let parts = location.split(separator: ":", maxSplits: 1).map(String.init)
  let file = parts.first.flatMap {
    ["Native Method", "Native method", "Unknown Source"].contains($0) ? nil : $0
  }
  return .java(
    SentJavaFrame(
      className: className, method: method, file: file,
      line: parts.count == 2 ? Int(parts[1]) : nil))
}

private func header(_ line: String) -> SentException {
  guard let colon = line.range(of: ": ") else {
    return SentException(type: line, message: nil, frames: [])
  }
  return SentException(
    type: String(line[..<colon.lowerBound]), message: String(line[colon.upperBound...]), frames: [])
}
