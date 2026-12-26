public import ArgumentParser
import Blobs
import Domain
import Foundation
import HTTP
import Journal
import Service
import Store
import Tools

extension Settings {
  /// The service the admin commands and serve work on: the database and the blob directory `init` made, the database
  /// opened and the blob directory seen to take a file, so a path the service cannot use is refused here, by its
  /// setting's name, and not at the first batch. A path where nothing is is refused, never made, so a path written
  /// wrong never starts an empty database. `whenLost` is `Store`'s.
  func service(whenLost: @escaping @Sendable () -> Void) async throws -> Service {
    let path = try requireDatabasePath()
    try await refuseWhatIsNoFile(at: path)
    let files = FileManager.default
    guard files.fileExists(atPath: path) else {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), where no database is"
          + (try ofASavedCopy(beside: path)
            ?? ": `vigil-admin init` makes one, at install or to start a new database; no other command makes one, so a path "
            + "written wrong is not taken for an empty database. \(whereOneWasThere)"),
        exitStatus: noDatabaseExitStatus)
    }
    guard files.isWritableFile(atPath: path) else {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), and vigil cannot write the file: "
          + (readOnlyFix(at: path)
            ?? "where it is vigil's database, chown it to the user vigil runs as (chmod u+rw), or else give that "
            + "database's path"))
    }
    try requireWritableFolder(of: path)
    let place = blobPlace(beside: path)
    guard files.fileExists(atPath: place.root.path) else {
      try refuseObstacle(at: place)
      let folder = URL(filePath: path).deletingLastPathComponent()
      let making =
        leads(place.root, through: folder)
        // root would follow a link that this user made there, and give its target away
        ? "as the user vigil runs as, who can write \(folder.path), so that root writes nothing there; from a root shell: "
          + "`runuser -u <user> -- mkdir -p -m 0750 \(shellWord(place.root.path))`"
        : "as root, with the user and the group vigil runs as: "
          + "`install -d -o <user> -g <group> -m 0750 \(shellWord(place.root.path))`"
      throw Mistake(
        words:
          "\(place.setting), which does not exist, while the database does: give the directory `vigil-admin init` made "
          + "with the database, or, where that one is gone, make an empty one \(making); no command makes "
          + "it beside a database that is there, so a path written wrong is not taken for an empty blob directory"
      )
    }
    let blobs = try writableBlobs(place)
    return Service(
      store: try await openStore(at: path, whenLost: whenLost), blobs: blobs,
      readingHeldWhileFileAt: readingHeldWhile)
  }

  /// What `init` makes: the blob directory, seen to take a file, and then the database, so a refusal leaves no
  /// database behind that a second `init` would refuse.
  func install() async throws -> (database: String, blobs: URL) {
    let path = try requireDatabasePath()
    try await refuseWhatIsNoFile(at: path)
    let files = FileManager.default
    guard !files.fileExists(atPath: path) else {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), which already holds a file: if it is vigil's database, serve and the other commands "
          + "take it as it is; to start a new one, \(startingANewOne)")
    }
    let folder = URL(filePath: path).deletingLastPathComponent().path
    guard files.fileExists(atPath: folder) else {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), whose directory does not exist: make it as root, with the user and the group "
          + "vigil runs as: `install -d -o <user> -g <group> -m 0750 \(shellWord(folder))`")
    }
    try requireWritableFolder(of: path)
    let place = blobPlace(beside: path)
    if !files.fileExists(atPath: place.root.path) {
      try refuseObstacle(at: place)
    }
    do {
      try Blobs(root: place.root).makeRoot()
    } catch {
      throw cannotWrite(place, error)
    }
    _ = try writableBlobs(place)
    do {
      try await Store.make(at: path)
    } catch StoreError.logWithoutDatabase(_, let log) {
      throw try leftByADatabase(at: path, log: log)
    } catch {
      throw Mistake(
        words: "DATABASE_PATH is \(path), where SQLite could not make a database: \(error)")
    }
    await (try await openStore(at: path, whenLost: {})).close()
    return (path, place.root)
  }

  private func requireDatabasePath() throws -> String {
    guard let databasePath else {
      throw Mistake(words: "DATABASE_PATH is required: the SQLite file vigil keeps its data in")
    }
    return databasePath
  }

  /// Refuses a DATABASE_PATH that something but a file stands at or on the way to, or that a database left its log or its
  /// journal at. It is asked before the rights of the file and its directory are, as the fix of those is wrong for a
  /// device: nobody gives /dev to vigil's user.
  private func refuseWhatIsNoFile(at path: String) async throws {
    let isADirectory = Mistake(
      words:
        "DATABASE_PATH is \(path), a directory's path: name the SQLite file in it, "
        + URL(filePath: path).appending(path: "vigil.db").path)
    // made or not, as no file's path ends so
    guard !path.hasSuffix("/") else { throw isADirectory }
    var found = stat()
    guard unsafe stat(path, &found) == 0 else {
      // no file is there, as by a link to nothing, or it could not be looked at
      let isMissing = [ENOENT, ENOTDIR].contains(errno)
      try await refuseWhatADatabaseLeft(at: path)
      if let obstacle = obstacle(at: path) {
        throw Mistake(
          words: "DATABASE_PATH is \(path): \(obstacle)",
          exitStatus: isMissing ? noDatabaseExitStatus : 2)
      }
      return
    }
    switch found.st_mode & S_IFMT {
    case S_IFREG: return
    case S_IFDIR: throw isADirectory
    default:
      throw Mistake(
        words:
          "DATABASE_PATH is \(path): \(kind(of: found)) is there, where SQLite keeps no database: give the path of a "
          + "file on disk")
    }
  }

  /// Refuses a path where no file is while the log or the journal of a database stands there, as where the file alone was
  /// moved. The package refuses such a log itself, and only once `init` has made the blob directory; a journal it does not
  /// refuse, and SQLite deletes it where a database is made.
  private func refuseWhatADatabaseLeft(at path: String) async throws {
    var found = stat()
    guard unsafe lstat(path, &found) == 0 else {
      let left = [path + "-wal", path + "-journal"].filter(holdsSomething)
      guard left.isEmpty else { throw try leftByADatabase(at: path, file: path, left) }
      return
    }
    // a link that leads to no file: its database's log stands beside the link's target, where the package looks, and one
    // beside the link itself says nothing of a database that may be whole on a disk that is not mounted. This open makes
    // nothing, and what else it is refused for the caller says
    do {
      await (try await Store(path: path)).close()
    } catch StoreError.logWithoutDatabase(_, let log) {
      throw try leftByADatabase(at: path, log: log)
    } catch {}
  }

  /// What a refusal of a path where no database is says, in place of what it says else, where a vigil saved a copy of a lost
  /// one beside it: nil where none lies there.
  private func ofASavedCopy(beside path: String) throws(Mistake) -> String? {
    try copyOfALostDatabase(beside: path).map {
      ". A vigil that lost its database saved \($0) there: \(whetherACopyGoesBack)"
    }
  }

  /// `savedCopy`, by words where it cannot be told whether one lies there.
  func copyOfALostDatabase(beside path: String, orAnUnfinishedOne: Bool = false) throws(Mistake)
    -> String?
  {
    do {
      return try savedCopy(besideDatabase: path, orAnUnfinishedOne: orAnUnfinishedOne)
    } catch {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), and the names in its directory cannot be read (\(error.localizedDescription)), where a "
          + "vigil that lost its database may have saved a copy: name vigil's own file, or give the user vigil runs as every "
          + "right to that directory (chmod u+rwx)")
    }
  }

  /// `leftByADatabase(at:file:_:)` of `log`, beside which the package found the file missing or empty.
  private func leftByADatabase(at path: String, log: String) throws(Mistake) -> Mistake {
    let file = String(log.dropLast("-wal".count))
    return try leftByADatabase(
      at: path, file: file, [log] + [file + "-journal"].filter(holdsSomething))
  }

  /// What is said of a database whose file was moved away alone, emptied or deleted: `left` is its log, its journal or
  /// both, in this order, and `file` where its file belongs, which is a link's target where one is at `path`. RUNBOOK.md's
  /// "A log without its database" has the way back of files that were only moved.
  private func leftByADatabase(at path: String, file: String, _ left: [String]) throws(Mistake)
    -> Mistake
  {
    let isEmptied = FileManager.default.fileExists(atPath: file)
    var found = stat()
    let isALink = unsafe lstat(path, &found) == 0 && found.st_mode & S_IFMT == S_IFLNK
    let all = left.joined(separator: " and ")
    let whatIsThere = isEmptied ? "an empty file and no database is" : "no database is"
    let place =
      isALink
      ? "a link to \(file), where \(whatIsThere), but beside \(file)"
      : "where \(whatIsThere), but beside it"
    let whatItsEndLoses =
      isEmptied
      ? "as it ends it may write the log into that empty file and then delete the log"
      : "it may hold the only whole copy of that database, which is gone once it ends"
    // vigil's database is in WAL, so a journal is not its own: that, as an empty file, was put there since, and by a
    // journal SQLite could cut a file that comes back to nothing
    let isOnlyMoved = !isEmptied && left == [file + "-wal"]
    let movingBack =
      isOnlyMoved
      ? "Where none runs, files were only moved, within their disk or while no vigil ran, and nothing has opened the "
        + "database since (a start that was refused has not, but for one that lost a file as it opened it), put every one of them "
        + "back where it was, \(file) last, as a start that finds it without its log opens it without the last writes. "
        + "Else ask vigil's maintainer, as it says"
      : "Where none runs, ask vigil's maintainer, as it says"
    // `init` makes no database through a link
    let namingTheFile =
      isALink ? "have DATABASE_PATH name \(file) itself, which the link leads to, then " : ""
    let putAway = (isEmptied ? [file] : []) + left
    return Mistake(
      words:
        "DATABASE_PATH is \(path), \(place) \(left.count == 1 ? "stands" : "stand") \(all), which may hold the last "
        + "writes of the database that was there, so none is opened or made there. Look first whether a vigil still runs "
        + "on that database (`pgrep -af 'vigil serve'`): \(whatItsEndLoses), so neither it nor the machine is stopped or "
        + "restarted, no file is moved back and none is given to sqlite3, but RUNBOOK.md's \"A log without its database\" is "
        + "read"
        + (try ofASavedCopy(beside: path)
          ?? ". \(movingBack). For a new database, \(namingTheFile)"
          + "move \(putAway.joined(separator: " and ")) to another folder, as the user vigil runs as and not as "
          + "root, which would write through a path that this user could have made a link of, and then run `vigil-admin init`"),
      exitStatus: noDatabaseExitStatus)
  }

  /// What is said where the log beside the database's file went while this command opened the two. The next open finds no
  /// loss, so this alone tells of it.
  func logLostInTheOpen(of path: String, log: String, _ writes: StoreError.LostLogsWrites)
    throws(Mistake)
    -> Mistake
  {
    Mistake(
      words:
        "DATABASE_PATH is \(path), and as vigil opened it something deleted its log, \(log), or put another in its "
        + "place: \(writes.words). \(noStartIsMade)"
        + (try ofASavedCopy(beside: path) ?? ""),
      exitStatus: noDatabaseExitStatus)
  }

  /// Whether more than an empty file is at `file`: a log or a journal of no bytes holds no write, and a folder there keeps
  /// SQLite from making its own.
  private func holdsSomething(_ file: String) -> Bool {
    var found = stat()
    return unsafe lstat(file, &found) == 0
      && (found.st_mode & S_IFMT != S_IFREG || found.st_size > 0)
  }

  /// Whether a name on the way to `place` is looked up in `folder`, or in a folder inside it, by whatever links and `..`
  /// the two are written with: who can write `folder` can put a link under that name, also where one there leads out again.
  private func leads(_ place: URL, through folder: URL) -> Bool {
    let wanted = placesOnTheWay(to: folder).last ?? []
    return placesOnTheWay(to: place).dropLast().contains { $0.starts(with: wanted) }
  }

  /// The real path of each place on the way from the root to `place`, `place` last, by its names. What does not exist has
  /// no link in it, and stands under the real path of what does.
  private func placesOnTheWay(to place: URL) -> [[String]] {
    var ways = [["/"]]
    for name in place.pathComponents.dropFirst() {
      let folder = ways.last ?? []
      // a real path has no link, so its `..` is the folder it is written in
      ways.append(
        name == ".."
          ? Array(folder.prefix(max(1, folder.count - 1))) : realPath(of: folder + [name]))
    }
    return ways
  }

  /// `names` where nothing is found by them.
  private func realPath(of names: [String]) -> [String] {
    guard let path = unsafe realpath(NSString.path(withComponents: names), nil) else {
      return names
    }
    defer { unsafe free(path) }
    return unsafe URL(filePath: String(cString: path)).pathComponents
  }

  private func refuseObstacle(at place: (root: URL, setting: String)) throws {
    guard let obstacle = obstacle(at: place.root.path) else { return }
    throw Mistake(words: "\(place.setting): \(obstacle)")
  }

  /// What keeps anything from being found or made at `path`, where nothing is found, with its fix: the first place on
  /// the way from the root that is no directory, a link that leads nowhere, or one that cannot be looked at. Nil where
  /// all that is missing is not made yet.
  private func obstacle(at path: String) -> String? {
    let names = URL(filePath: path).path.split(separator: "/")
    var place = ""
    for (index, name) in names.enumerated() {
      place += "/\(name)"
      var found = stat()
      guard unsafe stat(place, &found) == 0 else {
        return obstacle(at: place, failure: errno)
      }
      if index < names.count - 1, found.st_mode & S_IFMT != S_IFDIR {
        return
          "\(kind(of: found)) stands at \(place), where a directory is wanted: give a path in a directory"
      }
    }
    return nil
  }

  /// Why `place` could not be looked at, with its fix; nil where nothing is there.
  private func obstacle(at place: String, failure: Int32) -> String? {
    switch failure {
    case ENOENT, ENOTDIR, ELOOP: return obstacle(atTheLink: place, failure: failure)
    case EACCES:
      return
        "vigil cannot look at \(place) (\(errorWords(failure))), as the user it runs as may not enter a directory on "
        + "the way (`namei -l \(shellWord(place))`, as root, shows each with its owner and mode): chown that "
        + "directory to that user (chmod u+rwx) where it is vigil's alone, or give a path that user can reach; `vigil-admin` runs a "
        + "command by hand as that user"
    case ENAMETOOLONG:
      return "vigil cannot look at \(place) (\(errorWords(failure))): give another path"
    default: return unreadable(place, failure)
    }
  }

  private func unreadable(_ place: String, _ failure: Int32) -> String {
    "vigil cannot look at \(place) (\(errorWords(failure))): look at the filesystem it is on"
  }

  /// Where a link at `place` leads that nothing is found by, with its fix; nil where nothing is there, no link either.
  private func obstacle(atTheLink place: String, failure: Int32) -> String? {
    var found = stat()
    guard unsafe lstat(place, &found) == 0 else {
      return errno == ENOENT ? nil : unreadable(place, errno)
    }
    guard found.st_mode & S_IFMT == S_IFLNK else { return nil }
    let link: String
    do {
      link =
        "at \(place) stands a link to \(try FileManager.default.destinationOfSymbolicLink(atPath: place))"
    } catch {
      return
        "at \(place) stands a link that cannot be read (\(error.localizedDescription)): look at the filesystem it is on"
    }
    guard failure != ELOOP else {
      return
        "\(link), which leads round in a circle: take it away (`rm \(shellWord(place))`) or give another path"
    }
    // no `rm` alone: what it led to may be on a disk that is not mounted, and `init` would then start an empty database
    return
      "\(link), which leads \(failure == ENOENT ? "to nothing" : "through something that is no directory"): give the "
      + "path it was to lead to, or put back what stood there (is its disk mounted?), or, where the link itself is "
      + "wrong, take it away (`rm \(shellWord(place))`)"
  }

  /// What a refusal calls what was found where it is not wanted: anything but a directory.
  private func kind(of found: stat) -> String {
    switch found.st_mode & S_IFMT {
    case S_IFREG: "a file"
    case S_IFIFO: "a pipe"
    case S_IFSOCK: "a socket"
    default: "a device"
    }
  }

  private func requireWritableFolder(of path: String) throws {
    let folder = URL(filePath: path).deletingLastPathComponent().path
    guard FileManager.default.isWritableFile(atPath: folder) else {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), and vigil cannot write the directory \(folder), where SQLite keeps the "
          + "file's -wal and -shm beside it: "
          + (readOnlyFix(at: folder)
            ?? "give a path in a directory the user vigil runs as owns and has every right to (chmod u+rwx), or "
            + "chown this one to that user where it is vigil's alone"))
    }
  }

  /// How vigil comes to write what is at `path` on a filesystem that is read-only to it, where neither a chown nor a chmod
  /// changes anything; nil where it is not.
  private func readOnlyFix(at path: String) -> String? {
    guard unsafe access(path, W_OK) != 0, errno == EROFS else { return nil }
    return
      "its filesystem is read-only to vigil: under systemd give a path inside the StateDirectory, or name the "
      + "database's directory \(byReadWritePaths)"
  }

  /// How a directory outside the StateDirectory is given to the service.
  private var byReadWritePaths: String {
    "by ReadWritePaths= in a drop-in of vigil.service, then run `systemctl daemon-reload` (RUNBOOK.md, Install step 3)"
  }

  /// The blob directory, and how its setting is named in a refusal: BLOB_DIR, or blobs/ beside the database.
  private func blobPlace(beside path: String) -> (root: URL, setting: String) {
    if let blobDirectory {
      return (URL(filePath: blobDirectory), "BLOB_DIR is \(blobDirectory)")
    }
    let root = URL(filePath: path).deletingLastPathComponent().appending(path: "blobs")
    return (root, "BLOB_DIR is left out, so blobs beside the database, \(root.path)")
  }

  private func writableBlobs(_ place: (root: URL, setting: String)) throws -> Blobs {
    let blobs = Blobs(root: place.root)
    do {
      try blobs.checkWritable()
    } catch {
      throw cannotWrite(place, error)
    }
    return blobs
  }

  private func cannotWrite(_ place: (root: URL, setting: String), _ error: any Error) -> Mistake {
    Mistake(
      words:
        "\(place.setting), which vigil cannot write (\(error.localizedDescription)): give a directory the user vigil "
        + "runs as owns and has every right to (chmod u+rwx); under systemd it is inside the StateDirectory or named "
        + byReadWritePaths)
  }

  /// How a new database takes the place of the file at DATABASE_PATH. That may be one of another kind that was put over a
  /// database's, whose last writes the log beside it holds.
  private var startingANewOne: String {
    "move it to another folder, and with it the -wal and the -journal where they stand beside it, as they may hold a "
      + "database's last writes, then run `vigil-admin init`"
  }

  /// What comes before anything else is done at a path where no file is or an empty one.
  private var whereOneWasThere: String {
    "Where a database was there, a vigil that still runs on it (`pgrep -af 'vigil serve'`) may have it whole: none is "
      + "stopped or started, and RUNBOOK.md's \"A log without its database\" is read"
  }

  /// Opens the database at `path`, and keeps it from others' reading.
  private func openStore(at path: String, whenLost: @escaping @Sendable () -> Void) async throws
    -> Store
  {
    let files = FileManager.default
    do {
      let store = try await Store(
        path: path, failingWhileFileAt: databaseFailsWhile, whenLost: whenLost)
      // a file made before the umask was set, or copied in, may be readable by all
      for file in [path, path + "-wal", path + "-shm"] where files.fileExists(atPath: file) {
        guard unsafe chmod(file, 0o640) == 0 else {
          await store.close()
          throw Mistake(
            words:
              "DATABASE_PATH is \(path), and \(file) is another user's file, which vigil cannot keep from "
              + "others' reading: chown it to the user vigil runs as")
        }
      }
      return store
    } catch let mistake as Mistake {
      throw mistake
    } catch StoreError.logWithoutDatabase(_, let log) {
      throw try leftByADatabase(at: path, log: log)
    } catch StoreError.logLostInTheOpen(_, let log, let writes) {
      throw try logLostInTheOpen(of: path, log: log, writes)
    } catch StoreError.emptyFile {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), an empty file and no database"
          + (try ofASavedCopy(beside: path)
            ?? ". \(whereOneWasThere). Else name vigil's own file, or, to start on an empty one, \(startingANewOne)"),
        exitStatus: noDatabaseExitStatus)
    } catch StoreError.notADatabase {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), not a database vigil made"
          + (try ofASavedCopy(beside: path)
            ?? ": name vigil's own file, or, to start on an empty one, \(startingANewOne)"))
    } catch StoreError.otherSchema(_, let version) {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), a database of schema \(version), and this vigil reads schema "
          + "\(schemaVersion) alone: run the vigil that made it, or put back the copy taken before the upgrade"
      )
    } catch StoreError.noFile {
      // one was there as `refuseWhatIsNoFile` looked
      throw try fileLostInTheOpen(of: path, isSeen: true, found: "no file is there")
    } catch StoreError.cannotOpen(_, let why, .losesRows) {
      throw try fileLostInTheOpen(of: path, isSeen: true, found: why)
    } catch StoreError.cannotOpen(_, let why, .isNotKnown) {
      throw try fileLostInTheOpen(of: path, isSeen: false, found: why)
    } catch StoreError.cannotOpen(_, let why, .mayDo) {
      throw Mistake(
        words:
          "DATABASE_PATH is \(path), which SQLite could not open now, and may the next time: \(why)"
      )
    } catch {
      throw Mistake(words: "DATABASE_PATH is \(path), which SQLite could not open: \(error)")
    }
  }

  /// What is said of a database that was not opened, where its file, or what is beside it, was moved, deleted or replaced
  /// meanwhile, which the open has seen, or may have been.
  func fileLostInTheOpen(of path: String, isSeen: Bool, found: String) throws(Mistake)
    -> Mistake
  {
    Mistake(
      words:
        "DATABASE_PATH is \(path), and as vigil opened it something \(isSeen ? "" : "may have ")moved, deleted or replaced the "
        + "file or what is beside it. \(noStartIsMade)" + (try ofASavedCopy(beside: path) ?? "")
        + ". What was found: \(found)",
      exitStatus: noDatabaseExitStatus)
  }

  /// What is said of a start that may have lost a file of the database.
  private var noStartIsMade: String {
    "The next start would open what is there as if nothing was lost, so none is made, no vigil that runs on it "
      + "(`pgrep -af 'vigil serve'`) is stopped, nothing is moved and nothing is given to sqlite3, before RUNBOOK.md's \"A log "
      + "without its database\" is read"
  }

  /// LISTEN_ADDR's host and port, split at the last colon: an IPv6 host holds colons, inside brackets.
  func listenHostAndPort() throws -> (host: String, port: Int) {
    guard let colon = listenAddress.lastIndex(of: ":"),
      let port = Int(listenAddress[listenAddress.index(after: colon)...]),
      colon > listenAddress.startIndex
    else {
      throw Mistake(
        words: "LISTEN_ADDR is \(listenAddress), not <host>:<port> (\(defaultListenAddress))")
    }
    guard (0...65_535).contains(port) else {
      throw Mistake(
        words: "LISTEN_ADDR is \(listenAddress): a port is 0 to 65535, and 0 takes a free one")
    }
    var host = listenAddress[..<colon]
    if host.hasPrefix("["), host.hasSuffix("]") {
      host = host.dropFirst().dropLast()
    }
    return (String(host), port)
  }

  /// CALLER_ADDRESS_HEADER's header, nil where it is left out.
  func callersHeader() throws(Mistake) -> CallerAddressHeader? {
    guard let name = callerAddressHeader else { return nil }
    let fix =
      "give the name of the header in which the proxy in front of vigil writes the caller's address and nobody else can "
      + "(Vigil-Caller; RUNBOOK.md, Install step 4), or leave it out, and calls are counted by project alone"
    do {
      return try CallerAddressHeader(name)
    } catch {
      switch error {
      case .noHeadersName:
        throw Mistake(
          words: "CALLER_ADDRESS_HEADER is \(name), which is no header's name: \(fix)")
      case .forwardedFor:
        throw Mistake(
          words:
            "CALLER_ADDRESS_HEADER is \(name), which vigil does not read, as its addresses may be a network's in front of "
            + "the proxy or the caller's own words: \(fix)")
      }
    }
  }

  func requirePublicURL() throws(Mistake) -> String {
    try address(publicURL, setting: "PUBLIC_URL", of: "the address apps and CI reach vigil at")
  }

  func requireVigilURL() throws(Mistake) -> String {
    try address(vigilURL, setting: "VIGIL_URL", of: "the address of vigil's server")
  }

  /// The address a path is put after: an http or https URL with a host, its last "/" left off.
  private func address(_ value: String?, setting: String, of what: String) throws(Mistake) -> String
  {
    guard let value else {
      throw Mistake(words: "\(setting) is required: \(what)")
    }
    guard let url = URL(string: value), url.scheme == "https" || url.scheme == "http",
      url.host?.isEmpty == false
    else {
      throw Mistake(
        words:
          "\(setting) is \(value), not an http or https URL with a host: \(what) (https://vigil.example.com)"
      )
    }
    return value.hasSuffix("/") ? String(value.dropLast()) : value
  }

  /// Refuses a second serve on one blob directory, whose start would delete the first's uploads in flight.
  func holdBlobs(of service: Service) throws {
    let place = blobPlace(beside: try requireDatabasePath())
    let isHeld: Bool
    do {
      isHeld = try service.holdBlobs()
    } catch let error as HoldFailed {
      throw Mistake(
        words:
          "\(place.setting), which vigil cannot lock (\(errorWords(error.errno))): give a directory the user vigil runs as "
          + "can read as well as write (chmod u+rwx), on a filesystem that takes flock")
    }
    guard !isHeld else { return }
    throw Mistake(
      words:
        "\(place.setting), which another `vigil serve` runs on: `pgrep -af 'vigil serve'` names it; stop it, or give "
        + "this one a DATABASE_PATH and a BLOB_DIR of its own")
  }
}

