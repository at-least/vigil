import Dispatch
import Domain
import Foundation
import Synchronization
import Testing
import VigilHarness

@testable import Blobs

extension Blobs {
  /// Writes one body, and waits for it here.
  fileprivate func write(_ bytes: Data, to key: BlobKey) throws {
    try writeOnThisThread(unnamed: [(key: key, bytes: bytes)])
  }
}

@Test func aDatedKeyNamesItsHourInUTC() {
  // 2026-12-10T21:59:00.123456Z
  let at = Timestamp(rawValue: 1_796_939_940_123_456)
  let key = BlobKey.dated(.reports, project: ProjectID(rawValue: 7), at: at, name: "b1")
  #expect(key.rawValue == "reports/7/2026/12/10/21/b1")
  let leapDay = BlobKey.dated(
    .reports, project: ProjectID(rawValue: 1), at: Timestamp(rawValue: 951_782_400_000_000),
    name: "r")
  #expect(leapDay.rawValue == "reports/1/2000/02/29/00/r")
}

@Test func theCivilDateOfEachDayMatchesFoundations() throws {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = .gmt
  for day in stride(from: Int64(-800), to: 40_000, by: 37) {
    let date = Date(timeIntervalSince1970: Double(day * 86_400))
    let want = calendar.dateComponents([.year, .month, .day], from: date)
    let got = civilDate(daysSinceEpoch: day)
    #expect(
      [got.year, got.month, got.day] == [want.year, want.month, want.day].map { Int64($0 ?? -1) })
  }
}

@Test func aBodyIsReadAsWrittenAndStandsAlone() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let key = BlobKey(rawValue: "reports/1/2026/12/10/21/b1")
    try blobs.write(Data("a body".utf8), to: key)
    #expect(try blobs.read(key) == Data("a body".utf8))
    #expect(try blobs.readBytes(key) == Array("a body".utf8))
    #expect(try blobs.size(of: key) == 6)
    let folder = blobs.url(of: key).deletingLastPathComponent().path
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["b1"])
  }
}

/// Whoever has an app may send batches without end, each of whose flushes takes milliseconds: they stand before one another
/// alone, and before no server's, whose SDK gives a request up.
@Test func aServersBodiesWaitForNoApps() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    func body(_ name: String) -> [(key: BlobKey, bytes: Data)] {
      [(key: BlobKey(rawValue: "reports/1/2026/12/10/21/\(name)"), bytes: Data("b".utf8))]
    }
    let isAppsHeld = DispatchSemaphore(value: 0)
    blobs.writing(by: .app).async { isAppsHeld.wait() }
    let app = Task { try await blobs.write(unnamed: body("app"), by: .app) }
    let server = Task { try await blobs.write(unnamed: body("server"), by: .server) }
    let isWritten = try await becomesTrue { blobs.exists(body("server")[0].key) }
    let isAppsWritten = blobs.exists(body("app")[0].key)
    isAppsHeld.signal()
    _ = await (app.result, server.result)
    #expect(isWritten)
    #expect(!isAppsWritten)
    #expect(blobs.exists(body("app")[0].key))
  }
}

/// A batch's bodies stand in the folder of their hour: it is flushed once, after the last of them, and not once for each.
@Test func theBodiesOfABatchFlushTheirFolderOnce() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let bodies = (0..<40).map {
      (key: BlobKey(rawValue: "reports/1/2026/12/10/21/b\($0)"), bytes: Data("body \($0)".utf8))
    }
    let first = (key: BlobKey(rawValue: "reports/1/2026/12/10/21/first"), bytes: Data())
    // the folders on the way are made, and flushed, with the first
    try blobs.writeOnThisThread(unnamed: [first])
    let flushed = Mutex<[(folder: String, files: Int)]>([])
    try $folderFlushed.withValue({ folder in
      let files = (try? FileManager.default.contentsOfDirectory(atPath: folder).count) ?? -1
      flushed.withLock { $0.append((folder, files)) }
    }) {
      try blobs.writeOnThisThread(unnamed: bodies)
    }
    let seen = flushed.withLock { $0 }
    #expect(seen.map(\.files) == [41])
    #expect(seen.first?.folder.hasSuffix("reports/1/2026/12/10/21") == true)
    for body in bodies {
      #expect(try blobs.read(body.key) == body.bytes)
    }
  }
}

