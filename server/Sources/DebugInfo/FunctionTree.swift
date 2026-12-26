// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; MIT (THIRD_PARTY_NOTICES.md).

import Budget

/// A unit's language, by what is done with the names of its functions.
enum Language: Hashable {
  /// Told by each name's own form: the code is none listed here, C++17 and later among them, or there is none.
  case unknown
  /// C, Objective-C, D and Go: a name is shown as it stands.
  case unmangled
  /// C++, Objective-C++ and Rust, whose older mangling is C++'s by its form.
  case cpp
  case swift

  /// `code` is DWARF's (DW_LANG).
  init(dwarf code: Int64) {
    switch code {
    case 0x0001, 0x0002, 0x000c, 0x0010, 0x0013, 0x0016, 0x001d: self = .unmangled
    case 0x0004, 0x0011, 0x0019, 0x001a, 0x001c, 0x0021: self = .cpp
    case 0x001e: self = .swift
    default: self = .unknown
    }
  }
}

struct LineInfo {
  var address: UInt64
  /// Nil for a line table's last row: the line covers one byte.
  var size: UInt64?
  var file: String?
  /// Nil for a call site whose entry gives no DW_AT_call_line.
  var line: UInt64?
}

/// A function with the calls inlined into it, in one array: a tree as deep as the input nests is built, walked and
/// released without a stack frame per level.
struct FunctionTree {
  struct Node {
    let address: UInt64
    let size: UInt64
    let name: String?
    let language: Language
    var lines: [LineInfo] = []
    /// Indexes into `nodes`, by address.
    var inlinees: [Int] = []

    var end: UInt64 { saturatingAdd(address, size) }
  }

  static let root = 0
  /// A node, its two lists' own, and its place in its caller's and among the open ones.
  private static let bytesPerNode =
    inArray(Node.self) + 2 * bytesPerObject + 2 * inArray(Int.self)

  /// `nodes[root]` is the function; every other node is a call inlined into it.
  private(set) var nodes: [Node]
  /// What was drawn for the nodes and their lines: who lets the tree go gives it back.
  private(set) var held = 0

  fileprivate init(_ function: Node, budget: inout WorkBudget) throws(ParseError) {
    nodes = []
    _ = try add(function, budget: &budget)
  }

  fileprivate mutating func add(_ node: Node, budget: inout WorkBudget) throws(ParseError) -> Int {
    try budget.draw(bytes: Self.bytesPerNode)
    held += Self.bytesPerNode
    nodes.append(node)
    return nodes.count - 1
  }

  fileprivate mutating func appendLine(
    _ line: LineInfo, to node: Int, budget: inout WorkBudget
  ) throws(ParseError) {
    try budget.draw(bytes: inArray(LineInfo.self))
    held += inArray(LineInfo.self)
    nodes[node].lines.append(line)
  }

  fileprivate mutating func appendInlinee(_ inlinee: Int, to node: Int) {
    nodes[node].inlinees.append(inlinee)
  }
}

func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
  let (sum, overflow) = a.addingReportingOverflow(b)
  return overflow ? .max : sum
}

/// A call inlined into a function, at `depth` calls below it.
struct Inlinee {
  var depth: Int
  var name: String?
  var language: Language
  var address: UInt64
  var size: UInt64
  var callFile: String?
  var callLine: UInt64?
}

struct FunctionBuilder {
  private let name: String?
  private let language: Language
  private let address: UInt64
  private let size: UInt64
  /// In the order they were added.
  private var inlinees: [Inlinee] = []
  private var lines: [LineInfo] = []

  init(name: String?, language: Language, address: UInt64, size: UInt64) {
    self.name = name
    self.language = language
    self.address = address
    self.size = size
  }

  /// What is drawn for each line: the line, and the two arrays that sort it.
  private static let bytesPerLine =
    inArray(LineInfo.self) + inSort((offset: Int, element: LineInfo).self)
    + MemoryLayout<LineInfo>.stride
  private static let bytesPerInlinee = inArray(Inlinee.self)

