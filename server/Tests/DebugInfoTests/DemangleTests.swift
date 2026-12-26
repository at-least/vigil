import Budget
import CraftedInputs
import Testing

@testable import DebugInfo

/// Within a name's budget, as a symbol file's name is read.
private func demangleFunction(_ name: String, language: Language) -> Demangled {
  var budget = WorkBudget.ofAName
  return demangleFunction(name, language: language, budget: &budget)
}

/// A frame's function leaves out a template function's return type, which c++filt prints.
@Test func namesDemangleAsCxxfiltDoes() throws {
  var body = try text("c++filt.txt")
  if body.hasSuffix("\n") {
    body.removeLast()
  }
  var compared = 0
  for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
    guard !line.hasPrefix("#"), let arrow = line.firstRange(of: " ---> ") else {
      continue
    }
    let name = String(line[..<arrow.lowerBound])
    let want = String(line[arrow.upperBound...])
    compared += 1
    let got =
      switch demangleFunction(name, language: .unknown) {
      case .name(let demangled): demangled
      case .notMangled: name
      case .refused(let why): "refused: \(why)"
      }
    let differsByReturnType = got.contains("<") && want.hasSuffix(" " + got)
    if !differsByReturnType { #expect(got == want, "\(name)") }
  }
  #expect(
    compared > 0,
    "server/testdata/debuginfo/c++filt.txt holds no answer: run server/testdata/debuginfo/record-cxxfilt.sh"
  )
}

/// No app that reports here holds Rust, so no Rust demangler is carried.
@Test(arguments: [Language.unknown, Language(dwarf: 0x1c)])
func aRustNameIsNotDemangled(_ language: Language) {
  #expect(
    demangleFunction("_ZN4core3fmt5write17h0123456789abcdefE", language: language)
      == .name("core::fmt::write::h0123456789abcdef"))
  #expect(demangleFunction("_RNvCs1234_7mycrate3foo", language: language) == .notMangled)
}

/// A name that does not parse is no mangled one, and is no refusal: only one past a bound is.
@Test func aNamePastABoundIsRefusedWithWhyAndAnyOtherIsNot() {
  #expect(demangleFunction("main", language: .unknown) == .notMangled)
  #expect(demangleFunction("_Zfoo", language: .cpp) == .notMangled)
  #expect(demangleFunction("$s!", language: .swift) == .notMangled)

  let tooMuch = Demangled.refused(why: "takes more work than a name's budget")
  let shared = Crafted.cxxNameOfSharedClosures(levels: 28)
  #expect(demangleFunction(shared, language: .cpp) == tooMuch)
  #expect(
    demangleFunction(Crafted.swiftNameOfRepeatedParameters(runs: 1_000), language: .swift)
      == tooMuch)
  let long = String(repeating: "a", count: 9_000)
  let tooLong = Demangled.refused(why: "longer than 8192 bytes")
  #expect(demangleFunction("_Z9000\(long)v", language: .cpp) == tooLong)
  #expect(demangleFunction("$s\(long)", language: .swift) == tooLong)
  // a name of any length that does not begin as a mangled one, as a Swift unit's C functions have
  for language in [Language.swift, .cpp, .unknown] {
    #expect(demangleFunction(long, language: language) == .notMangled)
  }
  let printed = String(long.prefix(5_000))
  #expect(
    demangleFunction("_Z5000\(printed)v", language: .cpp)
      == .refused(why: "prints past 4096 bytes"))
}

/// A name past its budget is given as the file holds it with why, and the names beside it are read.
@Test func aNamePastItsBudgetIsGivenRawAndTheNextIsRead() throws {
  let costly = Crafted.cxxNameOfSharedClosures(levels: 28)
  let bytes = Crafted.elfFunctions(named: [costly, "_Z4nextv"])
  var budget = WorkBudget(reading: bytes.count)
  let table = try SymbolTable(reading: bytes, debugID: "", budget: &budget)

  #expect(
    try table.locations(at: 0x10, budget: &budget) == [
      Location(
        function: costly, path: nil, line: nil, nameRefused: "takes more work than a name's budget")
    ])
  #expect(
    try table.locations(at: 0x20, budget: &budget) == [
      Location(function: "next()", path: nil, line: nil)
    ])
}

/// Each name spends its own budget and no more, and all of them together the budget of who asks.
@Test func manyCostlyNamesTogetherSpendTheBudgetOfWhoAsks() throws {
  let bytes = Crafted.elfFunctions(
    named: [String](repeating: Crafted.cxxNameOfSharedClosures(levels: 28), count: 4))
  var reading = WorkBudget(reading: bytes.count)
  let table = try SymbolTable(reading: bytes, debugID: "", budget: &reading)

  let ofThree = 3 * WorkBudget.ofAName.stepsLimit
  var asking = WorkBudget(bytes: 1 << 20, steps: ofThree)
  var read = 0
  #expect(throws: TooMuchWork(resource: .steps, limit: ofThree)) {
    for i in 1...4 {
      _ = try table.locations(at: UInt64(0x10 * i), budget: &asking)
      read += 1
    }
  }
  // a name past its budget has spent all of it but its last draw
  #expect([2, 3].contains(read))
}