/// The folders that are flushed while `work` runs, in order, each by its path under `root`.
private func flushed(under root: URL, by work: () throws -> Void) throws -> [String] {
  let flushed = Mutex<[String]>([])
  let isFlushed = { @Sendable (folder: String) in flushed.withLock { $0.append(folder) } }
  try $folderFlushed.withValue(isFlushed) { try work() }
  return flushed.withLock { $0 }.map { String($0.dropFirst(root.path.count)) }
}

/// A name lasts once the folder that holds it is flushed: the first body of an hour flushes the one that holds each folder that it
/// makes on the way, and then its own.
@Test func theFirstBodyOfAnHourFlushesTheFolderOfEachThatItMakes() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let first = try flushed(under: root) {
      try blobs.write(Data(), to: BlobKey(rawValue: "reports/1/2026/12/10/21/b1"))
    }
    #expect(
      first == [
        "", "/reports", "/reports/1", "/reports/1/2026", "/reports/1/2026/12",
        "/reports/1/2026/12/10", "/reports/1/2026/12/10/21",
      ])
    let nextHours = try flushed(under: root) {
      try blobs.write(Data(), to: BlobKey(rawValue: "reports/1/2026/12/10/22/b2"))
    }
    #expect(nextHours == ["/reports/1/2026/12/10", "/reports/1/2026/12/10/22"])
  }
}

/// The same of a project's first symbol file, whose own folder is flushed as its name is.
@Test func aProjectsFirstSymbolFileFlushesTheFolderOfEachThatItMakes() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let places = try flushed(under: root) {
      try blobs.newSymbolFile(of: ProjectID(rawValue: 1)).flushName()
    }
    #expect(places == ["", "/symbols", "/symbols/1"])
  }
}

/// A `.` or a `..` after a folder that is not there is a place of its own on the way: the root is made as the system reads its
/// path, and each folder made is flushed into the one that holds it.
@Test(arguments: [
  ("missing/../blobs", ["", "/missing/.."]), ("missing/.", [""]),
  ("missing/./blobs", ["", "/missing/."]), ("one/two/../../blobs", ["", "/one", "/one/two/../.."]),
])
func aRootWhosePathHoldsDotsAfterAMissingFolderIsMade(path: String, flushedFolders: [String])
  async throws
{
  try await withFolder { root in
    let blobs = Blobs(root: URL(filePath: "\(root.path)/\(path)"))
    let atFirst = try flushed(under: root) { try blobs.makeRoot() }
    #expect(atFirst == flushedFolders)
    try blobs.checkWritable()
    let onceThere = try flushed(under: root) { try blobs.makeRoot() }
    #expect(onceThere == [])
  }
}

/// A body that cannot be written takes those of its batch with it: a full disk would else fill further with each time that
/// the batch is sent again.
@Test func aBatchsBodiesThatCannotAllBeWrittenLeaveNoFile() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let folder = "reports/1/2026/12/10/21"
    // a folder stands where the third goes
    try FileManager.default.createDirectory(
      at: root.appending(path: "\(folder)/b2"), withIntermediateDirectories: true)
    let bodies = (0..<4).map {
      (key: BlobKey(rawValue: "\(folder)/b\($0)"), bytes: Data("body".utf8))
    }
    await #expect(throws: CocoaError.self) { try await blobs.write(unnamed: bodies, by: .app) }
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: root.appending(path: folder).path) == [])
  }
}

/// Longer than a part it is read by, and no whole number of them.
@Test func aLongBodyIsReadWholeInItsParts() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let key = BlobKey(rawValue: "symbols/1/elf/long")
    let body = (0..<(5 << 19 + 7)).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }
    try blobs.write(Data(body), to: key)
    #expect(try blobs.readBytes(key) == body)
  }
}

