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
    "  /// At most 128 bytes.\n\n  public static func begin() {}",
  ] {
    #expect(said(swift: right) == [], "\(right)")
  }
  #expect(said(kotlin: annotated.replacing("public", with: "internal")) == [])
  let folders = numbersInPublicDocs([]).map(\.place)
  #expect(
    folders == [
      "sdk/android/src/main/", "sdk/swift/Sources/VigilSDK/",
      "sdk/swift-server/Sources/VigilServer/",
    ])
}
