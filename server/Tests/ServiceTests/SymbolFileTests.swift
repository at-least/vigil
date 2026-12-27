import Blobs
import Budget
import Domain
import Foundation
import Symbolicate
import Testing
import VigilHarness

@testable import Service
@testable import Store

private let shop = ProjectID(rawValue: 1)
private let now = Timestamp(rawValue: 1_765_400_000_000_000)

/// The universal dSYM of the fixtures, and each slice of it as a file by itself.
private func universalFile() throws -> (whole: Data, slices: [Data]) {
  let testdata = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appending(path: "testdata")
  let whole = try Data(contentsOf: testdata.appending(path: "debuginfo/names.dSYM"))
  func number(at place: Int) -> Int {
    whole[place..<place + 4].reduce(0) { $0 << 8 | Int($1) }
  }
  // fat_header, its magic and count, then a fat_arch each: cputype, cpusubtype, offset, size, align, all big-endian
  let slices = (0..<number(at: 4)).map { index in
    let arch = 8 + 20 * index
    let offset = number(at: arch + 8)
    return Data(whole[offset..<offset + number(at: arch + 12)])
  }
  return (whole, slices)
}

/// What each id's row names, read.
private func read(_ ids: [DebugID], in service: Service) async throws -> [Data] {
  let files = try await service.store.read { tx in try tx.symbolFiles(project: shop, ids: ids) }
  return try files.map { try service.blobs.read(BlobKey(rawValue: $0.blobKey)) }
}

/// A universal file is one on the disk, read by each of its ids. It stays while one of them names it, whatever the others were
/// uploaded anew as, and goes with the last.
@Test func aUniversalFileStandsOnceAndGoesWithItsLastId() async throws {
  try await withService { service, _, _ in
    let (whole, slices) = try universalFile()
    let ids = try await store(whole, in: service)
    #expect(ids.count == 2)
    #expect(try symbolFiles(service).count == 1)
    #expect(try await read(ids, in: service) == [whole, whole])

    #expect(try await store(slices[0], in: service) == [ids[0]])
    #expect(try symbolFiles(service).count == 2)
    #expect(try await read(ids, in: service) == [slices[0], whole])

    #expect(try await store(slices[1], in: service) == [ids[1]])
    #expect(try symbolFiles(service).count == 2)
    #expect(try await read(ids, in: service) == slices)

    #expect(try await store(whole, in: service) == ids)
    #expect(try symbolFiles(service).count == 1)
    #expect(try await read(ids, in: service) == [whole, whole])
  }
}

/// A kill between an upload's transaction and its deletion of the file it replaced leaves that file, as one before the
/// transaction leaves the upload's own: a start deletes both, and none that a row names.
@Test func aStartDeletesTheFilesThatNoRowNames() async throws {
  try await withService { service, _, _ in
    try await store(mapping("0a"), in: service)
    let named = try symbolFiles(service)
    try service.blobs.newSymbolFile(of: shop).append(mapping("0a"))
    try service.blobs.newSymbolFile(of: ProjectID(rawValue: 7)).append(mapping("0b"))
    #expect(try symbolFiles(service).count == 3)
    #expect(try await deleteInterruptedUploads(service) == 2)
    #expect(try symbolFiles(service) == named)
    #expect(try await deleteInterruptedUploads(service) == 0)
  }
}

/// The deletion of a start that goes past no file and no folder.
private func deleteInterruptedUploads(_ service: Service) async throws -> Int {
  try await service.deleteInterruptedUploads(
    left: { Issue.record("a file could not be deleted: \($0)") },
    unread: { Issue.record("a folder could not be read: \($0)") })
}

/// The file is held whole while its ids are read, so it and what the reading makes of it hold `maxBytes` together: one that
/// leaves the reading no room is refused, and nothing of it is kept.
@Test func anUploadAndWhatIsMadeOfItHoldOneBound() async throws {
  try await withService { service, _, _ in
    #expect(service.uploadBytes == maxBytes)
    let whole = try universalFile().whole
    let small = Service(store: service.store, blobs: service.blobs, uploadBytes: whole.count)
    await #expect(throws: UploadRefusal.tooLarge(bytes: whole.count, sharing: whole.count)) {
      try await store(whole, in: small)
    }
    #expect(try symbolFiles(service).isEmpty)
    #expect(try await store(whole, in: service).count == 2)
  }
}

