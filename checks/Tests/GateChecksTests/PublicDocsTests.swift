import Testing

@testable import GateChecks

/// What the doc comment of a public declaration says of a constant's number, nothing holds to the constant.
@Test func aNumberInAPublicDocCommentIsRefused() {
  func said(swift: String = "", kotlin: String = "") -> [String] {
    numbersInPublicDocs([
      RepositoryFile(
        path: "sdk/swift/Sources/VigilSDK/Vigil.swift",
        text: "/// Records.\npublic enum Vigil {\n" + swift + "\n}"),
      RepositoryFile(
        path: "sdk/android/src/main/java/vigil/sdk/Vigil.kt",
        text: "/** Records. */\npublic object Vigil {\n" + kotlin + "\n}"),
      RepositoryFile(
        path: "sdk/swift-server/Sources/VigilServer/Vigil.swift",
        text: "/// Records.\npublic enum Vigil {}"),
    ]).map(\.place)
  }
  let swift = "sdk/swift/Sources/VigilSDK/Vigil.swift"
  let kotlin = "sdk/android/src/main/java/vigil/sdk/Vigil.kt"
  #expect(
    said(
      swift:
        "  /// Begins one, its name cut\n  /// at 1,024 bytes.\n  public static func begin() {}")
      == ["\(swift):4"])
  #expect(
    said(
      swift: "  /// While 100 others run.\n  @discardableResult\n  public static func begin() {}")
      == ["\(swift):3"])
  let annotated = """
      /**
       * Begins [name], its first
       * 32 attributes kept.
       */
      // Java calls it too
      @JvmOverloads
      public fun begin(name: String) {}
    """
  #expect(said(kotlin: annotated) == ["\(kotlin):5"])
  for right in [
    "  /// Built by Xcode\n  /// 27.2, sent as `00-<trace\n  /// id>-01`, W3C's.\n  public static func begin() {}",
    "  /// At most 128 bytes.\n  static func begin() {}",
  ] {
    #expect(said(swift: right) == [], "\(right)")
  }
  #expect(said(kotlin: annotated.replacing("public", with: "internal")) == [])
  // Swift gives a declaration the comment above its blank line, and the one above an attribute of many lines
  #expect(
    said(swift: "  /// At most 128 bytes.\n\n  public static func begin() {}") == ["\(swift):3"])
  let deprecated = """
      /// Begins one, its name cut
      /// at 1,024 bytes.
      @available(
        *, deprecated,
        message: "gone"
      )
      public static func begin() {}
    """
  #expect(said(swift: deprecated) == ["\(swift):4"])
  // where a remark stands between two of them, Swift joins them across the blank line above it, and not below it
  #expect(
    said(
      swift:
        "  /// At most 128 bytes.\n\n  // why\n  /// Begins.\n  public static func begin() {}")
      == ["\(swift):3"])
  #expect(
    said(
      swift:
        "  /// At most 128 bytes.\n  // why\n\n  /// Begins.\n  public static func begin() {}")
      == [])
  // annotations of several lines stand between a Kotlin declaration and its doc comment, whatever their text holds
  let longAnnotations = """
      /** At most 8. */
      @Deprecated(
        message = "gone) (",
        replaceWith = ReplaceWith("end()"),
      )
      @JvmName(
        "begun") @JvmStatic
      public fun begin() {}
    """
  #expect(said(kotlin: longAnnotations) == ["\(kotlin):3"])
  // a declaration that begins on its annotation's line ends the one above it, on one line or on several
  for other in ["@Volatile internal var a = 1", "@JvmStatic internal fun a(\n    x: Int,\n  )"] {
    #expect(
      said(kotlin: "  /** Takes 5. */\n  \(other)\n  public fun begin() {}") == [], "\(other)")
  }
  // one comment of two names is told once
  #expect(
    said(swift: "  /// At most 8.\n  public static let a = 1,\n    b = 2") == ["\(swift):3"])
  // a line of code that ends in a comment ends no doc comment, though one stands above it
  #expect(
    said(
      swift:
        "  /** Takes 5. */\n  static let a = 1\n  static let b = 1 /* one */\n  public static func begin() {}"
    )
      == [])
  #expect(
    said(
      kotlin:
        "  /** Takes 5. */\n  internal val a = 1\n  internal val b = 1 /* one */\n  public fun begin() {}"
    )
      == [])
  // a property of a constructor has a doc comment of its own, on the lines above it or on its own
  let constructor = """
      /** Begun. */
      public class Operation(
        /**
         * At most
         * 32 bytes.
         */
        public val name: String,
        /** At most 8. */ public val kind: String,
        /** Takes 5. */
        private val last: String,
      )
    """
  #expect(said(kotlin: constructor) == ["\(kotlin):7", "\(kotlin):10"])
  let folders = numbersInPublicDocs([]).map(\.place)
  #expect(
    folders == [
      "sdk/android/src/main/", "sdk/swift/Sources/VigilSDK/",
      "sdk/swift-server/Sources/VigilServer/",
    ])
}