  /// What was drawn for the lines and the inlinees: who lets the builder go gives it back.
  var held: Int { lines.count * Self.bytesPerLine + inlinees.count * Self.bytesPerInlinee }

  /// One starting before the function is left out.
  mutating func addInlinee(_ inlinee: Inlinee, budget: inout WorkBudget) throws(ParseError) {
    guard inlinee.address >= address else {
      return
    }
    try budget.draw(bytes: Self.bytesPerInlinee)
    inlinees.append(inlinee)
  }

  /// One starting before the function is left out.
  mutating func addLine(_ line: LineInfo, budget: inout WorkBudget) throws(ParseError) {
    guard line.address >= address else {
      return
    }
    try budget.draw(bytes: Self.bytesPerLine)
    lines.append(line)
  }

  /// Each line goes to the innermost call covering it, split where a call starts or ends inside it.
  func build(budget: inout WorkBudget) throws(ParseError) -> FunctionTree {
    let inlinees = try properlyNested(self.inlinees, budget: &budget)
    try budget.draw(steps: comparisons(sorting: self.lines.count))
    // stable: equal addresses keep their order
    var lines = self.lines.enumerated().sorted {
      ($0.element.address, $0.offset) < ($1.element.address, $1.offset)
    }.map(\.element)[...]

    var tree = try FunctionTree(
      FunctionTree.Node(address: address, size: size, name: name, language: language),
      budget: &budget)
    let outerEnd = saturatingAdd(address, size)
    var open = [FunctionTree.root]
    // each node's place in its caller's list, and in `open`, is drawn with the node
    func close() {
      let node = open.removeLast()
      tree.appendInlinee(node, to: open[open.count - 1])
    }
    func close(endingBy address: UInt64) throws(ParseError) {
      while open.count > 1, tree.nodes[open[open.count - 1]].end <= address {
        try budget.draw()
        close()
      }
    }
    func close(deeperThan depth: Int) throws(ParseError) {
      while open.count > depth + 1 {
        try budget.draw()
        close()
      }
    }

    var next = inlinees[...]
    while true {
      try budget.draw()
      if let inlinee = next.first, lines.first.map({ inlinee.address <= $0.address }) ?? true {
        try close(endingBy: inlinee.address)
        try close(deeperThan: inlinee.depth)
        if inlinee.address >= outerEnd {
          break
        }
        try tree.appendLine(
          LineInfo(
            address: inlinee.address, size: inlinee.size, file: inlinee.callFile,
            line: inlinee.callLine),
          to: open[open.count - 1], budget: &budget)
        open.append(
          try tree.add(
            FunctionTree.Node(
              address: inlinee.address, size: inlinee.size, name: inlinee.name,
              language: inlinee.language), budget: &budget))
        next.removeFirst()
        continue
      }
      guard var line = lines.first else {
        break
      }
      try close(endingBy: line.address)
      if line.address >= outerEnd {
        break
      }
      if let size = line.size {
        let lineEnd = saturatingAdd(line.address, size)
        var split = tree.nodes[open[open.count - 1]].end
        if let inlinee = next.first {
          split = min(inlinee.address, split)
        }
        if split < lineEnd {
          var rest = line
          rest.address = split
          rest.size = lineEnd - split
          line.size = split - line.address
          try tree.appendLine(line, to: open[open.count - 1], budget: &budget)
          lines[lines.startIndex] = rest
          continue
        }
      }
      try tree.appendLine(line, to: open[open.count - 1], budget: &budget)
      lines.removeFirst()
    }
    while open.count > 1 {
      try budget.draw()
      close()
    }
    budget.letGo(inlinees.count * bytesPerNested)
    return tree
  }
}

/// What `properlyNested` draws for each inlinee it answers, its end among the open ones' included: the caller lets it go.
private let bytesPerNested = inArray(Inlinee.self) + inArray(UInt64.self)