@Test func aMissingBodyThrows() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let key = BlobKey(rawValue: "reports/none")
    func thrown(_ read: () throws -> Void) -> CocoaError.Code? {
      #expect(throws: CocoaError.self) { try read() }?.code
    }
    let ofReads = [
      thrown { _ = try blobs.read(key) }, thrown { _ = try blobs.readBytes(key) },
      thrown { _ = try blobs.size(of: key) },
    ]
    #expect(ofReads == Array(repeating: .fileReadNoSuchFile, count: 3))
  }
}

@Test func eachDateIsTheDayItsCivilDateNames() {
  for day in stride(from: Int64(-800), to: 40_000, by: 37) {
    let date = civilDate(daysSinceEpoch: day)
    #expect(daysSinceEpoch(year: date.year, month: date.month, day: date.day) == day)
  }
}

@Test func theDaysBeforeOneAreDeletedWithEveryBodyInThem() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let day: Int64 = 86_400_000_000
    let monday = Timestamp(rawValue: 20_000 * day + 5)
    for (at, name) in [(monday.rawValue - day, "old"), (monday.rawValue, "kept")] {
      try blobs.write(
        Data(name.utf8),
        to: .dated(
          .reports, project: ProjectID(rawValue: 1), at: Timestamp(rawValue: at), name: name)
      )
    }
    try blobs.write(Data(), to: BlobKey(rawValue: "reports/1/notes/x"))
    try blobs.write(Data(), to: BlobKey(rawValue: "symbols/1/elf/abc"))
    var deleted = 0
    try blobs.deleteDays(before: monday.day, askingBeforeEach: {}) { deleted += 1 }
    #expect(deleted == 1)
    #expect(
      !blobs.exists(
        .dated(
          .reports, project: ProjectID(rawValue: 1), at: Timestamp(rawValue: monday.rawValue - day),
          name: "old")))
    #expect(
      blobs.exists(.dated(.reports, project: ProjectID(rawValue: 1), at: monday, name: "kept")))
    #expect(blobs.exists(BlobKey(rawValue: "reports/1/notes/x")))
    #expect(blobs.exists(BlobKey(rawValue: "symbols/1/elf/abc")))
  }
}

/// What asks is asked before each file, the first one too, so what it throws leaves that file and all that would come after it, and
/// before each folder, so that one emptied by then stays as well.
@Test(arguments: [0, 1, 3, 4])
func noBodyGoesOnceWhatIsAskedBeforeEachThrows(_ asked: Int) async throws {
  struct NoMore: Error {}
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let day: Int64 = 86_400_000_000
    // three in one hour of the first day, and one of the day after
    let keys = [(0, "a"), (0, "b"), (0, "c"), (1, "d")].map { days, name in
      BlobKey.dated(
        .reports, project: ProjectID(rawValue: 1),
        at: Timestamp(rawValue: (20_000 + days) * day), name: name)
    }
    for key in keys { try blobs.write(Data(), to: key) }
    var answers = 0
    var deleted = 0
    #expect(throws: NoMore.self) {
      try blobs.deleteDays(
        before: 20_059,
        askingBeforeEach: {
          guard answers < asked else { throw NoMore() }
          answers += 1
        }, deleted: { deleted += 1 })
    }
    let left = keys.filter(blobs.exists).map { String($0.rawValue.suffix(1)) }
    // the fourth is asked of the hour's folder
    #expect(left == Array(["a", "b", "c", "d"].dropFirst(min(asked, 3))))
    #expect(deleted == 0)
    let hour = root.appending(path: "reports/1/2024/10/04/00").path
    #expect(FileManager.default.fileExists(atPath: hour) == (asked < 4))
  }
}

