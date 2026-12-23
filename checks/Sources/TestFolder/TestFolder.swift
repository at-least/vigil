public import Foundation

/// Runs `body` with a new folder of the test's own, deleted when it returns or throws.
public func withFolder<Made>(_ body: (URL) throws -> Made) throws -> Made {
  let folder = FileManager.default.temporaryDirectory
    .appending(path: "vigil-checks-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  let made: Made
  do {
    made = try body(folder)
  } catch {
    try? FileManager.default.removeItem(at: folder)
    throw error
  }
  try FileManager.default.removeItem(at: folder)
  return made
}
