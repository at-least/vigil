import AgentAnswers
import Brief
import Domain
import Testing

@testable import Findings
@testable import Service
@testable import Store

private let day: Int64 = 86_400_000_000
private let now = Timestamp(rawValue: 20_000 * day + 1)
private let shop = ProjectID(rawValue: 1)

/// Whoever has the app can fill a release's ids: a file that a true crash of it lacked is then in no gap, and is missing
/// all the same. Once the kept ids are answered no gap is left, and `status`, the setup item and `findings` say still that
/// a file may be missing.
@Test func aFileThatAFullReleaseHasNoRoomForIsMissingStill() async throws {
  try await withService { service, _, _ in
    let framework = DebugID(kind: .elf, id: "c0ffee")
    try await service.store.write { tx in
      let app = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.insertBatch(project: shop, service: app, batchID: "b", at: now)
      let release = try tx.ensureRelease(service: app, version: "1", build: "1", at: now)
      let leftOut = try tx.addDebugIDs(
        (0...maxDebugIDsPerRelease).map {
          NamedDebugID(
            DebugID(kind: .elf, id: String(1_000_000 + $0, radix: 16)), binary: "libmadeup.so")
        }, to: release)
      #expect(leftOut == 1)
      _ = try tx.countUnsymbolicated(
        1, of: release, at: now, missing: [NamedDebugID(framework, binary: "libshop.so")], enough: 9
      )
    }
    let lines = try await service.status(slug: nil, now: now).lines
    let awaited = lines.compactMap {
      if case .unsymbolicated(_, let week) = $0 { week.awaited } else { nil }
    }
    #expect(awaited == [1])
    let full = lines.compactMap {
      if case .tooManyDebugIDs(_, let releases) = $0 { releases } else { nil }
    }
    #expect(full == [[ReleaseName(version: "1", build: "1")]])
    let setup = try await service.brief("setup-shop", now: now)
    let shown = setup.split(separator: "\n").count { $0.hasPrefix("- No symbol file: ") }
    #expect(
      setup.contains("\n- and at least \(maxGaps + 1 - shown) more, each shown here once "),
      "\(setup)")
    #expect(
      setup.contains(
        "\nEach release below holds 1000 debug ids, the most that vigil keeps of one: any other id that a call named of "
          + "it was left out, "), "\(setup)")
    // the binary of every id that is kept
    try await service.store.write { tx in
      _ = try tx.declareSymbolless("libmadeup.so", project: shop, reason: "x", at: now)
    }
    let standing = try await service.status(slug: nil, now: now).lines
    let awaitedStill = standing.compactMap {
      if case .unsymbolicated(_, let week) = $0 { week.awaited } else { nil }
    }
    #expect(awaitedStill == [1])
    let gaps = standing.count { if case .setupGap = $0 { true } else { false } }
    #expect(gaps == 0)
    let answered = try await service.brief("setup-shop", now: now)
    #expect(
      answered.hasSuffix(
        "\n## Next\n\nNo gap is known, but the releases above hold as many debug ids as vigil keeps, so a file may be "
          + "missing that is in no gap: `vigil status` names those that errors lacked. Upload the symbol files of each "
          + "release you made.\n"), "\(answered)")
    let work = try await service.workList(all: false, after: nil, limit: 10, now: now).text
    #expect(work.contains("\nsetup-shop shop 0"), "\(work)")
    #expect(!work.contains("no release step left a gap"), "\(work)")
  }
}

