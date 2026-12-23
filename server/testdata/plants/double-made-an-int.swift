// The gate (one-gate.json) typechecks this file against the built Domain, once as it is and once with -D PLANT, and expects
// each conversion of the plant to be refused.
import Domain

func plant(_ weight: Double) -> [any FixedWidthInteger] {
  #if PLANT
    [
      Int(weight), Int64(weight.rounded()), [weight].map(UInt64.init)[0],
      Int8(weight), Int16(weight), Int32(weight),
      UInt(weight), UInt8(weight), UInt16(weight), UInt32(weight),
    ]
  #else
    [Int(holding: weight), Int32(holding: weight), UInt64(holding: weight)]
  #endif
}
