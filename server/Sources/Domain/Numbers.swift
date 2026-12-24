import Foundation

extension FixedWidthInteger {
  /// The whole number nearest to `value`, held at the type's ends where it is past them, and 0 of no number: the one way
  /// a Double becomes an Int. A weight, a rate or an expectation is reckoned from what a caller sent, and Swift's own
  /// conversion ends the process of one the Int has no room for.
  public init(holding value: Double) {
    self = Self(exactly: value.rounded()) ?? (value.isNaN ? 0 : value < 0 ? .min : .max)
  }
}

/// A whole number in a JSON that a stranger wrote, as a field's type that JSONDecoder reads. Foundation's decoder ends the
/// process, with no error to catch, at some numbers with an exponent where an integer of 64 bits goes, or an enum of one
/// (`0.`, 115 zeros and `9007199254740993e131`), and at none where a Decimal does. So this is read as a Decimal, which holds
/// each whole number of 64 bits as it was written, and made of its text. A fraction is refused, and what `Value` has no
/// room for; the decoder itself refuses some numbers spelled in more than a hundred digits. Of a number of more digits than
/// a Decimal holds, 38, the last are lost, so one whose fraction begins past them is read as whole.
public struct WholeNumber<Value: FixedWidthInteger & Sendable>: Decodable, Equatable, Sendable {
  public var value: Value

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let number = try container.decode(Decimal.self)
    guard let value = Value("\(number)") else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "no whole number that a \(Value.self) holds")
    }
    self.value = value
  }
}

// Each stands before Swift's own conversion of the same spelling wherever Domain is imported, and the package builds with
// warnings as errors, so the compiler refuses to make a whole number of a Double by it. There is one for each type of up
// to 64 bits, as overload resolution takes Swift's own before one written for them all, and `unavailable` would not do: it
// passes such an initializer over for Swift's own.

extension Int {
  @available(
    *, deprecated,
    message:
      "a Double an Int has no room for ends the process here: write Int(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension Int8 {
  @available(
    *, deprecated,
    message:
      "a Double an Int8 has no room for ends the process here: write Int8(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension Int16 {
  @available(
    *, deprecated,
    message:
      "a Double an Int16 has no room for ends the process here: write Int16(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension Int32 {
  @available(
    *, deprecated,
    message:
      "a Double an Int32 has no room for ends the process here: write Int32(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension Int64 {
  @available(
    *, deprecated,
    message:
      "a Double an Int64 has no room for ends the process here: write Int64(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension UInt {
  @available(
    *, deprecated,
    message:
      "a Double a UInt has no room for ends the process here: write UInt(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension UInt8 {
  @available(
    *, deprecated,
    message:
      "a Double a UInt8 has no room for ends the process here: write UInt8(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension UInt16 {
  @available(
    *, deprecated,
    message:
      "a Double a UInt16 has no room for ends the process here: write UInt16(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension UInt32 {
  @available(
    *, deprecated,
    message:
      "a Double a UInt32 has no room for ends the process here: write UInt32(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}

extension UInt64 {
  @available(
    *, deprecated,
    message:
      "a Double a UInt64 has no room for ends the process here: write UInt64(holding: <the Double>)"
  )
  public init(_ value: Double) { self.init(holding: value) }
}
