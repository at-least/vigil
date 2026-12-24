import Foundation
import Testing
import VigilHarness

@testable import HTTP

@Test func aGzipStreamInflatesToTheSizeItsTrailerSays() throws {
  for bytes in [Data(), Data("{}".utf8), Data(repeating: 7, count: 1 << 20)] {
    let compressed = try gzip(bytes)
    let size = try inflatedSize(of: compressed)
    #expect(size == bytes.count)
    #expect(try gunzip(compressed, to: size) == bytes)
  }
}

/// Room is taken for what the trailer says, so a stream that inflates to more or fewer is none.
@Test func aGzipStreamWhoseTrailerSaysAnotherSizeIsRefused() throws {
  let bytes = Data(repeating: 7, count: 1 << 20)
  for said in [0, 1, bytes.count - 1, bytes.count + 1, 2 * bytes.count] {
    var compressed = try gzip(bytes)
    compressed.replaceSubrange(
      compressed.index(compressed.endIndex, offsetBy: -4)..<compressed.endIndex,
      with: (0..<4).map { UInt8(truncatingIfNeeded: said >> (8 * $0)) })
    #expect(try inflatedSize(of: compressed) == said)
    #expect(throws: NotGzip.self, "\(said)") { try gunzip(compressed, to: said) }
  }
}

@Test func whatIsNoWholeGzipStreamIsRefused() throws {
  let compressed = try gzip(Data(repeating: 7, count: 1 << 10))
  #expect(throws: NotGzip.self) { try inflatedSize(of: Data("{}".utf8)) }
  #expect(throws: NotGzip.self) { try inflatedSize(of: compressed.prefix(19)) }
  #expect(throws: NotGzip.self) { try gunzip(compressed.dropLast(9), to: 1 << 10) }
}
