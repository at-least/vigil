public import Foundation
import ProcessRunner

// What is read of the release binary and of its server's journal, from what the tools and the server print.

/// The paths of the libraries `ldd` found for a binary, one it names by its path alone among them, as the loader. Each
/// line is read: the kernel's own `linux-vdso`, which is no file, is passed over, and a library that was not found, any
/// other line that gives no path from the root, and a text that names no library are refused, as the release binary loads
/// glibc's at least.
public func libraries(inLdd text: String) throws -> [String] {
  if text.contains("not found") {
    throw Refused("the binary needs a library this machine lacks:\n\(text)")
  }
  func refused(_ what: String) -> Refused {
    Refused(
      "\(what), so it is not known what the box has to hold. Where the binary was linked statically, build it with "
        + "scripts/release-build.sh, which does not do that; where a library's path is not from the root, build the "
        + "binary with no such folder in its RUNPATH (`readelf -d` shows it); where ldd says a path in other words than "
        + "`/<path> (0x…)`, `libraries(inLdd:)` in checks/Sources/ReleaseCheck/ReleaseBinary.swift is to read them. ldd "
        + "said:\n\(text)")
  }
  var found: [String] = []
  for line in text.split(separator: "\n") where !line.contains(/^\s*linux-vdso\S* \(0x/) {
    guard let path = line.wholeMatch(of: /\s*(?:.* => )?(\/.+) \(0x[0-9a-f]+\)/)?.1 else {
      throw refused(
        "ldd says a line that gives no path from the root, `\(line.trimmingPrefix(/\s+/))`")
    }
    found.append(String(path))
  }
  guard !found.isEmpty else {
    throw refused("ldd names no library of the binary, which loads glibc's at least")
  }
  return found
}

/// Refuses a binary whose `objdump -T` names a glibc symbol newer than Debian 13's glibc, the box's: one built where
/// glibc is newer may need a symbol the box lacks.
public func refuseNewerGlibc(inObjdump text: String) throws {
  let debian13 = [2, 41]
  let needed = text.matches(of: /GLIBC_([0-9.]+)/).map {
    $0.1.split(separator: ".").compactMap { Int($0) }
  }
  guard let newest = needed.max(by: { $0.lexicographicallyPrecedes($1) }) else {
    throw Refused("objdump -T names no glibc symbol: it read no binary")
  }
  guard !debian13.lexicographicallyPrecedes(newest) else {
    throw Refused(
      "the binary needs GLIBC_\(newest.map(String.init).joined(separator: ".")), newer than Debian 13's 2.41"
    )
  }
}

/// A line the server wrote to its standard output, a JSON object.
public struct JournalLine: Decodable {
  public var level: String
  public var msg: String
  public var version: String?
  public var port: Int?
  public var reports: Int?
}

/// The whole lines of a journal: what follows its last newline is still being written. The bytes are split first, as that
/// rest may end inside a character. A line with a byte that is no UTF-8 is refused by itself, as JSON is UTF-8 and the
/// decoder says nothing of such a byte in a field it does not read.
public func journalLines(_ journal: Data) throws -> [JournalLine] {
  try journal.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast().map
  { bytes in
    guard let line = String(validating: bytes, as: UTF8.self) else {
      throw Refused(
        "the journal holds a line with a byte that is no UTF-8, so it is no JSON line of the server's, "
          + "which writes UTF-8 alone: look for what else writes to its standard output: "
          + String(decoding: bytes, as: UTF8.self))
    }
    do {
      return try JSONDecoder().decode(JournalLine.self, from: Data(bytes))
    } catch {
      throw Refused("the journal holds a line that is no JSON line of the server's: \(line)")
    }
  }
}

/// Refuses the journal of a server that has ended where a line of it is of the level `error`, or of `critical`, which
/// swift-log has above it and a library may write, and where not all of it is lines: one with none, as the server says
/// at least that it listens, and one whose last line has no end.
public func refuseErrors(inJournal journal: Data) throws {
  let lines = try journalLines(journal)
  let text = String(decoding: journal, as: UTF8.self)
  guard !lines.isEmpty, journal.last == UInt8(ascii: "\n") else {
    throw Refused(
      "the journal of the server, which has ended, is empty or ends inside a line, so it is not known whether it logged an "
        + "error: look for what cut its last write short, as a full disk here. It holds:\n\(text)")
  }
  let errors = lines.filter { ["error", "critical"].contains($0.level) }
  guard errors.isEmpty else {
    throw Refused(
      "the journal has a line of the level error or critical, \(errors.map { "\($0.level): \($0.msg)" }):\n\(text)"
    )
  }
}
