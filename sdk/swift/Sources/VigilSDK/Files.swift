import Foundation
import VigilWire

let newline = UInt8(ascii: "\n")

/// `value` as a line of a file, as the generated client writes it: JSON holds no newline of its own, as one in a text is
/// escaped.
func jsonLine(_ value: some Encodable) throws(OneRPCMisfit) -> Data {
  try OneRPCWire.json(of: value, nameOfTheWhole: "a line of a file") + [newline]
}

/// Writes `bytes` beside `file` and renames them to it, so that a kill leaves the file before or the whole of the new one,
/// and at the most its `.tmp`, which `BatchQueue.open` deletes.
func writeAtomically(_ bytes: Data, to file: URL) throws {
  let whole = file.appendingPathExtension("tmp")
  try bytes.write(to: whole)
  try rename(whole, to: file)
}

/// Renames `file`, in one step in which `name` always stands: a file that has that name is replaced.
func rename(_ file: URL, to name: URL) throws {
  // unsafe: each path is a C string for the length of the call, which keeps neither
  let status = unsafe file.withUnsafeFileSystemRepresentation { from in
    unsafe name.withUnsafeFileSystemRepresentation { to -> Int32 in
      guard let from = unsafe from, let to = unsafe to else { return -1 }
      return unsafe Darwin.rename(from, to)
    }
  }
  guard status == 0 else {
    throw CocoaError(
      .fileWriteUnknown,
      userInfo: [
        NSFilePathErrorKey: file.path,
        NSUnderlyingErrorKey: POSIXError(.init(rawValue: errno) ?? .EIO),
      ])
  }
}

func append(_ bytes: Data, to file: URL) throws {
  guard FileManager.default.fileExists(atPath: file.path) else {
    try bytes.write(to: file)
    return
  }
  let handle = try FileHandle(forWritingTo: file)
  defer { try? handle.close() }
  try handle.seekToEnd()
  try handle.write(contentsOf: bytes)
}

func removeIfPresent(_ file: URL) throws {
  if FileManager.default.fileExists(atPath: file.path) {
    try FileManager.default.removeItem(at: file)
  }
}

/// How much of a file is held at once where it is searched or copied.
let blockBytes = 64 << 10

/// Takes away what follows the last newline of `file`, a line that a kill cut, and answers whether there was one: a file that
/// is absent has none.
func cutAtLastNewline(_ file: URL) throws -> Bool {
  guard FileManager.default.fileExists(atPath: file.path) else { return false }
  let handle = try FileHandle(forUpdating: file)
  defer { try? handle.close() }
  let size = try handle.seekToEnd()
  var end = size
  while end > 0 {
    let start = end - min(end, UInt64(blockBytes))
    try handle.seek(toOffset: start)
    let block = [UInt8](try handle.read(upToCount: Int(end - start)) ?? Data())
    if let last = block.lastIndex(of: newline) {
      let whole = start + UInt64(last) + 1
      if whole == size { return false }
      try handle.truncate(atOffset: whole)
      return true
    }
    end = start
  }
  if size > 0 { try handle.truncate(atOffset: 0) }
  return size > 0
}

extension OneRPCMisfit {
  /// Where it is known, the field, and then what is wrong there; the whole is for its caller to name.
  var inWords: String { [place, problem].compactMap(\.self).joined(separator: ": ") }
}

/// `date` in milliseconds since 1970, as vigil writes a time.
func milliseconds(_ date: Date) -> Int64 {
  Int64((date.timeIntervalSince1970 * 1000).rounded())
}

/// The time `milliseconds` after the start of 1970.
func date(ofMilliseconds milliseconds: Int64) -> Date {
  Date(timeIntervalSince1970: Double(milliseconds) / 1000)
}

/// A time in a file of the SDK's, in milliseconds since 1970: one outside the years that vigil takes a time in does not read.
/// So two that were read, or one and the device's clock, are taken from each other, and what is left is multiplied to
/// microseconds, with no overflow, which would end the app's process at each launch.
@propertyWrapper
struct TimeOnDisk: Codable, Equatable, Sendable {
  /// The years -9999 to 9999 in UTC, as the generated client has them for itself.
  private static let times: ClosedRange<Int64> = -377_705_116_800_000...253_402_300_799_999

  var wrappedValue: Int64

  init(wrappedValue: Int64) { self.wrappedValue = wrappedValue }

  init(from decoder: any Decoder) throws {
    wrappedValue = try decoder.singleValueContainer().decode(Int64.self)
    guard Self.times.contains(wrappedValue) else {
      throw OneRPCWire.decodingError(
        at: decoder.codingPath,
        problemThatMayBeLogged:
          "expected a time as the milliseconds since 1970, in the years -9999 to 9999, found another number"
      )
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(wrappedValue)
  }
}