/// Anyone who has an app can make up as many releases of it a day as it may have, each with files that are missing: what
/// `status`, `findings` and the setup item's brief read of them has an end, and each says how many it did not read.
@Test func ofManyMadeUpReleasesTheNewestAreReadAndTheRestCounted() async throws {
  try await withService { service, _, _ in
    let library = DebugID(kind: .elf, id: "ebd996")
    try await service.store.write { tx in
      let app = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.insertBatch(project: shop, service: app, batchID: "b", at: now)
      for version in 1...(maxReleasesRead + 5) {
        let release = try tx.ensureRelease(service: app, version: "\(version)", build: "1", at: now)
        _ = try tx.addDebugIDs(
          (0..<maxGaps + 5).map {
            NamedDebugID(
              DebugID(kind: .elf, id: String(1_000_000 + $0, radix: 16)), binary: "libmadeup.so")
          }, to: release)
        if version == 1 {
          _ = try tx.countUnsymbolicated(
            1, of: release, at: now, missing: [NamedDebugID(library, binary: "libshop.so")],
            enough: 9)
        }
      }
      // all of this one's releases are read
      let other = try tx.ensureService(project: shop, name: "ios").id
      _ = try tx.insertBatch(project: shop, service: other, batchID: "b-2", at: now)
      let release = try tx.ensureRelease(service: other, version: "1", build: "1", at: now)
      _ = try tx.addDebugIDs([NamedDebugID(library, binary: "libshop.so")], to: release)
      _ = try tx.countUnsymbolicated(
        1, of: release, at: now, missing: [NamedDebugID(library, binary: "libshop.so")], enough: 9)
    }
    let status = try await service.status(slug: nil, now: now)
    #expect(status.releasesUnread == 5)
    let said = statusText(status, of: "shop").split(separator: "\n").filter {
      $0.hasPrefix("unsymbolicated ")
    }
    let ends = [
      "unsymbolicated shop android":
        ", as many as a brief holds, but for a release that was not read for gaps, whose files no call lists with their steps",
      "unsymbolicated shop ios": ", as many as a brief holds",
    ]
    #expect(said.count == 2)
    for (start, end) in ends {
      let isSaid = said.contains { $0.hasPrefix(start) && $0.hasSuffix(end) }
      #expect(isSaid, "\(said)")
    }
    let counted = status.lines.compactMap {
      if case .setupGap(_, let gaps, true) = $0 { gaps } else { nil }
    }
    #expect(
      counted == [maxReleasesRead * (maxGaps + 1) + 1],
      "a release's ids are read to one more than are shown")
    let unread = "then the newest: 5 others are not read"
    let work = try await service.workList(all: false, after: nil, limit: 10, now: now).text
    #expect(work.contains(unread), "\(work)")
    let brief = try await service.brief("setup-shop", now: now)
    #expect(brief.contains(unread), "\(brief)")
  }
}

/// A made-up release of a day needs no install, and a true one that nobody registered has some: so many made-up ones as are
/// read leave it in `status`.
@Test func aDayOfMadeUpReleasesLeavesALiveOneThatNobodyRegistered() async throws {
  try await withService { service, _, _ in
    try await service.store.write { tx in
      let app = try tx.ensureService(project: shop, name: "android").id
      _ = try tx.insertBatch(project: shop, service: app, batchID: "b", at: now)
      let made = now.adding(-9 * day)
      let release = try tx.ensureRelease(service: app, version: "2.0", build: "9", at: made)
      for install in 1...Int64(liveInstalls) {
        _ = try tx.addInstall(install, to: release, at: made)
      }
      for version in 1...(maxReleasesRead + 5) {
        _ = try tx.ensureRelease(service: app, version: "0.\(version)", build: "1", at: now)
      }
    }
    let unregistered = try await service.status(slug: nil, now: now).lines.flatMap {
      if case .unregistered(_, let releases) = $0 { releases.newest.rows } else { [ReleaseName]() }
    }
    #expect(unregistered == [ReleaseName(version: "2.0", build: "9")])
  }
}

/// A server deployed often has more releases in the kept days than are read, and one of which nothing came since the day
/// of its newest deploy is not counted among those not read: only one that still sends is.
@Test func aReplacedReleaseOfAServerIsNotCountedAmongThoseNotRead() async throws {
  try await withService { service, _, server in
    func deploy(_ version: Int, at time: Timestamp) async throws {
      try await service.store.write { tx in
        let release = try tx.ensureRelease(
          service: server, version: "c\(version)", build: "", at: time)
        _ = try tx.makeDeploy(of: release, at: time)
      }
    }
    let deploys = maxReleasesRead + 50
    for version in 1...deploys {
      try await deploy(version, at: now.adding(Int64(version - deploys) * day / 10))
    }
    #expect(try await service.status(slug: nil, now: now).releasesUnread == 0)
    try await service.store.write { tx in
      _ = try tx.ensureRelease(service: server, version: "c1", build: "", at: now)
    }
    #expect(try await service.status(slug: nil, now: now).releasesUnread == 1)
  }
}
