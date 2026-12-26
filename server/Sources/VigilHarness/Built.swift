public import Foundation

/// Refuses a test's work on what a command built before it, where nothing was built or a source changed since: `stamp` is
/// a file made as the build began and in its place once the build ended well, and `sources` the files and the folders
/// that it was built from. A folder changes as a file of it is added or deleted; one that cannot be read, or that holds one, is
/// refused, as what changed in it is not known. `how` says what builds it.
public func requireBuilt(_ stamp: URL, from sources: [URL], by how: String) throws {
  let files = FileManager.default
  func changed(_ file: URL) throws -> Date {
    let time = try files.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    guard let time else {
      throw HarnessError(description: "\(file.path) has no time of its change")
    }
    return time
  }
  guard files.fileExists(atPath: stamp.path) else {
    throw HarnessError(
      description: "nothing was built, as \(stamp.path) is not there: build it with \(how)")
  }
  let built = try changed(stamp)
  for source in sources {
    var isAFolder: ObjCBool = false
    var within: [String] = []
    if unsafe files.fileExists(atPath: source.path, isDirectory: &isAFolder), isAFolder.boolValue {
      do {
        // throws where the folder, or one in it, cannot be read, as an enumerator by path does not
        within = try files.subpathsOfDirectory(atPath: source.path)
      } catch {
        throw HarnessError(
          description:
            "cannot read the folder \(source.path), so whether a file in it changed since the build is not known: give this "
            + "process the right to read it and each folder in it, and build again with \(how). The system says: \(error)"
        )
      }
    }
    for file in [source] + within.map({ source.appending(path: $0) })
    where try changed(file) > built {
      throw HarnessError(
        description:
          "what was built is older than \(file.path), which changed since: build it again with \(how)"
      )
    }
  }
}