/// `path` as a shell reads it back in a command of a refusal: as it stands where it holds nothing a shell takes for more
/// than a letter, and else in single quotes.
private func shellWord(_ path: String) -> String {
  if path.wholeMatch(of: /[A-Za-z0-9_@%+=:,.\/-]+/) != nil { return path }
  return "'\(replacingEach("'", in: path, with: #"'\''"#))'"
}

/// The clock, read at the entry point: the machine's, or the instant a test's `CLOCK_FILE` holds.
func now() -> Timestamp {
  guard let path = entrySettings.clockFile else {
    return Timestamp(rawValue: Int64(holding: Date().timeIntervalSince1970 * 1_000_000))
  }
  do {
    return try instant(inClockFile: path)
  } catch {
    fatalError("the clock file gave an instant at the start, and gives none now: \(error)")
  }
}

/// The instant a test wrote to its clock file.
func instant(inClockFile path: String) throws -> Timestamp {
  let text: String
  do {
    text = try String(contentsOfFile: path, encoding: .utf8)
  } catch {
    throw Mistake(words: "CLOCK_FILE is \(path), which cannot be read (\(error)): \(clockFileFix)")
  }
  guard let instant = Int64(text) else {
    throw Mistake(
      words: "CLOCK_FILE is \(path), which holds \(text.debugDescription): \(clockFileFix)")
  }
  return Timestamp(rawValue: instant)
}

