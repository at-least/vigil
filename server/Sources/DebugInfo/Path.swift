// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; MIT (THIRD_PARTY_NOTICES.md).

import Budget

private let slash = UInt8(ascii: "/")
private let backslash = UInt8(ascii: "\\")
private let dot = UInt8(ascii: ".")

func isPathSeparator(_ c: UInt8) -> Bool { c == slash || c == backslash }

/// From the root, or from a drive's.
func isAbsolute(_ path: String) -> Bool {
  let bytes = path.utf8Span.span
  let drive = driveLength(of: bytes)
  return drive < bytes.count && isPathSeparator(bytes[drive])
}

/// How many bytes a path's drive has: a Windows path's letter with its colon, or its host and share (`\\\\host\\share`); 0
/// where it has none.
func driveLength(of path: Span<UInt8>) -> Int {
  if path.count >= 2, path[1] == UInt8(ascii: ":"),
    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(lowercased(path[0]))
  {
    return 2
  }
  guard path.count > 3, isPathSeparator(path[0]), isPathSeparator(path[1]) else {
    return 0
  }
  let hostEnd = endOfSegment(from: 2, in: path)
  guard hostEnd > 2, hostEnd < path.count else {
    return 0
  }
  let shareEnd = endOfSegment(from: hostEnd + 1, in: path)
  return shareEnd < path.count ? shareEnd : 0
}

/// Where the next separator stands, or the path's end.
private func endOfSegment(from start: Int, in path: Span<UInt8>) -> Int {
  var end = start
  // bounded: one pass over a path whose bytes its caller drew
  while end < path.count, !isPathSeparator(path[end]) {
    end += 1
  }
  return end
}

func lowercased(_ c: UInt8) -> UInt8 {
  (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(c) ? c | 0x20 : c
}

/// The one text of a path however it is written: without empty segments and `.`, and with each `..` taken with the segment
/// before it, or dropped at the root. A path with a backslash or under a drive is written with backslashes. Empty where
/// nothing of it is left, and the same String where nothing changes.
///
/// It is written in one buffer of the path's size, however many segments it has: the buffer is drawn while it is held, and
/// so is a new String, which stays drawn. The caller draws the steps.
func cleanPath(_ path: String, budget: inout WorkBudget) throws(ParseError) -> String {
  let bytes = path.utf8Span.span
  let room = bytesPerObject + bytes.count
  try budget.draw(bytes: room)
  defer { budget.letGo(room) }
  let drive = driveLength(of: bytes)
  let isRooted = drive < bytes.count && isPathSeparator(bytes[drive])
  var hasSlash = false
  var hasBackslash = false
  // bounded: one pass over a path whose bytes its caller drew
  for i in bytes.indices {
    hasSlash = hasSlash || bytes[i] == slash
    hasBackslash = hasBackslash || bytes[i] == backslash
  }
  let isWindows = drive > 0 && isRooted || hasBackslash
  let separator = isWindows ? backslash : slash
  var clean: [UInt8] = []
  clean.reserveCapacity(bytes.count)
  // bounded: a turn a byte of the drive
  for i in 0..<drive {
    clean.append(isWindows && bytes[i] == slash ? backslash : bytes[i])
  }
  if isRooted {
    clean.append(separator)
  }
  let root = clean.count
  var start = drive
  // bounded: a turn a segment of a path whose bytes its caller drew
  while start < bytes.count {
    let end = endOfSegment(from: start, in: bytes)
    let segment = bytes.extracting(start..<end)
    start = end + 1
    if segment.isEmpty || segment.count == 1 && segment[0] == dot {
      continue
    }
    if isParent(segment), isRooted || clean.count > root && !endsWithParent(clean, from: root) {
      removeLastSegment(of: &clean, from: root, separator: separator)
      continue
    }
    if clean.count > root {
      clean.append(separator)
    }
    // bounded: a turn a byte of the segment
    for i in segment.indices {
      clean.append(segment[i])
    }
  }
  // nothing is added to a path, so one as long as it was differs in its separators alone
  if clean.count == bytes.count && !(isWindows && hasSlash) {
    return path
  }
  try budget.draw(bytes: inString(clean.count))
  return String(decoding: clean, as: UTF8.self)
}

private func isParent(_ segment: Span<UInt8>) -> Bool {
  segment.count == 2 && segment[0] == dot && segment[1] == dot
}

/// Whether the last of the segments that begin at `root` is `..`.
private func endsWithParent(_ path: [UInt8], from root: Int) -> Bool {
  let start = path.count - 2
  return start >= root && path[start] == dot && path[start + 1] == dot
    && (start == root || isPathSeparator(path[start - 1]))
}

/// Takes the last of the segments that begin at `root`, and the separator before it; nothing where there is none.
private func removeLastSegment(of path: inout [UInt8], from root: Int, separator: UInt8) {
  var end = path.count
  // bounded: a turn a byte that is taken, each written once
  while end > root, path[end - 1] != separator {
    end -= 1
  }
  path.removeSubrange(max(end - 1, root)...)
}
