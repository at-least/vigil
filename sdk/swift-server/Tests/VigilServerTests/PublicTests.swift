import Logging
import Testing
// not @testable: what is here is what a server's own code can name
import VigilServer

/// A server that sets its service manager's or its deploy step's wait reads the number, as the doc comment of `Vigil.run`
/// names it.
@Test func aServerCanReadHowLongTheLastSendMayTake() {
  let waited = Vigil.stopTimeout + .seconds(5)
  #expect(waited > .seconds(5))
}

private enum PlaceOrder: Flow {
  static let name = "place_order"
  static let rule = FlowRule<Self>(
    faults: [.priceUnknown], longestSilence: .seconds(3_600),
    followedBy: [Followed(by: ShipOrder.self, within: .seconds(86_400))],
    thrown: { $0 is SoldOut ? .refused(.soldOut, detail: "last one") : nil })
  enum Part: String, Word { case web, app }
  enum Refusal: String, Word {
    case soldOut = "sold_out"
    case priceUnknown = "price_unknown"
  }
  enum Failure: String, Word { case payment }
}

private enum ShipOrder: Flow {
  static let name = "ship_order"
  static let rule = FlowRule<Self>()
}

private struct SoldOut: Error {}

/// What DESIGN.md tells a server's code to write compiles with what is public, and runs in a server's own tests, which have
/// no vigil.
@Test func aServerDeclaresAFlowAndRunsItWithNoVigil() async throws {
  let vigil = Vigil.sendingNothing
  let logger = Logger(label: "orders") { _ in SwiftLogNoOpLogHandler() }
  func place(_ count: Int) async throws -> String {
    vigil.request(id: "req-7")
    vigil.request(by: .device("d-1"))
    return try await vigil.flow(
      PlaceOrder.self, part: .web, by: .device("d-1"), subject: "order 7", logger: logger
    ) {
      if count > 9 { throw SoldOut() }
      if count > 5 { return .refused(.soldOut, "sold out") }
      return .ok("placed")
    }
  }
  #expect(try await place(1) == "placed")
  #expect(try await place(6) == "sold out")
  await #expect(throws: SoldOut.self) { try await place(10) }
}
