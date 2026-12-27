import Testing

@testable import HTTP

/// As many as may be are under way, whatever each waits for, and one that ends, by a failure too, leaves its place.
@Test func anUploadPastTheMostIsRefusedUntilOneEnds() async throws {
  struct Failed: Error {}
  let uploads = Uploads()
  func nested(_ count: Int, _ innermost: () async throws -> Void) async throws {
    guard count > 0 else { return try await innermost() }
    try await uploads.taking { try await nested(count - 1, innermost) }
  }
  try await nested(mostUploads) {
    await #expect(throws: TooManyUploads.self) { try await uploads.taking {} }
  }
  await #expect(throws: Failed.self) {
    try await nested(mostUploads) { throw Failed() }
  }
  try await nested(mostUploads) {}
}