@Test func theSymbolFilesThatNoRowNamesAreDeletedAndNoOther() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let (named, unnamed) = (
      try blobs.newSymbolFile(of: ProjectID(rawValue: 1)).key,
      try blobs.newSymbolFile(of: ProjectID(rawValue: 2)).key
    )
    let report = BlobKey(rawValue: "reports/1/2026/12/10/21/b1")
    try blobs.write(Data(), to: report)
    // no folder of a project, so none of vigil's: it is neither deleted nor told of
    let stray = BlobKey(rawValue: "symbols/notes.txt")
    try blobs.write(Data(), to: stray)
    let said = try deleteSymbolFiles(blobs) { $0 == named }
    #expect(said == ["1"])
    #expect(blobs.exists(named))
    #expect(!blobs.exists(unnamed))
    #expect(blobs.exists(stray))
    // a dated body goes with its day
    #expect(blobs.exists(report))
    let ofNoFolder = Blobs(root: root.appending(path: "none"))
    let saidOfNoFolder = try deleteSymbolFiles(ofNoFolder) { _ in false }
    #expect(saidOfNoFolder == ["0"])
  }
}

/// What `Blobs.deleteSymbolFiles` answers, then what it says of each file and each folder that it went past.
private func deleteSymbolFiles(_ blobs: Blobs, unless isNamed: (BlobKey) throws -> Bool) throws
  -> [String]
{
  var past: [String] = []
  let deleted = try blobs.deleteSymbolFiles(
    unless: isNamed, left: { file, _ in past.append("left \(file.rawValue)") },
    unread: { folder, _ in past.append("unread \(folder.rawValue)") })
  return ["\(deleted)"] + past
}

/// A file that cannot be deleted and a folder that cannot be read keep none of the others.
@Test func aSymbolFileThatCannotBeDeletedIsToldOfAndTheRestAreDeleted() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let files = try (1...4).map {
      try blobs.newSymbolFile(of: ProjectID(rawValue: Int64($0))).key.rawValue
    }
    let modes = [1: 0o555, 3: 0o300]
    func set(_ mode: Int, _ project: Int) throws {
      try FileManager.default.setAttributes(
        [.posixPermissions: mode],
        ofItemAtPath: root.appending(path: "symbols/\(project)").path)
    }
    for (project, mode) in modes { try set(mode, project) }
    defer { for project in modes.keys { try? set(0o755, project) } }
    let said = try deleteSymbolFiles(blobs) { _ in false }
    #expect(said == ["2", "left \(files[0])", "unread symbols/3"])
  }
}

/// A `project delete` beside the start may take a file between the look at its folder and its deletion.
@Test func aSymbolFileThatIsGoneByThenCountsAsDeleted() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let project = ProjectID(rawValue: 1)
    _ = try blobs.newSymbolFile(of: project)
    let said = try deleteSymbolFiles(blobs) { _ in
      _ = try blobs.deleteSymbolFiles(of: project)
      return false
    }
    #expect(said == ["1"])
  }
}

/// A project's deletion goes through a folder whose files their uploads discard at that time, and through one whose bodies the
/// worker deletes or that go with their day in the daily sweep: so many that some go between the look at the folder and their own deletion.
@Test func aProjectsFilesAreDeletedBesideWhoDeletesTheSameFiles() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let project = ProjectID(rawValue: 1)
    let count = 2_000
    let uploads = try (0..<count).map { _ in try blobs.newSymbolFile(of: project) }
    let bodies = (0..<count).map {
      BlobKey.dated(.reports, project: project, at: Timestamp(rawValue: 0), name: "\($0)")
    }
    func writeBodies() throws {
      try blobs.write(Data(), to: bodies[0])
      // without the flushes of `write`, which take seconds of so many
      for body in bodies { try Data().write(to: blobs.url(of: body)) }
    }
    try writeBodies()
    try await withThrowingTaskGroup { group in
      group.addTask { for upload in uploads.reversed() { upload.discard() } }
      group.addTask { _ = try blobs.deleteSymbolFiles(of: project) }
      try await group.waitForAll()
      group.addTask { for body in bodies.reversed() { try blobs.delete(body) } }
      group.addTask { _ = try blobs.deleteDatedBodies(of: project) }
      try await group.waitForAll()
      try writeBodies()
      group.addTask { try blobs.deleteDays(before: 1, askingBeforeEach: {}, deleted: {}) }
      group.addTask { _ = try blobs.deleteDatedBodies(of: project) }
      try await group.waitForAll()
    }
    let left = try ["symbols", "reports"].flatMap {
      try FileManager.default.contentsOfDirectory(atPath: root.appending(path: $0).path)
    }
    #expect(left == [])
  }
}

