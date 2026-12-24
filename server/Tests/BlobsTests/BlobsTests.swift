import Dispatch
import Domain
import Foundation
import Synchronization
import Testing
import VigilHarness

@testable import Blobs

extension Blobs {
  /// Places a body under its key, over the one that stands there, as an upload does.
  fileprivate func write(_ bytes: some DataProtocol, to key: BlobKey) throws {
    let body = try writeBeside(key, bytes)
    do {
      try body.place()
    } catch {
      body.discard()
      throw error
    }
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

@Test func aBodyIsReadAsWrittenAndLeavesNoTemporaryFile() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let key = BlobKey(rawValue: "reports/1/2026/12/10/21/b1")
    try blobs.write(Data("first".utf8), to: key)
    try blobs.write(Data("second, longer".utf8), to: key)
    #expect(try blobs.read(key) == Data("second, longer".utf8))
    #expect(try blobs.readBytes(key) == Array("second, longer".utf8))
    #expect(try blobs.size(of: key) == 14)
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
    try blobs.write(body, to: key)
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
    try blobs.deleteDays(before: monday.day) { deleted += 1 }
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

@Test func aWriteThatFailsLeavesNoTemporaryFile() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    let key = BlobKey(rawValue: "symbols/1/elf/abc")
    // a folder with a file in it stands where the body goes, so the rename over it fails
    try blobs.write(Data(), to: BlobKey(rawValue: "symbols/1/elf/abc/inside"))
    let failed = #expect(throws: RenameFailed.self) {
      try blobs.write(Data("a symbol file".utf8), to: key)
    }
    // the path, what was tried and the system's words, by either way an error is written
    let said = "beside \(blobs.url(of: key).path) could not be renamed to it: "
    #expect(
      failed.map(String.init(describing:))?.contains(said + errorWords(failed?.errno ?? 0)) == true)
    #expect(failed?.localizedDescription == failed?.description)
    let folder = blobs.url(of: key).deletingLastPathComponent().path
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["abc"])
  }
}

@Test func theTemporaryFilesAKilledUploadLeftAreDeleted() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    try blobs.write(Data(), to: BlobKey(rawValue: "symbols/1/elf/abc"))
    try blobs.write(Data(), to: BlobKey(rawValue: "symbols/1/elf/.abc.6F1C"))
    try blobs.write(Data(), to: BlobKey(rawValue: "symbols/2/r8Mapping/.abcd1234.77AA"))
    try blobs.write(Data(), to: BlobKey(rawValue: "reports/1/2026/12/10/21/.b1.6F1C"))
    #expect(try blobs.deleteInterruptedSymbolFileWrites() == 2)
    #expect(blobs.exists(BlobKey(rawValue: "symbols/1/elf/abc")))
    #expect(!blobs.exists(BlobKey(rawValue: "symbols/1/elf/.abc.6F1C")))
    #expect(!blobs.exists(BlobKey(rawValue: "symbols/2/r8Mapping/.abcd1234.77AA")))
    // a dated body's goes with its day
    #expect(blobs.exists(BlobKey(rawValue: "reports/1/2026/12/10/21/.b1.6F1C")))
    #expect(try Blobs(root: root.appending(path: "none")).deleteInterruptedSymbolFileWrites() == 0)
  }
}

@Test func theSweepLeavesNoEmptyMonthOrYear() async throws {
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
    try blobs.deleteDays(before: 20_059) { deleted += 1 }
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
    try blobs.deleteDays(before: 20_059) {}
    #expect(
      try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted() == [
        "2024", "2024/12", "2025",
      ])
  }
}

/// A body may be on its way into a month and a year that are not over, so a sweep that empties one leaves its folder: to look
/// whether it is empty and then to remove it would take a body that was placed between the two.
@Test func theSweepLeavesTheFoldersOfAMonthAndAYearThatAreNotOver() async throws {
  try await withFolder { root in
    let blobs = Blobs(root: root)
    // 2024-12-01, the one body, whose day goes
    let body = Timestamp(rawValue: 20_058 * 86_400_000_000)
    try blobs.write(
      Data(), to: .dated(.reports, project: ProjectID(rawValue: 1), at: body, name: "only"))
    var deleted = 0
    try blobs.deleteDays(before: 20_059) { deleted += 1 }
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
