import Budget

/// A name of a mapping, known by its number: a key made of these costs the same to hash however long the names are.
struct NameID: Hashable, BitwiseCopyable, Sendable {
  fileprivate let index: Int32
}

/// The names of a mapping, each kept once and hashed once: the bytes are the mapping's own where they stand in it, and
/// are compared byte for byte, as retrace compares Java strings: String's == would take a name written two Unicode ways
/// for one name.
struct Names: Sendable {
  private struct Key: Hashable {
    let bytes: ArraySlice<UInt8>
    /// Kept, so a table that grows does not hash its names' bytes again.
    let digest: Int

    init(_ bytes: ArraySlice<UInt8>) {
      self.bytes = bytes
      var hasher = Hasher()
      bytes.withUnsafeBytes { unsafe hasher.combine(bytes: $0) }
      digest = hasher.finalize()
    }

    static func == (a: Key, b: Key) -> Bool { a.digest == b.digest && a.bytes == b.bytes }

    func hash(into hasher: inout Hasher) { hasher.combine(digest) }
  }

  private var list: [ArraySlice<UInt8>] = []
  // lookup: a name's number, by its bytes
  private var ids: [Key: NameID] = [:]

  subscript(_ id: NameID) -> ArraySlice<UInt8> { list[Int(id.index)] }

  /// The number of `name`, kept if it is new. Draws a step for each byte, which is hashed, and what the tables hold for
  /// a new name; its bytes are the caller's to draw where they are not the mapping's.
  mutating func add(_ name: ArraySlice<UInt8>, budget: inout WorkBudget) throws(TooMuchWork)
    -> NameID
  {
    try budget.step(1 + name.count)
    let key = Key(name)
    if let id = ids[key] {
      return id
    }
    try budget.allocate(
      inArray(ArraySlice<UInt8>.self) + inTable(Key.self, NameID.self))
    let id = NameID(index: Int32(list.count))
    list.append(name)
    ids[key] = id
    return id
  }

  /// Nil for a name the mapping does not hold. Draws a step for each byte, which is hashed.
  func id(of name: ArraySlice<UInt8>, budget: inout WorkBudget) throws(TooMuchWork) -> NameID? {
    try budget.step(1 + name.count)
    return ids[Key(name)]
  }
}

/// What an array holds for one element: twice its size, as it grows by doubling.
func inArray<Element>(_: Element.Type) -> Int {
  2 * MemoryLayout<Element>.stride
}

/// What a dictionary holds for one entry: three times its size, as it grows by doubling and is at most three quarters
/// full.
func inTable<Key, Value>(_: Key.Type, _: Value.Type) -> Int {
  3 * (MemoryLayout<Key>.stride + MemoryLayout<Value>.stride)
}
