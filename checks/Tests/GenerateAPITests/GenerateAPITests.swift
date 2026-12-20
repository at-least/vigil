import Foundation
import OneRPC
import Testing

@testable import GenerateAPI

@Test func theGeneratedFilesAreWhatTheSchemaGenerates() throws {
  let stale = try staleFiles(config(), root: root())
  #expect(
    stale == [],
    """
    not what sdk/swift/Schema/v1 generates: run `swift run --package-path checks --build-system native GenerateAPI`, \
    and commit the result
    """
  )
}
