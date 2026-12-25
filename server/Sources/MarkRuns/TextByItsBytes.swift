/// A text as a key of a table or a set, hashed and compared by its bytes: a hash or a comparison costs what a scan of them
/// does, however long the text is and whatever it holds. A String brings itself to one Unicode form for either, which costs
/// some ten times as much for a text of marks, and takes two texts of other bytes for one where Unicode does. It holds the
/// String and no copy of its bytes.
public struct TextByItsBytes: Hashable, Sendable {
  public let text: String

  public init(_ text: String) {
    self.text = text
  }

  public static func == (a: Self, b: Self) -> Bool {
    a.text.utf8.count == b.text.utf8.count && a.text.utf8.elementsEqual(b.text.utf8)
  }

  public func hash(into hasher: inout Hasher) {
    text.utf8Span.span.bytes.withUnsafeBytes { unsafe hasher.combine(bytes: $0) }
  }
}