private let clockFileFix =
  "write the microseconds since the epoch the clock is to stand at there, or leave CLOCK_FILE, the tests' lever, out"

/// An admin refusal in the command's words.
func words(_ refusal: AdminRefusal) -> Mistake {
  switch refusal {
  case .projectExists(let slug):
    Mistake(
      words: "a project is named \(slug) already: vigil-admin key create \(slug) adds a key to it")
  case .noProject(let slug):
    Mistake(words: "no project is named \(slug): vigil-admin project create \(slug) creates it")
  case .projectFolderIsALink(let slug, let error):
    Mistake(words: "nothing of \(slug) is deleted: \(error), and run this again")
  case .projectMayBeInACopy(let slug, let copy):
    Mistake(
      words:
        "nothing of \(slug) is deleted: a vigil that lost its database saved \(copy), whose rows may name files that this would "
        + "delete: \(whetherACopyGoesBack). Give this command again once it lies there no more; the copy may hold \(slug)'s "
        + "data too, which this command never deletes: the copy itself is deleted by hand once nobody goes back to it"
    )
  case .projectNotDeleted(let slug, let error):
    Mistake(
      words:
        "\(slug) is not deleted yet: the project is there, and some or all of its reports' bodies, keys and rows may be "
        + "gone. Mend what the error names, if anything, and run vigil-admin project delete \(slug) again, which ends it: \(error)"
    )
  case .symbolFilesLeft(let slug, let error):
    Mistake(
      words:
        "\(slug) is deleted, its rows and keys too, but not all of its symbol files, which nobody needs and no command comes to "
        + "again. Mend what the error names, and systemctl restart vigil deletes them; of each file that it cannot delete "
        + "either, the journal has a line, serve: symbol file not deleted, and of a folder that it cannot read, serve: "
        + "symbol folder not read: \(error)")
  case .noKey(let length):
    // what was given is not said again, as it may be a token
    Mistake(
      words:
        "no project has the key that was given, of \(length) characters, and a key has \(secretLength): vigil-admin key "
        + "list <project> prints a project's keys. Nothing was revoked")
  case .tokenExists(let name):
    Mistake(
      words:
        "a token is named \(name) already: vigil-admin token revoke \(name), then create it again")
  case .noToken(let name):
    Mistake(words: "no token is named \(name): vigil-admin token list names them")
  case .notAName(let given):
    Mistake(
      words:
        "\(withoutActingCharacters(given)) is no name for a project or a token: a name is lower-case "
        + "letters, digits and hyphens, a letter first, \(maxNameLength) characters at most (shop-ios)"
    )
  case .vigilsOwnName:
    Mistake(
      words:
        "vigil is no name for a token: it is the author of what vigil itself writes in a finding's log, and an agent's "
        + "words there would read as vigil's: give another name (daily-agent, shop-ci)")
  case .notABinaryName(let given):
    Mistake(
      words:
        "\(withoutActingCharacters(given)) is no binary's name: give the file name a setup gap shows "
        + "(libvendor.so, VendorKit): letters, digits and . _ + - without a path, \(maxBinaryNameBytes) bytes "
        + "at most")
  case .binaryDeclared(let project, let name):
    Mistake(
      words:
        "\(name) is declared symbol-less in \(project) already: vigil-admin binary list \(project) "
        + "shows it with its reason")
  case .binaryNotDeclared(let project, let name):
    Mistake(
      words:
        "\(name) is not declared symbol-less in \(project): vigil-admin binary list \(project) names "
        + "those that are")
  case .noService(let project, let name):
    Mistake(
      words:
        "\(project) has no service named \(name): a service is made by the first batch, settings call or "
        + "registration that names it, and vigil-admin service list \(project) names those it has")
  case .tooManyBudgets(let project, let service, let count, let jsonBytes):
    Mistake(
      words:
        "nothing was set: \(service) of \(project) would have \(count) time budgets, which take \(jsonBytes) bytes of every "
        + "answer to its SDK, and a service has \(maxOperationNames) of them at the most, of \(maxBudgetsJSONBytes) bytes at "
        + "the most: take some away in the same command, with --no-budget <operation> for each, which vigil-admin service "
        + "list \(project) names")
  case .noBudget(let project, let service, let operation):
    Mistake(
      words:
        "nothing was set: \(service) of \(project) has no time budget of \(withoutActingCharacters(operation)): vigil-admin "
        + "service list \(project) names those it has")
  case .nothingToSet(let project, let service):
    Mistake(
      words:
        "nothing to set: give --rate <fraction>, --threshold <severity>, --budget <operation>=<ms> or --no-budget "
        + "<operation>, as in "
        + "vigil-admin service set \(project) \(service) --rate 0.1")
  case .storage(let error):
    Mistake(words: "the database or the blob directory failed: \(error)")
  case .databaseLost(let lost, let deleting):
    Mistake(
      words:
        "\(lost). Move and open nothing: RUNBOOK.md's \"A log without its database\" says what is done. Give this command "
        + "again once the database is back"
        + (deleting.map { ", as the copy that vigil saves may still hold \($0)" } ?? ""))
  }
}

