public import Budget
import DebugInfo
public import Domain
public import Retrace

/// Why a symbol file is refused. The surface that answers it words it.
public enum UploadRefusal: Error, Equatable, Sendable {
  /// Neither Mach-O nor ELF, and no R8 mapping whose header names its `# pg_map_id`: nothing in an app would name it.
  case noMapID
  /// An R8 mapping that has its id and a line that no mapping has: cut, or put together by something else than the build.
  case brokenMapping(BrokenLine)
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
/// ELF file's GNU build id. A mapping's every line is looked at, as a report would read it, so that a broken one fails the
/// release step and not the crashes after it; of a native file only what names it is read.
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
    do throws(MappingError) {
      try look(atMapping: data, budget: &budget)
    } catch {
      switch error {
      case .broken(let line): throw .brokenMapping(line)
      case .tooMuchWork(let spent): throw .tooMuchWork(spent)
      }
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