/// Drops or trims an inlinee that overlaps its earlier sibling or reaches past its caller. Of two that begin at one
/// address and one depth, the one added first is the earlier.
private func properlyNested(_ inlinees: [Inlinee], budget: inout WorkBudget) throws(ParseError)
  -> [Inlinee]
{
  let sorting = inlinees.count * (inArray(Piece.self) + inSort(Piece.self))
  try budget.draw(bytes: sorting)
  try budget.draw(steps: comparisons(sorting: inlinees.count))
  var heap = PieceHeap(inlinees)
  var result: [Inlinee] = []
  var endStack: [UInt64] = []
  while var piece = heap.pop() {
    // what moves in the heap with the pop, and with a push after it
    try budget.draw(steps: 2 * heap.depth)
    let depth = piece.depth
    let start = piece.address
    let (sum, overflow) = start.addingReportingOverflow(piece.size)
    if overflow || endStack.count < depth {
      continue
    }
    var end = sum
    if depth < endStack.count {
      let previousSiblingEnd = endStack[depth]
      if end <= previousSiblingEnd {
        continue
      }
      if start < previousSiblingEnd {
        piece.address = previousSiblingEnd
        piece.size = end - previousSiblingEnd
        heap.push(piece)
        continue
      }
    }
    endStack.removeSubrange(depth...)
    if let callerEnd = endStack.last {
      if start >= callerEnd {
        continue
      }
      if end > callerEnd {
        var rest = piece
        rest.address = callerEnd
        rest.size = end - callerEnd
        heap.push(rest)
        end = callerEnd
      }
    }
    try budget.draw(bytes: bytesPerNested)
    var inlinee = inlinees[piece.place]
    inlinee.address = start
    inlinee.size = end - start
    result.append(inlinee)
    endStack.append(end)
  }
  budget.letGo(sorting)
  return result
}

/// What is not placed yet of an inlinee.
private struct Piece {
  var address: UInt64
  var size: UInt64
  let depth: Int
  /// The inlinee's among those of its function, in the order they were added.
  let place: Int

  /// A total order, so what a heap answers does not hang on how it sifts: a place is one inlinee's, and a heap holds one
  /// piece of it at a time.
  func precedes(_ other: Piece) -> Bool {
    (address, depth, place) < (other.address, other.depth, other.place)
  }
}

/// A binary heap, the first piece at its root.
private struct PieceHeap {
  private var pieces: [Piece]

  init(_ inlinees: [Inlinee]) {
    // an array in order is a heap
    pieces = inlinees.enumerated().map {
      Piece(address: $1.address, size: $1.size, depth: $1.depth, place: $0)
    }.sorted { $0.precedes($1) }
  }

  /// How many of its pieces a push or a pop may move: who pushes or pops draws as many steps.
  var depth: Int { max(1, Int.bitWidth - pieces.count.leadingZeroBitCount) }

  mutating func push(_ piece: Piece) {
    pieces.append(piece)
    var i = pieces.count - 1
    // bounded: the heap's depth, drawn by who pushes
    while i > 0, pieces[i].precedes(pieces[(i - 1) / 2]) {
      pieces.swapAt(i, (i - 1) / 2)
      i = (i - 1) / 2
    }
  }

  mutating func pop() -> Piece? {
    guard let first = pieces.first, let last = pieces.popLast() else {
      return nil
    }
    guard !pieces.isEmpty else {
      return first
    }
    pieces[0] = last
    var i = 0
    // bounded: the heap's depth, drawn by who pops
    while 2 * i + 1 < pieces.count {
      var child = 2 * i + 1
      if child + 1 < pieces.count, pieces[child + 1].precedes(pieces[child]) {
        child += 1
      }
      guard pieces[child].precedes(pieces[i]) else {
        break
      }
      pieces.swapAt(i, child)
      i = child
    }
    return first
  }
}
