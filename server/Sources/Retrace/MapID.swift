public import Budget

/// The id R8 names one build's mapping by: its header's `# pg_map_id: <id>`, and `r8-map-id-<id>`, the source file R8
/// writes into every class it processes.
public struct MapID: RawRepresentable, Hashable, Sendable {
  public var rawValue: String

  public init?(rawValue: String) {
    guard !rawValue.isEmpty, rawValue.utf8.allSatisfy(isLowerHex) else {
      return nil
    }
    self.rawValue = rawValue
  }

  /// The id a mapping's header names: the `#` lines before its first class. Nil for ProGuard's mapping, which has
  /// none.
  public init?(mapping data: some Collection<UInt8>, budget: inout WorkBudget) throws(TooMuchWork) {
    var rest = data[...]
    while !rest.isEmpty {
      try budget.step()
      let end = rest.firstIndex(of: UInt8(ascii: "\n")) ?? rest.endIndex
      let count = rest.distance(from: rest.startIndex, to: end)
      try budget.step(count)
      // a line may be the whole file: copied once, for as long as it is looked at
      try budget.allocate(count)
      defer { budget.letGo(count) }
      let line = trimmingWhitespace(ArraySlice(rest[..<end]))
      guard line.first == UInt8(ascii: "#") else {
        return nil
      }
      let key = Array("# pg_map_id:".utf8)
      if line.starts(with: key) {
        let id = trimmingWhitespace(line.dropFirst(key.count))
        guard id.allSatisfy(isLowerHex) else {
          return nil
        }
        try budget.allocate(id.count)
        self.init(rawValue: String(decoding: id, as: UTF8.self))
        return
      }
      rest = end == rest.endIndex ? rest[end...] : rest[rest.index(after: end)...]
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

private func trimmingWhitespace(_ line: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
  let isSpace = { (byte: UInt8) in
    byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
  }
  let start = line.drop(while: isSpace)
  guard let last = start.lastIndex(where: { !isSpace($0) }) else {
    return []
  }
  return start[...last]
}
