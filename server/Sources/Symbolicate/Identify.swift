public import Budget
import DebugInfo
public import Domain
import Retrace

/// Why a symbol file is refused: answered 400, in the release step's words.
public enum UploadRefusal: Error, Equatable, Sendable {
  /// Neither Mach-O nor ELF, and no R8 mapping whose header names its `# pg_map_id`: nothing in an app would name it.
  case noMapID
  case noUUID
  case noBuildID
  /// A stripped binary names no source file or line.
  case strippedMachO(uuid: String)
  case strippedELF(buildID: String)
  /// A Mach-O or ELF file that does not parse.
  case malformed(reason: String)
  /// Reading the file took more work than a file of its size needs.
  case tooMuchWork(TooMuchWork)
  /// The file, which is held while it is read, and what is made of it hold more than the `sharing` bytes they may: no
  /// more than a file of its size needs, so it may be the build's own.
  case tooLarge(bytes: Int, sharing: Int)

  /// What a file of `count` bytes is refused for where its reading passed a limit: the one its size gives it, or what it
  /// left of `sharing` itself.
  public init(_ spent: TooMuchWork, reading count: Int, sharing: Int) {
    self =
      spent.resource == .bytes && spent.limit < WorkBudget(reading: count).bytesLimit
      ? .tooLarge(bytes: count, sharing: sharing) : .tooMuchWork(spent)
  }
}

extension UploadRefusal: CustomStringConvertible {
  /// What the upload is answered: what was found, and what to do.
  public var description: String {
    switch self {
    case .noMapID:
      "the body is neither Mach-O nor ELF, and as an R8 mapping its header names no # pg_map_id, so "
        + "nothing in an app would name it: upload the mapping.txt R8 writes (ProGuard's has no id), a "
        + "dSYM's DWARF file or an unstripped ELF library"
    case .noUUID:
      "the Mach-O file has no LC_UUID: upload the DWARF file inside the build's dSYM"
    case .noBuildID:
      "the ELF file has no GNU build id: link it with --build-id, as the NDK does by default"
    case .strippedMachO(let uuid):
      "the Mach-O file \(uuid) holds no debug info: upload the DWARF file inside the build's dSYM, not "
        + "the binary"
    case .strippedELF(let buildID):
      "the ELF file \(buildID) is stripped, so it names no source line: upload the unstripped library "
        + "the NDK build leaves beside it"
    case .malformed(let reason):
      "the symbol file does not read: \(reason)"
    case .tooMuchWork(let spent):
      "the symbol file costs more to read than a symbol file of its size (\(spent)): it is corrupt or crafted; "
        + "upload the file the build wrote"
    case .tooLarge(let bytes, let sharing):
      "the symbol file is \(bytes) bytes, and takes with what is made of it more than the \(sharing) bytes the "
        + "server may hold: uploading it again changes nothing, and only a server whose maxBytes "
        + "(server/Sources/Budget/WorkBudget.swift) is raised takes it"
    }
  }
}

/// The ids an upload's body answers for. The body is held while it is read: it and what is made of it hold no more than
/// `sharing` bytes together, which the server's upload gives as `maxBytes` and a test sets small.
public func identify(_ body: [UInt8], sharing: Int) throws(UploadRefusal) -> [DebugID] {
  var budget = WorkBudget(readingHeld: body.count, sharing: sharing)
  do {
    return try identify(body, budget: &budget)
  } catch .tooMuchWork(let spent) {
    throw UploadRefusal(spent, reading: body.count, sharing: sharing)
  }
}

/// The ids a symbol file answers for, read from inside it: an R8 mapping's map id, each Mach-O slice's LC_UUID, an
/// ELF file's GNU build id.
private func identify(_ data: [UInt8], budget: inout WorkBudget) throws(UploadRefusal) -> [DebugID]
{
  let slices: [SymbolFileSlice]?
  do {
    slices = try SymbolFile.slices(of: data, budget: &budget)
  } catch {
    switch error {
    case .malformed(let reason): throw .malformed(reason: reason)
    case .noSlice: throw .malformed(reason: error.description)
    case .tooMuchWork(let spent): throw .tooMuchWork(spent)
    }
  }
  guard let slices else {
    let mapID: MapID?
    do throws(TooMuchWork) {
      mapID = try MapID(mapping: data, budget: &budget)
    } catch {
      throw .tooMuchWork(error)
    }
    guard let id = mapID else {
      throw .noMapID
    }
    return [DebugID(kind: .r8Mapping, id: id.rawValue)]
  }
  guard !slices.isEmpty else {
    throw .malformed(reason: "the universal Mach-O header names no slice")
  }
  return try slices.map { slice throws(UploadRefusal) in
    switch (slice.format, slice.debugID) {
    case (.machO, nil): throw .noUUID
    case (.elf, nil): throw .noBuildID
    case (.machO, let uuid?):
      guard slice.hasDebugInfo else { throw .strippedMachO(uuid: uuid) }
      return DebugID(kind: .machO, id: uuid)
    case (.elf, let buildID?):
      guard slice.hasDebugInfo else { throw .strippedELF(buildID: buildID) }
      return DebugID(kind: .elf, id: buildID)
    }
  }
}
