import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

@Test func anExitRecordCountsInTheReleaseItsProcessPlanted() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    var exit = javaCrash(pid: 1, message: "x")
    exit.releaseVersion = "1.3.0"
    exit.releaseBuild = "200"
    try await send(server, key: key, [exit])
    let group = try #require(try await groups(server, token: token).first?.id)
    let listed = try await reports(server, token: token, group: group)
    #expect(try listed.records("releases").values("release") == ["1.3.0 (200)"])
  }
}

@Test func aSystemFrameElsewhereLeavesAnIOSCrashInItsGroup() async throws {
  try await withServer { server in
    let key = try await createProject(server, "probe")
    let token = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "release-step", scope: "ci")
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "probe", fixture("ios/MXProbe.dwarf"))
        .status == 200)
    let payload = String(decoding: try fixture("ios/crash-diagnostic.json"), as: UTF8.self)
    // the same app frames, called from another place in a system library
    let elsewhere = payload.replacingOccurrences(
      of: #""offsetIntoBinaryTextSegment" : 111076"#,
      with: #""offsetIntoBinaryTextSegment" : 111080"#)
    #expect(elsewhere != payload)
    let ios = API.Platform.ios(
      executableUUID:
        try #require(UUID(uuidString: mxProbe)),
      appBinaries: ["MXProbe"])
    for body in [payload, elsewhere] {
      let batch = try makeBatch(diagnostics: [body], platform: ios)
      #expect(try await sendRecords(server, key: key, batch).status == 200)
    }
    try await waitForTheWorker(server)
    let groups = try await groups(server, token: token, "probe", service: "ios")
    #expect(groups.map(\.events) == [2])
  }
}

@Test func aGroupsInstallsAreExactUpToTenAnHour() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    for pid in Int32(1)...11 {
      try await send(server, key: key, [javaCrash(pid: pid, message: "x")])
    }
    #expect(try await groups(server, token: token).map(\.seen) == ["10+"])
  }
}

@Test func aJavaStackIsRetracedByItsMappingThroughTheWorker() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    let mapping = mappingNamed(
      anrMapID, "com.example.Cart -> a.b:\n    1:1:void load():42:42 -> c\n")
    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", mapping).status == 200)
    let crash = exitRecord(
      reason: 4, pid: 1,
      javaStackTrace: "java.lang.IllegalStateException: x\n\tat a.b.c(r8-map-id-\(anrMapID):1)\n")
    try await send(server, key: key, [crash])
    #expect(
      try await event(server, token: token, 1).frames.first
        == "com.example.Cart.load (Cart.java:42)")
  }
}