/// Runs `body` on the service the settings name, and closes it however `body` ends. `whenLost` is `Store`'s: an admin
/// command says a loss by the error it ends with.
func withService<T>(
  _ settings: Settings, whenLost: @escaping @Sendable () -> Void = {},
  _ body: (Service) async throws -> T
) async throws -> T {
  let service = try await settings.service(whenLost: whenLost)
  do {
    let answer = try await body(service)
    await service.close()
    return answer
  } catch {
    await service.close()
    throw error
  }
}

/// Runs an admin call on the service the settings name, its refusal worded.
func admin<T>(_ call: (Service) async throws(AdminRefusal) -> T) async throws -> T {
  try await withService(entrySettings) { service in
    do throws(AdminRefusal) {
      return try await call(service)
    } catch {
      throw words(error)
    }
  }
}

/// The commands that are run on the box as `vigil-admin` (deploy/vigil-admin), under a root of that name, so that their
/// usage is what the box takes. The gate's check of how a text names an admin command reads them here.
struct VigilAdmin: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "vigil-admin",
    subcommands: [
      Init.self, ProjectCommand.self, KeyCommand.self, TokenCommand.self, BinaryCommand.self,
      ServiceCommand.self, ToolCalls.self,
    ])

  /// Whether `arguments` name one of them, or ask for the help of one. No word, or `help` alone, names none.
  static func takes(_ arguments: [String]) -> Bool {
    let named = arguments.first == "help" ? arguments.dropFirst().first : arguments.first
    guard let name = named else { return false }
    return configuration.subcommands.contains { $0.configuration.commandName == name }
  }
}

