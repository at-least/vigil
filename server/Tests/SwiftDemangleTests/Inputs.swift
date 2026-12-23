// Copyright (c) 2014 - 2025 Apple Inc. and the Swift project authors; Apache License 2.0 with Runtime Library Exception (THIRD_PARTY_NOTICES.md).

import Budget
import Foundation
import VigilHarness

@testable import SwiftDemangle

let testdata = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().appending(path: "testdata/swiftdemangle")

private func isValidInMangling(_ ch: UInt8) -> Bool {
  let c = Unicode.Scalar(ch)
  return c == "_" || c == "$" || c == "." || isLetter(c) || isDigit(c)
}

func findMaybeMangled(_ input: [UInt8]) -> Range<Int>? {
  enum State {
    case start, seenUnderscore, seenDollar, foundPrefix
  }
  let macroPrefix = Array("__swiftmacro_".utf8)
  var ptr = 0
  var state = State.start
  var matchStart = 0
  while ptr < input.count {
    switch state {
    case .start:
      scan: while ptr < input.count {
        let ch = input[ptr]
        ptr += 1
        if ch == UInt8(ascii: "_") {
          state = .seenUnderscore
          matchStart = ptr - 1
          break scan
        } else if ch == UInt8(ascii: "$") {
          state = .seenDollar
          matchStart = ptr - 1
          break scan
        } else if ch == UInt8(ascii: "@") && input[ptr...].starts(with: macroPrefix) {
          matchStart = ptr - 1
          ptr += macroPrefix.count
          state = .foundPrefix
          break scan
        }
      }
    case .seenUnderscore:
      scan: while ptr < input.count {
        let ch = input[ptr]
        ptr += 1
        switch Unicode.Scalar(ch) {
        case "T":
          state = .foundPrefix
          break scan
        case "$":
          state = .seenDollar
          break scan
        case "_":
          matchStart = ptr - 1
        default:
          state = .start
          break scan
        }
      }
    case .seenDollar:
      scan: while ptr < input.count {
        let ch = input[ptr]
        ptr += 1
        switch Unicode.Scalar(ch) {
        case "S", "s", "e":
          state = .foundPrefix
          break scan
        case "_":
          state = .seenUnderscore
          matchStart = ptr - 1
          break scan
        case "$":
          matchStart = ptr - 1
        default:
          state = .start
          break scan
        }
      }
    case .foundPrefix:
      let mangled = ptr
      while ptr < input.count && isValidInMangling(input[ptr]) {
        ptr += 1
      }
      if ptr == mangled {
        state = .start
        continue
      }
      return matchStart..<ptr
    }
  }
  return nil
}

struct Mangling {
  let lineNo: Int
  let input: String
  let expected: String
}

func readManglings(_ file: String) throws -> [Mangling] {
  let text = try String(contentsOf: testdata.appending(path: file), encoding: .utf8)
  var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
  if text.hasSuffix("\n") {
    lines.removeLast()
  }
  var ms: [Mangling] = []
  for (n, line) in lines.enumerated() {
    guard let arrow = line.range(of: "--->") else {
      continue
    }
    let input = line[..<arrow.lowerBound].reversed().drop { $0 == " " }.reversed()
    let expected = line[arrow.upperBound...].drop { $0 == " " }
    ms.append(Mangling(lineNo: n + 1, input: String(input), expected: String(expected)))
  }
  return ms
}

/// Within a name's budget, as a symbol file's name is read.
func demangle(_ name: String, options: DemangleOptions) throws(DemangleError) -> String {
  var budget = WorkBudget.ofAName
  return try demangle(name, options: options, budget: &budget)
}

/// Within a name's budget, as a symbol file's name is read.
func demangleTree(_ name: String) throws(Failure) -> Node {
  var budget = WorkBudget.ofAName
  return try demangleTree(name, budget: &budget)
}

/// Bounded by a second, since swift-demangle has inputs it never returns on.
func demangleWithin(_ name: String, _ options: DemangleOptions) async -> Result<
  String, DemangleError
>? {
  await onCooperativePool(within: .seconds(1)) {
    Result { () throws(DemangleError) in try demangle(name, options: options) }
  }
}
