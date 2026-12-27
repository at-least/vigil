import AgentAnswers
import Domain
import Testing

@testable import Service
@testable import Store

private let day: Int64 = 86_400_000_000
private let now = Timestamp(rawValue: 20_000 * day + 1)
private let shop = ProjectID(rawValue: 1)

/// `count` ids of one binary that nobody uploaded.
private func madeUp(_ count: Int) -> [NamedDebugID] {
  (0..<count).map {
    NamedDebugID(
      DebugID(kind: .elf, id: String(1_000_000 + $0, radix: 16)), binary: "libmadeup.so")
  }
}

/// Whoever has the app can fill a release's ids, and a file that a true crash of it lacks is then in no list of what is missing.
/// Once the kept ids are answered none is missing, and `status` says still that one may be.
@Test func aFileThatAFullReleaseHasNoRoomForIsSaidToMaybeBeMissing() async throws {
  try await withService { service, _, _ in
    try await service.store.write { tx in
      let app = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.insertBatch(project: shop, service: app, batchID: "b", at: now)
      let release = try tx.ensureRelease(service: app, version: "1", build: "1", at: now)
      #expect(try tx.addDebugIDs(madeUp(maxDebugIDsPerRelease + 1), to: release) == 1)
    }
    func lines() async throws -> [StatusLine] {
      try await service.status(slug: nil, now: now).lines.filter {
        switch $0 {
        case .noSymbolFile, .tooManyDebugIDs: true
        default: false
        }
      }
    }
    let place = StatusPlace(project: "shop", service: "android")
    let full = StatusLine.tooManyDebugIDs(place, [ReleaseName(version: "1", build: "1")])
    #expect(
      try await lines() == [.noSymbolFile(place, missing: madeUp(maxMissingCounted + 1)), full])
    // the binary of every id that is kept
    try await service.store.write { tx in
      _ = try tx.declareSymbolless("libmadeup.so", project: shop, reason: "x", at: now)
    }
    #expect(try await lines() == [full])
  }
}

/// Anyone who has an app can name as many releases of it a day as it may have, which are read to an end: the files that a release
/// lacks that somebody registered are told all the same.
@Test func aDayOfMadeUpReleasesLeavesTheMissingFilesOfARegisteredOne() async throws {
  try await withService { service, _, _ in
    let file = NamedDebugID(DebugID(kind: .elf, id: "ebd996"), binary: "libshop.so")
    try await service.store.write { tx in
      let app = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.insertBatch(project: shop, service: app, batchID: "b", at: now)
      _ = try tx.declareSymbolless("libmadeup.so", project: shop, reason: "x", at: now)
      let release = try tx.register(
        service: app, version: "2.0", build: "9", commits: [], at: now.adding(-9 * day))
      _ = try tx.addDebugIDs([file], to: release)
      for version in 1...(maxReleasesRead + 5) {
        let release = try tx.ensureRelease(
          service: app, version: "0.\(version)", build: "1", at: now)
        _ = try tx.addDebugIDs(madeUp(1), to: release)
      }
    }
    let missing = try await service.status(slug: nil, now: now).lines.compactMap {
      if case .noSymbolFile(_, let missing) = $0 { missing } else { nil }
    }
    #expect(missing == [[file]])
  }
}