struct Init: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "init",
    abstract:
      "Make the database at DATABASE_PATH and the blob directory, at install or to start a new database: no other "
      + "command makes them.")

  func run() async throws {
    let made = try await entrySettings.install()
    print(
      "made the database \(made.database) and the blob directory \(made.blobs.path): serve and the other commands "
        + "take them from now")
  }
}

struct Serve: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Serve the API on LISTEN_ADDR until SIGTERM.")

  func run() async throws {
    keepLittleFreedMemory()
    // a journal whose reader has gone answers a write with EPIPE, which `journal` drops, not with a signal that ends
    // serve
    signal(SIGPIPE, SIG_IGN)
    let settings = entrySettings
    let notifier = settings.notifySocket.map(SystemdNotifier.init)
    let (asks, asked) = AsyncStream<AskerOfACopy>.makeStream(bufferingPolicy: .bufferingNewest(1))
    callAtEachCopySignal { asked.yield(.aPerson) }
    let whenLost: @Sendable () -> Void = { asked.yield(.theLoss) }
    let ending = Ending()
    try await withService(settings, whenLost: whenLost) { service in
      async let saved: Void = saveTheLostDatabase(
        service, asks: asks, ending: ending, notifier: notifier)
      let ended: Result<Void, any Error>
      do {
        try await serve(service, settings: settings, ending: ending, notifier: notifier)
        // the close writes too, and nothing may have since a file was lost in the stop
        try await service.lookForTheDatabasesFiles()
        ended = .success(())
      } catch is DatabaseLost {
        // saved below, and said by its own line
        ended = .success(())
      } catch {
        ended = .failure(error)
      }
      // waited for: the copy under way, that of a loss that the stop's own write found, and one that was left out
      ending.begin()
      asked.finish()
      await saved
      try ended.get()
    }
  }

  private func serve(
    _ service: Service, settings: Settings, ending: Ending, notifier: SystemdNotifier?
  ) async throws {
    let (host, port) = try settings.listenHostAndPort()
    let callerAddressHeader = try settings.callersHeader()
    try settings.holdBlobs(of: service)
    if let copy = try settings.copyOfALostDatabase(
      beside: service.databasePath, orAnUnfinishedOne: true)
    {
      journal(CopyNotRestored(file: copy))
    } else {
      let interrupted = try await service.deleteInterruptedUploads(
        left: { journal(SymbolFileNotDeleted(file: $0.file, error: $0.error)) },
        unread: { journal(SymbolFolderNotRead(folder: $0.file, error: $0.error)) })
      if interrupted > 0 {
        journal(InterruptedUploadsDeleted(files: interrupted))
      }
    }
    if !settings.testLevers.isEmpty {
      journal(TestLeversSet(levers: settings.testLevers))
    }
    let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    // ends at the signal to stop, or once either task below has ended without one
    let (stops, stop) = AsyncStream<Never>.makeStream()
    try await withThrowingTaskGroup { group in
      group.addTask {
        defer { stop.finish() }
        try await HTTP.serve(
          service, host: host, port: port, version: version,
          callerAddressHeader: callerAddressHeader, clock: now,
          reportsStored: { wake.yield() },
          listening: {
            notify("READY=1", by: notifier)
          },
          stopping: {
            ending.begin()
            stop.finish()
          })
      }
      group.addTask {
        defer { stop.finish() }
        try await runPasses(service, notifier: notifier, wake: wake)
      }
      if settings.workerOff == nil {
        await work(service, wakes: wakes, until: stops)
      }
      let ended = await group.nextResult()
      group.cancelAll()
      do {
        try ended?.get()
      } catch let failure as ListenFailure {
        throw words(failure, listenAddress: settings.listenAddress)
      }
    }
  }
}

func words(_ failure: ListenFailure, listenAddress: String) -> Mistake {
  switch failure {
  case .addressInUse:
    Mistake(
      words:
        "LISTEN_ADDR is \(listenAddress), where another process already listens: `ss -ltnp` names it; stop it "
        + "or give another port")
  case .noSuchAddress(let cause):
    Mistake(
      words:
        "LISTEN_ADDR is \(listenAddress), whose host names no address of this machine (\(cause)): give "
        + "127.0.0.1, or an address `ip addr` lists")
  case .other(let cause):
    Mistake(words: "LISTEN_ADDR is \(listenAddress), and listening there failed: \(cause)")
  }
}

/// Each second, in this order: the daily pass at start and every 24 hours, the verifications due (`looksPerPass` at the
/// most, and the next second's the rest), and the worker woken for a failed read come due; then the watchdog is fed, as it is after each step of the daily pass, whose
/// sweep may take longer than its time. What is due is read from the domain rows,
/// so a start's pass is the ordinary one. What a start alone does is done outside these passes: `serve` deletes the
/// uploads that were cut off before it listens, and the worker, before its first pass, counts the reading that the vigil
/// before this one did not end (`countUnendedReading`).
func runPasses(
  _ service: Service, notifier: SystemdNotifier?,
  wake: AsyncStream<Void>.Continuation
) async throws {
  var nextDaily = now()
  var isCaughtUp = false
  var declared: [DeclaredBinary]?
  var settings: [ProjectServiceSettings]?
  while !Task.isCancelled {
    // no pass runs on a lost database, and the watchdog is fed all the same: its kill would end the last that has the file
    guard service.databaseLost == nil else {
      notify("WATCHDOG=1", by: notifier)
      try await Task.sleep(for: .seconds(1))
      continue
    }
    if now() >= nextDaily {
      // a pass the database or the disk stopped is run again within the hour, not a day on
      let isDone = await watched(
        .daily, { await daily(service) { notify("WATCHDOG=1", by: notifier) } })
      nextDaily = now().adding(isDone ? 86_400_000_000 : 3_600_000_000)
    }
    // a stop ends the round at the step it came in: the passes and the two journals swallow it, so it is asked for
    // after them, and no line says the start's passes ran
    try Task.checkCancellation()
    await watched(.verify, { await verify(service) })
    try Task.checkCancellation()
    declared = await journalDeclarations(service, since: declared)
    settings = await journalSettings(service, since: settings)
    try Task.checkCancellation()
    wake.yield()
    notify("WATCHDOG=1", by: notifier)
    if !isCaughtUp {
      journal(CaughtUp())
      isCaughtUp = true
    }
    try await Task.sleep(for: .seconds(1))
  }
}