/// A mapping cut in the midst of a line is refused as every other file is: neither a file nor a row of it stands, and what was
/// uploaded for its id before does.
@Test func aRefusedMappingLeavesTheOneUploadedBefore() async throws {
  try await withService { service, _, _ in
    let whole = mapping("0a", "a.b -> c:\n    void m() -> a\n")
    let ids = try await store(whole, in: service)
    let files = try symbolFiles(service)
    await #expect(throws: UploadRefusal.self) {
      try await store(Data(whole.dropLast(3)), in: service)
    }
    #expect(try symbolFiles(service) == files)
    #expect(try await read(ids, in: service) == [whole])
  }
}

/// A file that the disk holds no longer, as a backup may lack one, is no reason to refuse the upload that brings it back.
@Test func anUploadReplacesAFileThatIsGone() async throws {
  try await withService { service, _, _ in
    let ids = try await store(mapping("0a", "# first"), in: service)
    _ = try service.blobs.deleteSymbolFiles(of: shop)
    let stored = try await service.storeSymbolFile(
      project: shop, now: now, receiving: { append in try append(mapping("0a", "# second")) })
    #expect(stored.replacedLeft == [])
    #expect(try await read(ids, in: service) == [mapping("0a", "# second")])
  }
}

/// An upload is stored once its rows are, so the replaced files that cannot be deleted are told of beside its ids, each: the
/// next start tries them again.
@Test func theReplacedFilesThatStayAreToldOfAndTheUploadIsStored() async throws {
  try await withService { service, _, _ in
    let (whole, slices) = try universalFile()
    for slice in slices { try await store(slice, in: service) }
    let old = try symbolFiles(service)
    #expect(old.count == 2)
    // a folder in the place of each, whose own folder gives nothing up
    let held = old.map { service.blobs.root.appending(path: "\($0)/held") }
    for folder in held {
      try FileManager.default.removeItem(at: folder.deletingLastPathComponent())
      try FileManager.default.createDirectory(
        at: folder.appending(path: "in"), withIntermediateDirectories: true)
      try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
    }
    defer {
      for folder in held {
        try? FileManager.default.setAttributes(
          [.posixPermissions: 0o755], ofItemAtPath: folder.path)
      }
    }
    let stored = try await service.storeSymbolFile(
      project: shop, now: now, receiving: { append in try append(whole) })
    #expect(stored.replacedLeft.map(\.file).sorted() == old.sorted())
    #expect(try await read(stored.ids, in: service) == [whole, whole])
  }
}

/// A mapping is stored with its long runs of marks cut, whole in the parts it came in.
@Test func aMappingIsStoredWithItsLongRunsOfMarksCut() async throws {
  try await withService { service, _, _ in
    let (kept, sent) = (30, 1_000)
    func body(_ marks: Int) -> Data {
      mapping("0a", "a" + String(repeating: "\u{301}", count: marks) + " -> b:\n")
    }
    let ids = try await service.storeSymbolFile(
      project: shop, now: now,
      receiving: { append in for byte in body(sent) { try append(Data([byte])) } }
    ).ids
    #expect(try await read(ids, in: service) == [body(kept)])
  }
}

/// A symbol file whose row could not be written replaces nothing and leaves nothing.
@Test func anUploadThatFailsKeepsTheFileItWouldHaveReplaced() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    let lever = folder.appending(path: "database-fails")
    try await Store.make(at: path)
    let blobs = Blobs(root: folder.appending(path: "blobs"))
    let service = Service(
      store: try await Store(path: path, failingWhileFileAt: lever.path), blobs: blobs)
    do {
      _ = try await service.store.write { tx in try tx.insertProject(slug: "shop") }
      try await store(mapping("abc", "# first"), in: service)
      let stored = try symbolFiles(service)
      #expect(stored.count == 1)
      try Data("writes".utf8).write(to: lever)
      await #expect(throws: StoreError.self) {
        try await store(mapping("abc", "# second"), in: service)
      }
      #expect(try symbolFiles(service) == stored)
      #expect(try blobs.read(BlobKey(rawValue: stored[0])) == mapping("abc", "# first"))
    } catch {
      await service.store.closeGivingUpLostFiles()
      throw error
    }
    try await service.close()
  }
}
