import Domain
import Setup
import Testing

let dsym = DebugID(kind: .machO, id: "3aa44474-dc71-3f3c-aded-94c8db9fbbbb")
let library = DebugID(kind: .elf, id: "ebd9")

func facts(
  service: String = "ios", live: Bool, registered: Bool, replaced: Bool = false,
  ids: [DebugID] = [], uploaded: [DebugID] = []
) -> ReleaseFacts {
  ReleaseFacts(
    service: service, version: "1.4.0", build: "212", isLive: live, isRegistered: registered,
    isReplaced: replaced,
    debugIDs: ids.map { NamedDebugID($0, binary: $0.kind == .elf ? "libvendor.so" : nil) },
    uploaded: uploaded)
}

@Test func aLiveReleaseWithoutRegistrationAndAnIdWithoutFileAreGaps() {
  #expect(
    gaps(
      [facts(live: true, registered: false, ids: [dsym, library], uploaded: [library])],
      symbolless: []) == [
        .notRegistered(service: "ios", version: "1.4.0", build: "212"),
        .noSymbolFile(service: "ios", version: "1.4.0", build: "212", dsym, binary: nil),
      ])
}

@Test func aReleaseFewInstallsRanNeedsNoRegistrationButItsFiles() {
  #expect(
    gaps([facts(live: false, registered: false, ids: [dsym], uploaded: [])], symbolless: [])
      == [
        .noSymbolFile(service: "ios", version: "1.4.0", build: "212", dsym, binary: nil)
      ])
  #expect(
    gaps([facts(live: true, registered: true, ids: [dsym], uploaded: [dsym])], symbolless: [])
      .isEmpty)
}

/// Registered now, an app's old release would be the service's newest deploy; a server's is a deploy already, whose range
/// its registration fills whenever it comes.
@Test func anAppsReleaseALaterDeployReplacedNeedsNoRegistration() {
  func needsIt(_ service: String, replaced: Bool) -> Bool {
    gaps(
      [facts(service: service, live: true, registered: false, replaced: replaced)], symbolless: [])
      == [.notRegistered(service: service, version: "1.4.0", build: "212")]
  }
  #expect(needsIt("ios", replaced: false))
  #expect(!needsIt("ios", replaced: true))
  #expect(needsIt("shop-api", replaced: true))
}

@Test func aGapOfABinaryThatCanBeDeclaredSaysBothWaysOut() {
  let release = facts(live: false, registered: false, ids: [library, dsym], uploaded: [])
  let found = gaps([release], symbolless: [])
  #expect(
    found == [
      .noSymbolFile(
        service: "ios", version: "1.4.0", build: "212", library, binary: "libvendor.so"),
      .noSymbolFile(service: "ios", version: "1.4.0", build: "212", dsym, binary: nil),
    ])
  let step = found[0].step(project: "shop")
  #expect(step.contains("/api/v1/symbols?project=shop"))
  #expect(
    step.contains(
      "vigil-admin binary declare shop libvendor.so --reason <why it has no symbol file>"))
  // an id no frame named a binary for has only the upload
  #expect(!found[1].step(project: "shop").contains("binary declare"))
  let mapping = Gap.noSymbolFile(
    service: "ios", version: "1", build: "1", DebugID(kind: .r8Mapping, id: "ab"), binary: "x")
  #expect(!mapping.step(project: "shop").contains("binary declare"))
  // a name a client crafted writes no command
  let crafted = Gap.noSymbolFile(
    service: "ios", version: "1", build: "1", library, binary: "x;`curl`")
  #expect(!crafted.step(project: "shop").contains("binary declare"))
}

@Test func aDeclaredSymbollessBinaryIsNoGap() {
  let release = facts(live: false, registered: false, ids: [library, dsym], uploaded: [])
  #expect(
    gaps([release], symbolless: ["libvendor.so"]) == [
      .noSymbolFile(service: "ios", version: "1.4.0", build: "212", dsym, binary: nil)
    ])
}

/// A server's release is its version alone: a registration of it with a build is refused.
@Test func aServersRegistrationStepNamesNoBuild() {
  func step(_ service: String) -> String {
    Gap.notRegistered(service: service, version: "1", build: "").step(project: "shop")
  }
  #expect(step("shop-api").contains("&service=shop-api&version=<version> with a ci token"))
  #expect(step("ios").contains("&service=ios&version=<version>&build=<build> with a ci token"))
}