/// Tells systemd `state`, journaling why where its socket did not take it.
func notify(_ state: String, by notifier: SystemdNotifier?) {
  guard let notifier else { return }
  do throws(SystemdNotifier.NotTaken) {
    try notifier.send(state)
  } catch {
    journal(NotifyFailed(state: state, socket: notifier.socketName, error: error.reason))
  }
}

/// Journals each symbol-less binary declared or undeclared since `known`, the declarations of the tick before (nil
/// at start, when those standing are no news), and answers those standing now: an admin command is another process,
/// whose output no journal keeps, so serve says what it sees changed. A database that fails is the other passes' to
/// say, and the next tick compares again.
func journalDeclarations(_ service: Service, since known: [DeclaredBinary]?) async
  -> [DeclaredBinary]?
{
  let now: [DeclaredBinary]
  do {
    now = try await service.symbollessBinaries()
  } catch {
    return known
  }
  guard let known else { return now }
  // one declared again with another reason since is both: undeclared, then declared
  for binary in known where !now.contains(binary) {
    journal(
      BinaryDeclaration(
        msg: .undeclared, project: binary.project, binary: binary.name, reason: nil))
  }
  for binary in now where !known.contains(binary) {
    journal(
      BinaryDeclaration(
        msg: .declared, project: binary.project, binary: binary.name,
        reason: binary.reason))
  }
  return now
}

/// Journals each service whose settings changed since `known`, those of the tick before (nil at start), with the old
/// and the new, and answers those standing now: `service set` is another process, whose output no journal keeps.
func journalSettings(_ service: Service, since known: [ProjectServiceSettings]?) async
  -> [ProjectServiceSettings]?
{
  let now: [ProjectServiceSettings]
  do {
    now = try await service.serviceSettings()
  } catch {
    return known
  }
  guard let known else { return now }
  for set in now {
    // a service made since the tick before was made with the initial settings, and may be set already
    let before =
      known.first { $0.project == set.project && $0.service == set.service }?.settings ?? .initial
    guard before != set.settings else { continue }
    journal(
      SettingsSet(project: set.project, service: set.service, old: before, new: set.settings))
  }
  return now
}

/// `service set` changed a service's settings.
struct SettingsSet: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "service: set"
  var project: String
  var service: String
  var old: ServiceSettings
  var new: ServiceSettings
}

/// A project's binary was declared symbol-less, or the declaration taken back.
struct BinaryDeclaration: JournalEvent {
  enum Message: String, Encodable {
    case declared = "binary: declared"
    case undeclared = "binary: undeclared"
  }

  var level: JournalLevel { .info }
  var msg: Message
  var project: String
  var binary: String
  /// Why it has no symbol file; nil for a declaration taken back.
  var reason: String?
}

/// How long a pass of the tick runs before the journal names it. The sweep of a month at once, as after a stop as long,
/// took 12 s for 1.9 million rows in 747 pages, half of a database of 1.2 GB, the longest page 0.4 s, on a Core Ultra 7
/// 270K Plus with an NVMe disk.
let passRunsLongAfter: Duration = .seconds(30)

/// Runs one pass of the tick, journaled by name when it runs long, so the line before systemd's `Watchdog timeout`
/// says which pass did not return.
func watched<T>(_ pass: TickPass, _ run: () async -> T) async -> T {
  let startedAt = now()
  return await saying(
    after: passRunsLongAfter,
    { journal(PassRunningLong(pass: pass, startedAtMs: startedAt.milliseconds)) }, while: run)
}

enum TickPass: String, Encodable {
  case daily, verify
}

struct PassRunningLong: JournalEvent {
  var level: JournalLevel { .warning }
  var msg = "serve: pass running long"
  var pass: TickPass
  var startedAtMs: Int64

  enum CodingKeys: String, CodingKey {
    case msg, pass
    case startedAtMs = "started_at_ms"
  }
}

/// A symbol file that no row names and that this start could not delete: vigil serves all the same.
struct SymbolFileNotDeleted: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "serve: symbol file not deleted"
  /// Its place under `BLOB_DIR`.
  var file: String
  var error: String
  var fix =
    "nobody needs the file, and vigil serves all the same: mend what error names, as the rights of the folder that holds "
    + "it, and the next start deletes it"
}

/// A folder of symbol files whose names this start could not read, so what no row names in it stays: vigil serves all the
/// same.
struct SymbolFolderNotRead: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "serve: symbol folder not read"
  /// Its place under `BLOB_DIR`.
  var folder: String
  var error: String
  var fix =
    "give the user that vigil runs as the folder and all in it, as uploads and reports need it too, and the next start "
    + "deletes the files in it that nobody needs"
}

/// Symbol files that no row names, as a kill ended their upload or their deletion, or as that deletion failed: this start
/// deleted them.
struct InterruptedUploadsDeleted: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "serve: interrupted uploads deleted"
  var files: Int
}

/// The start's passes ran: what a test waits for before it reads what they decided. Of more deploys due than a pass looks
/// at, the next ticks look at the rest.
struct CaughtUp: JournalEvent {
  var level: JournalLevel { .info }
  var msg = "serve: caught up"
}

/// A setting only a test gives changes what this server does: on the box it is a mistake in vigil.env.
struct TestLeversSet: JournalEvent {
  var level: JournalLevel { .warning }
  var msg = "serve: test levers set"
  var levers: [String]
}

struct NotifyFailed: JournalEvent {
  var level: JournalLevel { .error }
  var msg = "systemd: notify failed"
  var state: String
  var socket: String
  var error: String
}

/// How an app of each platform starts the SDK, as a line of its code.
private func startCalls(url: String, key: String) -> String {
  """
    iOS:     Vigil.start(url: URL(string: "\(url)")!, key: "\(key)")
    Android: Vigil.start(context, "\(url)", "\(key)")
  """
}

/// The variable of a server's environment its SDK's key is in: any holder of the key writes the project's server records,
/// so no code holds it.
private let serverKeyVariable = "VIGIL_KEY"

/// How a server of a user's configures the servers' SDK, as Swift. A server started without the key is refused by the SDK,
/// which says that it is empty.
private func serverConfiguration(url: String) -> String {
  """
    Vigil.Configuration(
      url: URL(string: "\(url)")!, key: ProcessInfo.processInfo.environment["\(serverKeyVariable)"] ?? "",
      service: "<server's name>", version: "<version>", environment: .production)
  """
}

