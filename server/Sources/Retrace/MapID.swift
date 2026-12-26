public import Budget
import Domain

/// The id R8 names one build's mapping by: its header's `# pg_map_id: <id>`, and `r8-map-id-<id>`, the source file R8
/// writes into every class it processes.
public struct MapID: RawRepresentable, Hashable, Sendable {
  public var rawValue: String

  public init?(rawValue: String) {
    guard SymbolFileKind.r8Mapping.isAnID(rawValue) else {
      return nil
    }
    self.rawValue = rawValue
  }

  /// The id a mapping's header names: the `#` lines before its first class. Nil for ProGuard's mapping, which has
  /// none.
  public init?(mapping bytes: [UInt8], budget: inout WorkBudget) throws(TooMuchWork) {
    let key = Array("# pg_map_id:".utf8)
    var lines = Lines(bytes)
    // bounded: a turn a line, whose bytes `next` draws
    while let line = try lines.next(budget: &budget).map(trimmingWhitespace) {
      guard line.first == UInt8(ascii: "#") else {
        return nil
      }
      if line.starts(with: key) {
        let id = trimmingWhitespace(line.dropFirst(key.count))
        guard id.allSatisfy(isLowerHex) else {
          return nil
        }
        try budget.allocate(id.count)
        self.init(rawValue: String(decoding: id, as: UTF8.self))
        return
      }
    }
    return nil
  }

  /// The id a frame's file name carries; nil for any other file name.
  public init?(sourceFile: String) {
    let prefix = "r8-map-id-"
    guard sourceFile.hasPrefix(prefix) else {
      return nil
    }
    self.init(rawValue: String(sourceFile.dropFirst(prefix.count)))
  }
}

private func isLowerHex(_ byte: UInt8) -> Bool {
  (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
}
