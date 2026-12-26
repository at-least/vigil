import Budget
import Domain
import Foundation

/// The most causes read of one exception: the first of them and the last, which is the root.
let maxCauses = 64

/// The most bytes of frames that the `... N more` lines of a trace copy, for each byte of the frame lines above them: each
/// cause may copy all that the one before it did, so a crafted trace of one long frame would be 64 of them. A real one
/// copies its first frames once for each cause, of which it has a few. The bytes are the frames' alone, line numbers and
/// messages left out, as where the copies stop decides a cause's frames, and by them its group: a message differs from one
/// report of a fault to the next. What remains: a build that gives the frames names of another length may move the place
/// where the copies stop, in a trace that has more than the bound.
let copiedBytesPerByte = 8

/// printStackTrace's text: the exception thrown, then each cause, nearest first, each cause's frames written out in
/// full. A suppressed exception, indented under the one it was suppressed by, is no part of the chain.
/// Draws a step for each line's bytes, which its patterns read, and for each frame copied.
/// `... N more` stands for the last N frames of the exception before it, so a cause copies only from one that has all its
/// frames here, also where a line of its own does not read: whether it has all of its own decides for the cause after it. One lacks its outermost where its lines or its copies pass `maxFramesPerException`, where the next copy would
/// pass `copiedBytesPerByte` times the frame lines read so far, or where its own `... N more` was not followed, as N is more
/// than there are or as the exception before it lacks its own, or where one of its lines begins as a frame's and is none that
/// the pattern reads, as the last N of those left may then be others. It has the frames of its lines and those copied until
/// there, and says how many more it has: its own lines past the bound or that do not read, and those that its `... N more` stands for, no more
/// than the exception before it has.
/// Past `maxCauses` the cause before the newest gives way to it, so the last is read however long the chain is, and says how
/// many causes are missing before it.
/// The app's SDK cuts a longer stack than it sends, and writes a line in the place of what it left out (its JavaStack.kt): the
/// frames of an exception past its first, which are counted as those past a bound here, and so it has not all its frames; and
/// the causes before the root, which are counted on the root, whose `... N more` then stands for the frames of one not here.
func readStackTrace(_ text: String, budget: inout WorkBudget) throws(TooMuchWork)
  -> [SentException]
{
  // a module before the class ("java.base/") is left out
  let frameLine = /^\tat (?:[^\/(]+\/)?([^(]+)\.([^.(]+)\(([^)]*)\)$/
  let moreLine = /^\t\.\.\. ([0-9]+) more$/
  // of nine digits at the most, so no sum of a stack's lines is past an Int
  let framesCutLine = /^\t\.\.\. ([0-9]{1,9}) frames and [0-9]+ other lines left out$/
  let causesCutLine = /^\t\.\.\. ([0-9]{1,9}) causes left out$/
  var chain: [SentException] = []
  var inFrames = false
  // only the first `... N more` of an exception is printStackTrace's: a second would copy the frames again
  var tookMore = false
  var mayCopy = 0
  // the place in the chain from which on each exception has all its frames
  var wholeFrom = 0
  // whether the exception before the newest has all its frames, which no line of the newest changes
  var isWholeBefore = false
  // the causes that the SDK left out before the next one here
  var causesCut = 0
  for line in lines(text) {
    try budget.step(1 + line.utf8.count)
    if !chain.isEmpty, let match = line.wholeMatch(of: frameLine) {
      let frame = javaFrame(String(match.1), String(match.2), String(match.3))
      mayCopy += lineBytes(frame) * copiedBytesPerByte
      if chain[chain.count - 1].frames.count < maxFramesPerException {
        chain[chain.count - 1].frames.append(frame)
      } else {
        chain[chain.count - 1].framesLeftOut += 1
        wholeFrom = chain.count
      }
      inFrames = true
    } else if !chain.isEmpty, !tookMore, let match = line.wholeMatch(of: moreLine) {
      tookMore = true
      var left = Int(match.1) ?? Int.max
      if isWholeBefore, left <= chain[chain.count - 2].frames.count {
        for frame in chain[chain.count - 2].frames.suffix(left) {
          try budget.step()
          guard chain[chain.count - 1].frames.count < maxFramesPerException,
            lineBytes(frame) <= mayCopy
          else { break }
          mayCopy -= lineBytes(frame)
          chain[chain.count - 1].frames.append(frame)
          left -= 1
        }
      }
      if left > 0 {
        wholeFrom = chain.count
        if chain[chain.count - 1].causesLeftOut > 0 {
          chain[chain.count - 1].framesLeftOut += min(left, maxFramesPerException)
        } else if chain.count > 1 {
          let before = chain[chain.count - 2]
          chain[chain.count - 1].framesLeftOut += min(
            left, before.frames.count + before.framesLeftOut)
        }
      }
    } else if !chain.isEmpty, line.hasPrefix("\tat ") {
      chain[chain.count - 1].framesLeftOut += 1
      wholeFrom = chain.count
    } else if !chain.isEmpty, let match = line.wholeMatch(of: framesCutLine),
      let count = Int(match.1), count > 0
    {
      chain[chain.count - 1].framesLeftOut += count
      wholeFrom = chain.count
    } else if !chain.isEmpty, let match = line.wholeMatch(of: causesCutLine) {
      causesCut += Int(match.1) ?? 0
      wholeFrom = chain.count
    } else if line.hasPrefix("Caused by: ") {
      if chain.count == maxCauses + 2 { leaveOutTheLastBeforeTheRoot(of: &chain, &wholeFrom) }
      isWholeBefore = wholeFrom < chain.count
      chain.append(header(String(line.dropFirst("Caused by: ".count))))
      chain[chain.count - 1].causesLeftOut = causesCut
      causesCut = 0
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
  // one more is held while the trace is read, as a cause copies its frames from the one before it
  if chain.count == maxCauses + 2 { leaveOutTheLastBeforeTheRoot(of: &chain, &wholeFrom) }
  return chain
}

/// Takes the exception before the last from the chain, and counts it on the last. `wholeFrom` stays the place from which on
/// each has all its frames.
private func leaveOutTheLastBeforeTheRoot(of chain: inout [SentException], _ wholeFrom: inout Int) {
  let place = chain.count - 2
  chain[place + 1].causesLeftOut += chain[place].causesLeftOut + 1
  chain.remove(at: place)
  if wholeFrom > place { wholeFrom -= 1 }
}

/// The bytes of the line that a trace writes a Java frame in, its line number left out.
private func lineBytes(_ frame: SentFrame) -> Int {
  guard case .java(let java) = frame else { return 0 }
  return "\tat .()\n".utf8.count + java.className.utf8.count + java.method.utf8.count
    + (java.file?.utf8.count ?? 0)
}

/// An ANR's thread dump: its subject and the main thread's Java frames, those that do not read counted; nil for text with no main thread.
/// Draws a step for each line's bytes, which its patterns read.
func readANR(_ text: String, budget: inout WorkBudget) throws(TooMuchWork) -> SentException? {
  let dumpFrameLine = /^  at ([^(]+)\.([^.(]+)\(([^)]*)\)$/
  var subject: String?
  var frames: [SentFrame] = []
  var framesLeftOut = 0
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
    } else if inMain, let match = line.wholeMatch(of: dumpFrameLine) {
      if frames.count < maxFramesPerException {
        frames.append(javaFrame(String(match.1), String(match.2), String(match.3)))
      } else {
        framesLeftOut += 1
      }
    } else if inMain, line.hasPrefix("  at ") {
      framesLeftOut += 1
    }
  }
  return found
    ? SentException(type: "ANR", message: subject, frames: frames, framesLeftOut: framesLeftOut)
    : nil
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
