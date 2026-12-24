import Testing
// not @testable: what is here is what a server's own code can name
import VigilServer

/// A server that sets its service manager's or its deploy step's wait reads the number, as the doc comment of `Vigil.run`
/// names it.
@Test func aServerCanReadHowLongTheLastSendMayTake() {
  let waited = Vigil.stopTimeout + .seconds(5)
  #expect(waited > .seconds(5))
}
