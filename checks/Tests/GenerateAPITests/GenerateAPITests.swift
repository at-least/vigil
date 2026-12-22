import Foundation
import OneRPC
import Testing

@testable import GenerateAPI

@Test func theGeneratedFilesAreWhatTheSchemaGenerates() throws {
  let stale = try [config(), serversConfig()].flatMap { try staleFiles($0, root: root()) }
  #expect(
    stale == [],
    """
    not what sdk/swift/Schema generates: run `swift run --package-path checks --build-system native GenerateAPI`, \
    and commit the result
    """
  )
}