struct ProjectCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "project", abstract: "Create or delete a project.",
    subcommands: [Create.self, Delete.self])

  struct Create: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "create",
      abstract:
        "Create a project with its first ingest key, and print how an app, a server and CI send to it."
    )

    @Argument(help: "The project's name, as agents and URLs say it (shop-ios).")
    var slug: String

    func run() async throws {
      let settings = entrySettings
      let url = try settings.requirePublicURL()
      let (project, key) = try await admin { service throws(AdminRefusal) in
        try await service.createProject(slug: slug, now: now())
      }
      print(
        """
        created \(project.slug), ingest key \(key)

        The app starts the SDK first thing at launch:
        \(startCalls(url: url, key: key))

        CI's release step, with a ci token (vigil-admin token create <name> --scope ci) as VIGIL_TOKEN. The lines
        are bash's, which gives curl the token in a file: a program's own words are every user's of the machine to read:
          curl --fail-with-body -H @<(printf 'Authorization: Bearer %s\\n' "$VIGIL_TOKEN") --data-binary @<symbol file> \\
            "\(url)/api/v1/symbols?project=\(project.slug)"
          # a 413 is the answer of a proxy in front of vigil, never vigil's own: the proxy takes no file so large.
          # Send this one past it, as vigil's RUNBOOK.md says in Install, step 4
          \(gitLogOfARelease) | curl --fail-with-body \\
            -H @<(printf 'Authorization: Bearer %s\\n' "$VIGIL_TOKEN") --data-binary @- \\
            "\(url)/api/v1/releases?project=\(project.slug)&service=<ios|android>&version=<version>&build=<build>"

        A server runs in Vigil.run with this, \(serverKeyVariable) in its environment, not in its code, a key that
        vigil-admin key create \(project.slug) --kind server makes:
        \(serverConfiguration(url: url))

        A server's deploy step, bash's too, registers its release before it starts, its version the commit, with no build:
          \(gitLogOfARelease) | curl --fail-with-body \\
            -H @<(printf 'Authorization: Bearer %s\\n' "$VIGIL_TOKEN") --data-binary @- \\
            "\(url)/api/v1/releases?project=\(project.slug)&service=<server's name>&version=<version>"
        """)
    }
  }

  struct Delete: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "delete",
      abstract: "Delete a project with its rows, files and keys.")

    @Argument(help: "The project's name.")
    var slug: String

    func run() async throws {
      print(
        "deleting \(slug): its reports' bodies, then its keys and rows, \(rowsAPage) at a time, then its symbol files. This "
          + "may take minutes"
      )
      let began = ContinuousClock.now
      let deleted = try await admin { service throws(AdminRefusal) in
        try await service.deleteProject(slug: slug)
      }
      print(
        "deleted \(slug), its files, keys and rows: rows=\(deleted.rows) pages=\(deleted.pages) "
          + "duration_ms=\(milliseconds(ContinuousClock.now - began)) "
          + "longest_page_ms=\(milliseconds(deleted.longestPage))")
      for folder in deleted.foldersLeft {
        print("\(folder.path) stays, which is empty: \(folder.why)")
      }
    }
  }
}

struct KeyCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "key", abstract: "Create, list or revoke a project's ingest keys.",
    subcommands: [Create.self, List.self, Revoke.self])

  struct Create: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "create",
      abstract: "Add an ingest key to a project.")

    @Argument(help: "The project's name.")
    var project: String

    @Option(
      help: """
        app for the apps' SDKs, which every app binary holds; server for the servers' SDK, which only their \
        environments hold.
        """)
    var kind: IngestKeyKind = .app

    func run() async throws {
      let key = try await admin { service throws(AdminRefusal) in
        try await service.createKey(slug: project, kind: kind, now: now())
      }
      print("\(kind.rawValue) ingest key \(key) for \(project)")
    }
  }

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "list",
      abstract:
        "List a project's ingest keys, oldest first, and how an app and a server send with the newest of theirs."
    )

    @Argument(help: "The project's name.")
    var project: String

    func run() async throws {
      let keys = try await admin { service throws(AdminRefusal) in
        try await service.keys(slug: project)
      }
      let start = try keys.last { $0.kind == .app }.map {
        startCalls(url: try entrySettings.requirePublicURL(), key: $0.key)
      }
      let server = try keys.last { $0.kind == .server }.map {
        (key: $0.key, configuration: serverConfiguration(url: try entrySettings.requirePublicURL()))
      }
      for key in keys {
        print("\(key.key)  \(key.kind.rawValue)  created \(iso8601(key.createdAt))")
      }
      if let start {
        print("\nAn app sends with the newest app key:\n\(start)")
      } else {
        print("\(project) has no app key: vigil-admin key create \(project) adds one")
      }
      if let server {
        print(
          """

          The newest server key is \(server.key): a server has it as \(serverKeyVariable) in its environment, not in its
          code, and runs in Vigil.run with this:
          \(server.configuration)
          """)
      } else {
        print(
          "\(project) has no server key: vigil-admin key create \(project) --kind server adds one")
      }
    }
  }

  struct Revoke: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "revoke",
      abstract:
        "Revoke the ingest key that is the one line of the input: batches sent with it are refused.",
      discussion: """
        From another machine it is run by `ssh -t`: without a terminal it asks nothing, and a Ctrl-C ends the input, so a \
        key that was typed is revoked.
        """)

    @Argument(help: .hidden)
    var words: [String] = []

    func run() async throws {
      guard words.isEmpty else {
        throw Mistake(
          words:
            "key revoke takes the key as a line of its input, not among its words, which every user of the machine can "
            + "read: run vigil-admin key revoke alone, and then type the key as a line. Nothing was revoked"
        )
      }
      let isTerminal = isatty(STDIN_FILENO) == 1
      if isTerminal {
        // systemd-run, which vigil-admin is, ends alone at a Ctrl-C, and this command would read the terminal on
        FileHandle.standardError.write(
          Data(
            """
            Type the key to revoke, and then Enter. Ctrl-D, and not Ctrl-C, ends this and revokes nothing; vigil-admin \
            key list <project>, in another terminal, prints a project's keys.

            """.utf8))
      }
      let key = try keyOfTheInput(readsOneLine: isTerminal)
      try await admin { service throws(AdminRefusal) in try await service.revokeKey(key) }
      print("revoked \(key)")
    }
  }
}

/// The key that is the one line of the input, without the spaces around it. A terminal's input is read to its first line's
/// end, and any other to its own, as a second key would else go on working with no word of it. No more is read than a
/// little past a key's length, a page at a time.
private func keyOfTheInput(readsOneLine: Bool) throws -> String {
  let most = 2 * secretLength + 2
  var given = Data()
  var page = Data(count: 4096)
  while given.count <= most, !(readsOneLine && given.contains(UInt8(ascii: "\n"))) {
    let count = unsafe page.withUnsafeMutableBytes {
      unsafe read(STDIN_FILENO, $0.baseAddress, $0.count)
    }
    if count < 0, errno == EINTR { continue }
    guard count >= 0 else {
      throw Mistake(
        words:
          "the input cannot be read (\(errorWords(errno))): nothing was revoked"
      )
    }
    if count == 0 { break }
    given.append(page.prefix(count))
  }
  let again = "run vigil-admin key revoke, and then type the key as a line. Nothing was revoked"
  guard !given.isEmpty else { throw Mistake(words: "no key is on the input: \(again)") }
  let lines = String(decoding: given, as: UTF8.self)
    .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    .map { $0.trimmingCharacters(in: .whitespaces) }
  guard lines.count(where: { !$0.isEmpty }) < 2 else {
    throw Mistake(
      words:
        "more than one line of the input holds something, and one key is revoked at a time: give each in a run of its "
        + "own. Nothing was revoked")
  }
  // Ctrl-D after a key with no Enter
  guard !readsOneLine || given.contains(UInt8(ascii: "\n")) else {
    throw Mistake(words: "the line was not ended by Enter: \(again)")
  }
  guard given.count <= most else {
    throw Mistake(
      words:
        "the input is longer than a key, which has \(secretLength) characters: \(again)")
  }
  guard let key = lines.first, !key.isEmpty else {
    throw Mistake(
      words: "the first line of the input is empty, and the key is to be on it: \(again)")
  }
  return key
}

