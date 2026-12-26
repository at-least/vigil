// The gate (one-gate.json) builds this file against the servers' SDK, once as it is and once with -D PLANT, and expects each
// of the three to be refused: a label that is misspelt, a value of another type, and a flow that says no rule.
import VigilServer

enum MisspeltLabel: Flow {
  static let name = "misspelt_label"
  #if PLANT
    static let rule = FlowRule<Self>(repeatAfter: 3)
  #else
    static let rule = FlowRule<Self>(repeatedAfter: 3)
  #endif
}

enum WrongType: Flow {
  static let name = "wrong_type"
  #if PLANT
    static let rule = FlowRule<Self>(longestSilence: 5)
  #else
    static let rule = FlowRule<Self>(longestSilence: .seconds(5))
  #endif
}

enum NoRule: Flow {
  static let name = "no_rule"
  #if !PLANT
    static let rule = FlowRule<Self>()
  #endif
}