/// What a link leads to may be another project's, and nobody knows whether a disk is mounted there: a project's folder that is
/// one deletes nothing, and so does a link in one, which a deletion comes to.
@Test func aProjectsFilesAreDeletedThroughNoLink() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let files = FileManager.default
    let (linked, holding) = (ProjectID(rawValue: 1), ProjectID(rawValue: 2))
    let elsewhere = BlobKey(rawValue: "elsewhere/kept")
    try blobs.write(Data(), to: elsewhere)
    let target = root.appending(path: "elsewhere")
    func thrown(by delete: () throws -> Void) -> FolderIsALink? {
      #expect(throws: FolderIsALink.self) { try delete() }
    }
    for folder in ["reports", "symbols"] {
      let ofHolding = root.appending(path: "\(folder)/2")
      try files.createDirectory(at: ofHolding, withIntermediateDirectories: true)
      try files.createSymbolicLink(
        at: ofHolding.appending(path: "link"), withDestinationURL: target)
      let link = root.appending(path: "\(folder)/1")
      try files.createSymbolicLink(at: link, withDestinationURL: target)
      let met = thrown { try blobs.checkForLinks(of: linked) }
      #expect(met == FolderIsALink(path: link.path, target: target.path))
      func delete(_ project: ProjectID) throws {
        _ =
          folder == "reports"
          ? try blobs.deleteDatedBodies(of: project) : try blobs.deleteSymbolFiles(of: project)
      }
      let paths = [linked, holding].map { project in thrown { try delete(project) }?.path }
      #expect(paths == [link.path, ofHolding.appending(path: "link").path])
      try files.removeItem(at: link)
    }
    #expect(blobs.exists(elsewhere))
    try blobs.checkForLinks(of: linked)
  }
}

/// An empty folder that stays ends nothing: what is beside it goes, and it is told with why in the system's words.
@Test func anEmptyFolderThatCannotBeDeletedIsToldAndTheRestGoes() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let files = FileManager.default
    let project = ProjectID(rawValue: 1)
    let days = [0, 400].map { Timestamp(rawValue: $0 * 86_400_000_000) }
    for day in days {
      try blobs.write(Data(), to: .dated(.reports, project: project, at: day, name: "body"))
    }
    let held = root.appending(path: "reports/1/1970").path
    try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: held)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: held) }
    let left = try blobs.deleteDatedBodies(of: project)
    #expect(left == [FolderNotDeleted(path: "\(held)/01", errno: EACCES)])
    #expect(left.map(\.why) == ["Permission denied (errno 13)"])
    // the daily sweep's deletion ends at one, by an error that says what to do
    let ending = #expect(throws: FolderNotDeleted.self) {
      try blobs.deleteDays(before: 365, askingBeforeEach: {}, deleted: {})
    }
    #expect(
      ending?.description
        == "the folder \(held)/01 is empty and could not be deleted (rmdir): Permission denied (errno 13). Give the user "
        + "vigil runs as the right to write in the folder that holds it, and look at the filesystem (dmesg has its errors)"
    )
    #expect(
      try files.contentsOfDirectory(atPath: root.appending(path: "reports/1").path) == ["1970"])
  }
}

/// Read back as it was written, longer than a part it is read by, and once replaced as it then is.
@Test func aNewSymbolFileHoldsWhatWasAppendedOrWhatReplacedIt() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let file = try blobs.newSymbolFile(of: ProjectID(rawValue: 1))
    let part = (0..<(1 << 20 + 7)).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }
    try file.append(part)
    try file.append(part)
    #expect(try file.bytes() == part + part)
    try file.replace(with: [1, 2, 3])
    #expect(try file.bytes() == [1, 2, 3])
    try file.flushBytes()
    try file.flushName()
    #expect(try blobs.readBytes(file.key) == [1, 2, 3])
    file.discard()
    #expect(!blobs.exists(file.key))
  }
}

