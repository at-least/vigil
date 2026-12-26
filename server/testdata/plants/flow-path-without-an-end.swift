// The gate (one-gate.json) builds this file against the servers' SDK, once as it is and once with -D PLANT, and expects the
// path that names no end to be refused.
import Logging
import VigilServer

enum LinkPhone: Flow {
  static let name = "link_phone"
  static let rule = FlowRule<Self>()
  enum Refusal: String, Word { case codeWrong = "code_wrong" }
}

/// Each path of a flow's body says how the run ended: one that says nothing would be counted by no word.
func link(_ code: String, by vigil: Vigil, _ logger: Logger) async -> Int {
  await vigil.flow(LinkPhone.self, by: nil, logger: logger) {
    if code.isEmpty { return .refused(.codeWrong, 0) }
    #if PLANT
      logger.info("linked")
    #else
      return .ok(1)
    #endif
  }
}
