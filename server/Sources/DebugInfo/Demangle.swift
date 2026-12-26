// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; MIT (THIRD_PARTY_NOTICES.md).

import Budget
import CxxDemangle
import MarkRuns
import SwiftDemangle

/// What a function's name as the file holds it says.
enum Demangled: Equatable {
  /// As a frame shows it: demangled, or as it stands where it needs none.
  case name(String)
  /// It is no mangled name that is read here.
  case notMangled
  /// It is a mangled name, or starts as one, past a bound of what is read; `why` is in words, without the name.
  case refused(why: String)
}

/// Reads the name within `budget`, its own; `.unknown` takes the language from the name's form.
func demangleFunction(_ name: String, language: Language, budget: inout WorkBudget) -> Demangled {
  if isMaybeMD5(name) {
    return .name(name)
  }
  switch language == .unknown ? detectLanguage(name) : language {
  case .objC:
    return .name(name)
  case .objCpp:
    return isMaybeObjC(name) ? .name(name) : demangleCpp(name, budget: &budget)
  case .cpp, .rust:
    // Rust's names are not demangled: one in its older mangling is a C++ name by its form and prints as one
    return demangleCpp(name, budget: &budget)
  case .swift:
    return demangleSwift(name, budget: &budget)
  case .unknown, .c, .d, .go:
    return .notMangled
  }
}

private func detectLanguage(_ name: String) -> Language {
  if isMaybeObjC(name) {
    return .objC
  }
  if isMaybeCpp(name) {
    return .cpp
  }
  if isSwiftSymbol(name) {
    return .swift
  }
  return .unknown
}

private func isMaybeObjC(_ s: String) -> Bool {
  (s.utf8.starts(with: "-[".utf8) || s.utf8.starts(with: "+[".utf8))
    && s.utf8.last == UInt8(ascii: "]")
}

private func isMaybeCpp(_ s: String) -> Bool {
  ["_Z", "__Z", "___Z", "____Z"].contains { s.utf8.starts(with: $0.utf8) }
}

private func isMaybeMD5(_ s: String) -> Bool {
  let b = Array(s.utf8)
  return b.count == 36 && b.starts(with: "??@".utf8) && b.last == UInt8(ascii: "@")
    && b[3..<35].allSatisfy(isHexDigit)
}

private func isHexDigit(_ c: UInt8) -> Bool {
  switch c {
  case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "f"),
    UInt8(ascii: "A")...UInt8(ascii: "F"):
    true
  default:
    false
  }
}

/// A longer demangling is refused, as the tools' bounded demangler buffer does.
private let maxCppDemangled = 4096

private func demangleCpp(_ name: String, budget: inout WorkBudget) -> Demangled {
  guard isMaybeCpp(name) else {
    return .notMangled
  }
  do throws(CxxDemangle.DemangleError) {
    let demangled = try CxxDemangle.demangle(
      strippingHashSuffix(name), includingReturnType: false, budget: &budget)
    guard demangled.utf8.count <= maxCppDemangled else {
      return .refused(why: "prints past \(maxCppDemangled) bytes")
    }
    // what it prints beside each other may stand apart in the mangled name: a char array's literals are its bytes, each a
    // number there, and a vendor's operator stands next to a name
    return .name(withoutLongMarkRuns(demangled))
  } catch {
    switch error {
    case .notMangledName, .malformed: return .notMangled
    case .tooLong, .printsTooLong, .tooDeep, .tooLarge: return .refused(why: error.description)
    }
  }
}

private func demangleSwift(_ name: String, budget: inout WorkBudget) -> Demangled {
  guard isSwiftSymbol(name) else {
    return .notMangled
  }
  do throws(SwiftDemangle.DemangleError) {
    // it prints an identifier right after another, and again for each substitution
    return .name(
      withoutLongMarkRuns(
        try SwiftDemangle.demangle(name, options: .simplifiedUI, budget: &budget)))
  } catch {
    switch error {
    case .malformed: return .notMangled
    case .tooLong, .tooDeep, .printsTooLong, .tooLarge: return .refused(why: error.reason)
    }
  }
}

private func strippingHashSuffix(_ s: String) -> String {
  let b = Array(s.utf8)
  guard b.count >= 33, b[b.count - 33] == UInt8(ascii: "$"), b.suffix(32).allSatisfy(isHexDigit)
  else {
    return s
  }
  return String(decoding: b.dropLast(33), as: UTF8.self)
}