@Test func theSweepLeavesNoEmptyMonthOrYearThatIsOver() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let day: Int64 = 86_400_000_000
    let project = ProjectID(rawValue: 1)
    // 2024-10-04: the last day of November 2024, and the first two of December, come 57, 58 and 59 days later
    let start = 20_000 * day
    for (offset, name) in [(-400, "last-year"), (57, "november"), (58, "december"), (59, "kept")] {
      try blobs.write(
        Data(),
        to: .dated(
          .reports, project: project, at: Timestamp(rawValue: start + Int64(offset) * day),
          name: name
        ))
    }
    var deleted = 0
    try blobs.deleteDays(before: 20_059, askingBeforeEach: {}) { deleted += 1 }
    #expect(deleted == 3)
    let folder = blobs.root.appending(path: "reports/1")
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["2024"])
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "2024").path) == [
        "12"
      ])
  }
}

/// A kill may come between the last day of a month and the month's folder, or between that and the year's: the next pass
/// takes what is empty of a month or a year that is over, and leaves one that is not, where a body may be about to go.
@Test func theSweepTakesTheEmptyMonthsAndYearsThatAKillLeft() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let folder = blobs.root.appending(path: "reports/1")
    for left in ["2022", "2023/11", "2024/11", "2024/12", "2025"] {
      try FileManager.default.createDirectory(
        at: folder.appending(path: left), withIntermediateDirectories: true)
    }
    // 2024-12-02
    try blobs.deleteDays(before: 20_059, askingBeforeEach: {}, deleted: {})
    #expect(
      try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted() == [
        "2024", "2024/12", "2025",
      ])
  }
}

/// A body may be on its way into a month and a year that are not over, so a sweep that empties one leaves its folder: a write
/// that found the folder there would have none to write in.
@Test func theSweepLeavesTheFoldersOfAMonthAndAYearThatAreNotOver() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    // 2024-12-01, the one body, whose day goes
    let body = Timestamp(rawValue: 20_058 * 86_400_000_000)
    try blobs.write(
      Data(), to: .dated(.reports, project: ProjectID(rawValue: 1), at: body, name: "only"))
    var deleted = 0
    try blobs.deleteDays(before: 20_059, askingBeforeEach: {}) { deleted += 1 }
    #expect(deleted == 1)
    let folder = blobs.root.appending(path: "reports/1")
    #expect(
      try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted() == [
        "2024", "2024/12",
      ])
  }
}

@Test func aTimeBeforeTheEpochIsDatedTheHourItFallsIn() {
  // 1969-12-31T23:59:59.999999Z, the day `Timestamp.day` names -1
  let key = BlobKey.dated(
    .reports, project: ProjectID(rawValue: 7), at: Timestamp(rawValue: -1), name: "b1")
  #expect(key.rawValue == "reports/7/1969/12/31/23/b1")
}

/// The journal has the error as its description says it: the path, the system's words and what is looked at.
@Test func aSymbolFileThatCannotBeMadeIsSaidByWords() async throws {
  try await withFolder { root in
    let project = ProjectID(rawValue: 1)
    let blobs = Blobs(root: root)
    let folder = blobs.url(of: BlobKey.folder(BlobKey.symbols, of: project)).path
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    func setMode(_ mode: Int) throws {
      try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder)
    }
    try setMode(0o555)
    let made = Result { try blobs.newSymbolFile(of: project) }
    try setMode(0o755)
    let error = try #require(throws: NotMade.self) { try made.get() }
    let words = String(describing: error)
    #expect(words.hasPrefix("the file \(folder)/"), "\(words)")
    #expect(words.contains("could not be made (open): Permission denied (errno 13)"), "\(words)")
    #expect(words.contains("df -h and df -i"), "\(words)")
    #expect(error.localizedDescription == words)
  }
}