struct BinaryCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "binary",
    abstract: "Declare, list or undeclare a project's symbol-less binaries.",
    discussion: """
      A symbol-less binary is one the app ships that has no symbol file and never will (a vendor's library). \
      Declared, its frames are read as a platform's are, by the binary's name and offset: its crashes make \
      groups, and no deploy waits for its file. Errors already read stay as they were read.
      """,
    subcommands: [Declare.self, List.self, Undeclare.self])

  struct Declare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "declare",
      abstract: "Declare that a binary of the project has no symbol file and never will.")

    @Argument(help: "The project's name.")
    var project: String

    @Argument(help: "The binary's file name, as the project's setup gap shows it (libvendor.so).")
    var name: String

    @Option(help: "Why it has no symbol file (the vendor ships it stripped).")
    var reason: String

    func run() async throws {
      guard !reason.isEmpty, reason.utf8.count <= maxVerbTextBytes else {
        throw Mistake(
          words:
            "--reason is \(reason.utf8.count) bytes: say why in 1 to \(maxVerbTextBytes) bytes")
      }
      try await admin { service throws(AdminRefusal) in
        try await service.declareSymbolless(
          binary: name, slug: project, reason: reason, now: now())
      }
      print(
        "declared \(name) symbol-less in \(project): errors read from now on take its frames by its "
          + "name and offset")
    }
  }

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "list",
      abstract: "List the project's declared symbol-less binaries with their reasons.")

    @Argument(help: "The project's name.")
    var project: String

    func run() async throws {
      let binaries = try await admin { service throws(AdminRefusal) in
        try await service.symbollessBinaries(slug: project)
      }
      for binary in binaries {
        print(
          "\(binary.name)  declared \(iso8601(binary.declaredAt))  "
            + withoutActingCharacters(binary.reason))
      }
      if binaries.isEmpty {
        print("\(project) has no declared symbol-less binary")
      }
    }
  }

  struct Undeclare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "undeclare",
      abstract: "Take a declaration back: errors read from now on need the binary's symbol file.")

    @Argument(help: "The project's name.")
    var project: String

    @Argument(help: "The binary's file name.")
    var name: String

    func run() async throws {
      try await admin { service throws(AdminRefusal) in
        try await service.undeclareSymbolless(binary: name, slug: project)
      }
      print("undeclared \(name) in \(project)")
    }
  }
}

extension TokenScope: ExpressibleByArgument {}
extension ServiceKind: ExpressibleByArgument {}
extension Severity: ExpressibleByArgument {}

extension SamplingRate: ExpressibleByArgument {
  init?(argument: String) {
    guard let value = Double(argument) else { return nil }
    self.init(rawValue: value)
  }
}

extension OperationBudget: ExpressibleByArgument {
  /// `<operation>=<ms>`, split at the last `=`, as an operation's name is the app's own words.
  init?(argument: String) {
    guard let equals = argument.lastIndex(of: "="),
      let milliseconds = Int64(argument[argument.index(after: equals)...]), milliseconds > 0
    else { return nil }
    let operation = String(argument[..<equals])
    guard !operation.isEmpty else { return nil }
    self.init(operation: operation, milliseconds: milliseconds)
  }
}

struct ServiceCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "service",
    abstract: "List a project's services, or set what one is sampled and judged by.",
    discussion: """
      A service is one of the project's programs: an app's, named by its platform (ios, android), or a \
      server's. The first batch, settings call or registration that names it makes it, sampled at 1, every \
      install or trace.
      """,
    subcommands: [List.self, SetSettings.self])

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "list",
      abstract: "List the project's services with their settings, by name.")

    @Argument(help: "The project's name.")
    var project: String

    func run() async throws {
      let services = try await admin { service throws(AdminRefusal) in
        try await service.services(slug: project)
      }
      if services.isEmpty {
        print(
          "\(project) has no service yet: the first batch, settings call or registration that names one makes it"
        )
      }
      for service in services {
        print(
          "\(service.name)  \(service.kind.rawValue)  \(settingsWords(service.settings, at: now()))"
        )
      }
    }
  }

  struct SetSettings: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "set",
      abstract: "Set a service's sampling rate, log threshold or operations' time budgets.",
      discussion: "What each later record of the service is sampled and judged by.")

    @Argument(help: "The project's name.")
    var project: String

    @Argument(help: "The service's name, as vigil-admin service list names it.")
    var service: String

    @Option(
      help:
        "The share of installs or traces that send what is no problem, \(SamplingRate.rangeWords)."
    )
    var rate: SamplingRate?

    @Option(help: "The severity a line is a logged error at: info, warn, error or fatal.")
    var threshold: Severity?

    @Option(
      help: "An operation's time budget, <operation>=<ms>: one that runs longer is a problem.")
    var budget: [OperationBudget] = []

    @Option(
      help:
        "An operation whose time budget is taken away, before any is set: a service has \(maxOperationNames) at the most."
    )
    var noBudget: [String] = []

    func run() async throws {
      let change = SettingsChange(
        rate: rate, threshold: threshold, budgets: budget, budgetsTakenAway: noBudget)
      let settings = try await admin { admin throws(AdminRefusal) in
        try await admin.setService(service, of: project, changing: change, now: now())
      }
      print("\(project) \(service): \(settingsWords(settings, at: now()))")
    }
  }
}

/// A service's settings as `service list` and `service set` print them at `now`: beside the rate, each rate ingest
/// still takes, and until when.
func settingsWords(_ settings: ServiceSettings, at now: Timestamp) -> String {
  var words = "rate \(settings.rate.rawValue)"
  for replaced in settings.replacedRates where replaced.isHeld(at: now) {
    words +=
      " (\(replaced.rate.rawValue) taken until \(iso8601(replaced.replacedAt.adding(rateHeldFor))))"
  }
  words += "  threshold \(settings.threshold.rawValue)"
  for budget in settings.budgets {
    words += "  budget \(budget.operation)=\(budget.milliseconds)ms"
  }
  return words
}

struct TokenCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "token", abstract: "Create, list or revoke an API token.",
    subcommands: [Create.self, List.self, Revoke.self])

  struct Create: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "create",
      abstract: "Create a token and print it: it is shown this once.")

    @Argument(help: "Who uses it (daily-agent, shop-ci).")
    var name: String

    @Option(help: "agent for the tools, ci for the release step.")
    var scope: TokenScope = .agent

    func run() async throws {
      let secret = try await admin { service throws(AdminRefusal) in
        try await service.createToken(
          name: TokenName(rawValue: name), scope: scope, now: now())
      }
      print(
        "token \(name) (\(scope.rawValue)): \(secret)\nIt is shown this once: vigil keeps only its hash."
      )
    }
  }

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "list",
      abstract: "List the tokens by name, never their secrets.")

    func run() async throws {
      for token in try await admin({ service throws(AdminRefusal) in try await service.tokens() }) {
        print(
          "\(token.name.rawValue)  \(token.scope.rawValue)  created \(iso8601(token.createdAt))")
      }
    }
  }

  struct Revoke: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "revoke",
      abstract: "Revoke a token by its name.")

    @Argument(help: "The token's name.")
    var name: String

    func run() async throws {
      try await admin { service throws(AdminRefusal) in
        try await service.revokeToken(name: TokenName(rawValue: name))
      }
      print("revoked \(name)")
    }
  }
}

struct ToolCalls: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "tool-calls",
    abstract:
      "Print each tool's calls and their answers' bytes over the last \(keptDays) days, a tool no agent called among "
      + "them."
  )

  func run() async throws {
    let counts = try await admin { service throws(AdminRefusal) in
      try await service.toolCalls(days: keptDays, now: now())
    }
    for tool in tools.map(\.name.rawValue).sorted() {
      let calls = counts.filter { $0.tool == tool }
      func words(_ calls: Int, _ bytes: Int) -> String {
        "\(calls) call\(calls == 1 ? "" : "s"), \(bytes) bytes"
      }
      let byToken = calls.map { "\($0.token) \(words($0.calls, $0.bytes))" }
      print(
        "\(tool)  \(words(calls.reduce(0) { $0 + $1.calls }, calls.reduce(0) { $0 + $1.bytes }))"
          + (byToken.isEmpty ? "" : "  (\(byToken.joined(separator: "; ")))"))
    }
  }
}

func iso8601(_ time: Timestamp) -> String {
  Date(timeIntervalSince1970: Double(time.rawValue) / 1_000_000).formatted(.iso8601)
}
