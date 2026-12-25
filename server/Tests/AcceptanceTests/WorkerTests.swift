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
      try await answeredReport(server, token: token, 1).frames.first
        == "com.example.Cart.load (Cart.java:42)")
  }
}

/// An exception thrown 600 frames deep and its three causes, the last named `root`, as printStackTrace writes them: 51 KB,
/// which its `... 599 more` make 2,400 frames.
private func deepStack(root: String) -> String {
  let frames = (0..<600).map {
    "\tat app.shop.checkout.payment.PaymentCoordinator.step\($0)(PaymentCoordinator.kt:\(1_000 + $0))\n"
  }
  let causes = ["app.shop.PaymentFailed: 2", "app.shop.RequestFailed: 1", "\(root): the root"].map {
    "Caused by: \($0)\n\tat app.shop.checkout.payment.Request.send(Request.kt:7)\n\t... 599 more\n"
  }
  return "app.shop.CheckoutFailed: 3\n" + frames.joined() + causes.joined()
}

/// A stack of more frames than are kept of a read report names its root cause in both answers, which count every frame it
/// was read with and say how many are not kept and where they are.
@Test func bothAnswersSayWhatOfAReportIsNotKept() async throws {
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      try await launches(server, key: key, version: "1.0", count: 4)
    }
    try await withServer(in: folder, clockOffsetSeconds: hourSeconds) { server in
      let stack = deepStack(root: "java.net.SocketException")
      try await launches(
        server, key: try #require(try await keyOf(server)), version: "2.0", count: 4,
        exits: (1...2).map { exitRecord(reason: 4, pid: $0, javaStackTrace: stack) })
      let read = try server.journal().filter { $0.contains(#""frames_left_out":801"#) }
      #expect(read.count == 2)
    }
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      try await waitForJournal(server, #""msg":"serve: caught up""#)
      let token = try await createToken(server, "daily-agent")
      let answer = try await server.run(
        ["report", "--id", "1"], environment: ["VIGIL_TOKEN=\(token)"]
      ).stdout
      #expect(answer.contains("\n4 \"java.net.SocketException\" \"the root\"\n"), "\(answer)")
      #expect(
        answer.contains(
          " of 2400 frames shown, the innermost first; the body has all as they were sent; "),
        "\(answer)")
      #expect(
        answer.contains(
          "; 801 of its 2400 frames, the outermost of an exception past what the app's SDK sends or vigil keeps, or ones whose line does not read as a frame, are not "
            + "in the read report that vigil keeps, and a "
            + "symbol file that only they lacked is not named: 200 of exception 1, 200 of exception 2, 200 of exception "
            + "3, 201 of exception 4; cut: "), "\(answer)")
      let brief = try await brief(server, token: token, "1")
      #expect(
        brief.contains("\ncaused by \"java.net.SocketException\": \"the root\"\n"), "\(brief)")
      #expect(brief.contains("\n- report 1: 24 of its 2400 frames shown, "), "\(brief)")
      #expect(brief.contains("\n  (594 more frames)\n"), "\(brief)")
      #expect(
        brief.contains(
          ", and its body the rest; 801 of them, the outermost of an exception past what the app's SDK sends or vigil keeps, or ones whose line "
            + "does not read as a frame, are not in the read report that vigil keeps, and in its body alone where they were sent\n"
        ),
        "\(brief)")
    }
  }
}
