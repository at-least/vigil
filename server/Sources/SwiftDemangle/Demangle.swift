// Copyright (c) 2014 - 2017 Apple Inc. and the Swift project authors; Apache License 2.0 with Runtime Library Exception (THIRD_PARTY_NOTICES.md).
// Guards from getsentry/symbolic: Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; MIT (THIRD_PARTY_NOTICES.md).

// A port of swiftlang/swift's lib/Demangling: Demangler.cpp, NodePrinter.cpp, Punycode.cpp and Context.cpp. Not
// ported: OldDemangler.cpp (a name mangled before Swift 4, "_T" not "_T0", does not demangle) and Remangler.cpp (an
// opaque return type whose parent does not remangle still demangles). From getsentry/symbolic's
// symbolic-demangle/vendor/swift come the guards of 2-metatype-compat (a specialization mangled by Swift before 6.3
// demangles), 4-asserts (a C++ assert refuses the name), 5-recursion-guard, 6-printer-bounds, 7-const-prop-guard and
// 8-empty-children-guard; a move to another Swift tag keeps them.

public import Budget

// Not the runtime's swift_demangle: it ends the process on malformed names, six of testdata/swiftdemangle/names.txt's
// on Swift 6.4.3.
// Names past maxNameBytes and trees past maxTreeDepth are refused, since a Swift stack overflow ends the server. A name
// of a hundred bytes can ask for work of its own size squared or worse, as a substitution takes a repeat count and puts
// one node in many places: what is pushed, visited, copied or rebuilt is drawn from the name's budget.

public enum DemangleError: Error, Equatable, Sendable, CustomStringConvertible {
  case malformed(name: String, reason: String)
  case tooLong(name: String)
  case tooDeep(name: String)
  case printsTooLong(name: String)
  /// Reading the name takes more than its budget.
  case tooLarge(name: String)

  public var description: String {
    switch self {
    case .malformed(let name, _), .printsTooLong(let name):
      "swiftdemangle: \(reason): \(name.debugDescription)"
    case .tooLong:
      "swiftdemangle: \(reason)"
    case .tooDeep(let name), .tooLarge(let name):
      "swiftdemangle: \(reason): \(name.prefix(200).debugDescription)"
    }
  }

  /// Why, without the name.
  public var reason: String {
    switch self {
    case .malformed(_, let reason): "malformed mangling: \(reason)"
    case .tooLong: "longer than \(maxNameBytes) bytes"
    case .tooDeep: "nests too deep"
    case .printsTooLong: "prints to \(maxOutputBytes) bytes or more"
    case .tooLarge: "takes more work than a name's budget"
    }
  }
}

/// The longest of the tests' names is 3,084 bytes, and what prints past maxOutputBytes is refused anyway.
let maxNameBytes = 8192

enum Failure: Error, Equatable {
  case malformed(String)
  case tooDeep
  case tooLarge
}

extension WorkBudget {
  /// `step(_:)` for the demangler, which throws Failure.
  @inline(never)
  mutating func draw(steps count: Int = 1) throws(Failure) {
    do {
      try step(count)
    } catch {
      throw .tooLarge
    }
  }

  /// `allocate(_:)` for the demangler, which throws Failure.
  @inline(never)
  mutating func draw(bytes count: Int) throws(Failure) {
    do {
      try allocate(count)
    } catch {
      throw .tooLarge
    }
  }
}

func demangleTree(_ mangledName: String, budget: inout WorkBudget) throws(Failure) -> Node {
  var demangler = try Demangler(mangledName, budget: budget)
  defer { budget = demangler.budget }
  return try demangler.parseSymbol()
}

/// Draws what it does from `budget`, the name's own (`WorkBudget.ofAName`).
/// A name that does not demangle, or prints as nothing, throws malformed where swift-demangle prints it unchanged.
public func demangle(
  _ mangledName: String, options: DemangleOptions, budget: inout WorkBudget
) throws(DemangleError) -> String {
  if mangledName.utf8.count > maxNameBytes {
    throw .tooLong(name: mangledName)
  }
  let demangled: String
  do throws(Failure) {
    let root = try demangleTree(mangledName, budget: &budget)
    demangled = try printed(root, options: options, depth: 0, budget: &budget)
  } catch {
    switch error {
    case .malformed(let reason): throw .malformed(name: mangledName, reason: reason)
    case .tooDeep: throw .tooDeep(name: mangledName)
    case .tooLarge: throw .tooLarge(name: mangledName)
    }
  }
  if demangled.utf8.count >= maxOutputBytes {
    throw DemangleError.printsTooLong(name: mangledName)
  }
  if demangled.isEmpty {
    throw DemangleError.malformed(name: mangledName, reason: "it prints as nothing")
  }
  return demangled
}
