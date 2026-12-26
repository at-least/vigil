// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; MIT (THIRD_PARTY_NOTICES.md).

private let slash = UInt8(ascii: "/")
private let backslash = UInt8(ascii: "\\")

private func isPathSeparator(_ c: UInt8) -> Bool { c == slash || c == backslash }

/// From the root, or from a drive's.
func isAbsolute(_ path: String) -> Bool {
  splitDrive(Array(path.utf8)).rest.first.map(isPathSeparator) ?? false
}

/// `drive` is a Windows path's letter with its colon, or its host and share (`\\\\host\\share`); empty where it has none.
func splitDrive(_ path: [UInt8]) -> (drive: [UInt8], rest: [UInt8]) {
  if path.count >= 2, path[1] == UInt8(ascii: ":"),
    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(lowercased(path[0]))
  {
    return (Array(path[..<2]), Array(path[2...]))
  }
  if path.count > 3, isPathSeparator(path[0]), isPathSeparator(path[1]),
    let hostEnd = path[2...].firstIndex(where: isPathSeparator), hostEnd > 2,
    let shareEnd = path[(hostEnd + 1)...].firstIndex(where: isPathSeparator)
  {
    return (Array(path[..<shareEnd]), Array(path[shareEnd...]))
  }
  return ([], path)
}

func lowercased(_ c: UInt8) -> UInt8 {
  (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(c) ? c | 0x20 : c
}

/// The one text of a path however it is written: without empty segments and `.`, and with each `..` taken with the segment
/// before it, or dropped at the root. A path with a backslash or under a drive is written with backslashes. Empty where
/// nothing of it is left.
func cleanPath(_ path: String) -> String {
  let bytes = Array(path.utf8)
  let (drive, rest) = splitDrive(bytes)
  let isRooted = rest.first.map(isPathSeparator) ?? false
  let isWindows = !drive.isEmpty && isRooted || bytes.contains(backslash)
  let separator = isWindows ? backslash : slash
  var segments: [ArraySlice<UInt8>] = []
  // bounded: one pass over a path whose bytes its caller drew
  for segment in rest.split(whereSeparator: isPathSeparator) {
    if segment.elementsEqual(".".utf8) {
      continue
    }
    if segment.elementsEqual("..".utf8), isRooted || segments.last.map(isParent) == false {
      _ = segments.popLast()
    } else {
      segments.append(segment)
    }
  }
  let root = drive.map { $0 == slash && isWindows ? backslash : $0 } + (isRooted ? [separator] : [])
  return String(decoding: root + segments.joined(separator: [separator]), as: UTF8.self)
}

private func isParent(_ segment: ArraySlice<UInt8>) -> Bool { segment.elementsEqual("..".utf8) }
