// The gate (onegate.json) typechecks this file against the built Domain, once as it is and once with -D PLANT, and expects
// each conversion of the plant to be refused.
import Domain

func plant(_ weight: Double) -> (Int, Int64, UInt64) {
  #if PLANT
    (Int(weight), Int64(weight.rounded()), [weight].map(UInt64.init)[0])
  #else
    (Int(holding: weight), Int64(holding: weight), UInt64(holding: weight))
  #endif
}
