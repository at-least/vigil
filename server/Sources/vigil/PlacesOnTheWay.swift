import Foundation

/// The real path of each place on the way from the root to `path`, `path` itself last, by its names; the root has none. It is the way
/// SQLite and the system go at an open: each link is followed, also the last and one that leads to nothing, and `..` is out of the
/// folder that a link led to. A path that is no absolute one is in the working directory. What does not exist stays as it is written,
/// and so does a link that cannot be followed: one of a circle, and one that cannot be read, for which `refuseWhatIsNoFile` refuses
/// the database's path.
func placesOnTheWay(to path: String) -> [[String]] {
  let full =
    path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
  // as many as Linux follows
  var linksLeft = 40
  var places: [[String]] = [[]]
  for name in full.split(separator: "/") {
    places.append(place(of: String(name), in: places.last ?? [], &linksLeft))
  }
  return places
}

/// The real path of what `folder`, a real path, has by `name`.
private func place(of name: String, in folder: [String], _ linksLeft: inout Int) -> [String] {
  if name == "." { return folder }
  if name == ".." { return folder.dropLast() }
  let place = folder + [name]
  let path = "/" + place.joined(separator: "/")
  var found = stat()
  guard unsafe lstat(path, &found) == 0, found.st_mode & S_IFMT == S_IFLNK, linksLeft > 0 else {
    return place
  }
  linksLeft -= 1
  let target: String
  do {
    target = try FileManager.default.destinationOfSymbolicLink(atPath: path)
  } catch {
    // a link, but one that cannot be read
    return place
  }
  return target.split(separator: "/").reduce(target.hasPrefix("/") ? [] : folder) {
    vigil.place(of: String($1), in: $0, &linksLeft)
  }
}
