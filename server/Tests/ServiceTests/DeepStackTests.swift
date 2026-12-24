import Domain
import Foundation
import Symbolicate
import Testing
import VigilWire

@testable import Ingest
@testable import Service
@testable import Store

private let now = Timestamp(rawValue: 1_765_400_000_000_000)
private let shop = ProjectID(rawValue: 1)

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

private func batch(stack: String) throws -> IngestPlan {
  try plan(
    API.SendRecords.Input(
      batchID: UUID().uuidString,
      launch: API.Launch(
        installID: UUID().uuidString, version: "1", build: "1", environment: .production,
        osVersion: "16", deviceModel: "Pixel 10", platform: .android(API.AndroidBuild()),
        sampled: false, rate: 1, threshold: .error),
      launchStart: false,
      records: [
        .androidExit(
          API.AndroidExit(
            reason: 4, status: 0, importance: 100, pssKB: 0, rssKB: 0,
            at: Date(timeIntervalSince1970: 1_765_400_000), processName: "p", pid: 1,
            javaStackTrace: stack))
      ]))
}

/// A stack of more frames than are kept of a read report is stored with every cause, each with its innermost frames, and
/// with how many of each are not; and it is grouped by all it was read with, so another root is another group.
@Test func aDeepStackKeepsItsRootCauseAndIsGroupedByAllItsFrames() async throws {
  try await withService { service, _, _ in
    for root in ["java.net.SocketException", "java.io.EOFException"] {
      _ = try await service.ingest(
        try batch(stack: deepStack(root: root)), project: shop, now: now)
      let step = try await service.symbolicateNext(now: now)
      guard case .symbolicated(_, let read, let kept)? = step else {
        Issue.record("\(String(describing: step))")
        return
      }
      #expect(read.resolved.exceptions.map(\.frames.count) == [600, 600, 600, 600])
      let stored = kept.resolved.exceptions
      #expect(
        stored.map(\.type) == [
          "app.shop.CheckoutFailed", "app.shop.PaymentFailed", "app.shop.RequestFailed", root,
        ])
      #expect(stored.map(\.message) == ["3", "2", "1", "the root"])
      let innermost = zip(stored, read.resolved.exceptions).map {
        $0.frames.prefix(100) == $1.frames.prefix(100)
      }
      #expect(innermost == [true, true, true, true])
    }
    #expect(
      try await service.store.storedRows("reports", ["group_id"], by: "id") == [
        ["INTEGER 1"], ["INTEGER 2"],
      ])
  }
}
