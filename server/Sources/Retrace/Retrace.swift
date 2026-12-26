// Copyright (c) 2017 Sentry (https://sentry.io) and individual contributors; BSD-3-Clause (THIRD_PARTY_NOTICES.md).

public import Budget

public struct ObfuscatedFrame: Equatable, Sendable {
  public var className: String
  public var method: String
  public var line: Int?

  public init(className: String, method: String, line: Int?) {
    self.className = className
    self.method = method
    self.line = line
  }
}

/// A call that a frame stands for. With several `methods` it is one of them: they are alternatives, and none called another.
public struct OriginalCall: Equatable, Sendable {
  public struct Method: Equatable, Sendable {
    public var className: String
    public var name: String
    public var file: String
    /// It is at one of these and of `linesLeftOut` more; none where the line is not known.
    public var lines: [Int]
    public var linesLeftOut: Int

    public init(
      className: String, name: String, file: String, lines: [Int], linesLeftOut: Int = 0
    ) {
      self.className = className
      self.name = name
      self.file = file
      self.lines = lines
      self.linesLeftOut = linesLeftOut
    }
  }

  /// In the order that R8's retrace gives them.
  public var methods: [Method]
  public var methodsLeftOut: Int
  /// Whether there may be no call here: of what the frame is one of, some holds more calls inlined into one another than the
  /// rest.
  public var mayBeNone: Bool

  public init(methods: [Method], methodsLeftOut: Int = 0, mayBeNone: Bool = false) {
    self.methods = methods
    self.methodsLeftOut = methodsLeftOut
    self.mayBeNone = mayBeNone
  }
}

public enum Remapped: Equatable, Sendable {
  /// The mapping does not know the frame's class: it stays as it is.
  case unknown
  /// The frame is of R8's making, or one that a rewrite rule removes: an outline, a synthesized method.
  case leftOut
  /// What the frame is, innermost first, each inlined into the next, and how many more there are outside them.
  case calls([OriginalCall], leftOut: Int)
}

/// The first mapping that knows the class wins.
public func originalClass(of className: String, in mappings: [Mapping], budget: inout WorkBudget)
  throws(TooMuchWork) -> String?
{
  let name = Array(className.utf8)[...]
  for mapping in mappings {
    try budget.step()
    if let id = try mapping.names.id(of: name, budget: &budget), let mapped = mapping.classes[id] {
      let original = mapping.names[mapped.original]
      try budget.allocate(original.count)
      return String(decoding: original, as: UTF8.self)
    }
  }
  return nil
}

/// Remaps one exception's frames in turn, innermost first, each by the mapping that its file names, so its caller can stop
/// once it keeps enough of them: what one frame leaves for the next (an outline's position, whether a rewrite rule may
/// still apply) is kept here. So is each answer, until `letGo`: a stack overflow asks for few frames a thousand times, and
/// each of a name that many methods share takes the work of weighing and sorting them all.
public struct Remapper {
  /// All that an answer hangs on.
  private struct Question: Hashable {
    let mapping: MapID
    let frame: Lookup
    let thrown: NameID?
    let outlinePosition: Int?
  }

  // lookup: a frame's answer, by what was asked
  private var answers: [Question: Answer] = [:]
  private var heldByAnswers = 0
  /// The thrown class's, nil once rewrite rules no longer apply: only the first frame that is no outline can be rewritten.
  private var thrownDescriptor: [UInt8]?
  /// Where an outline that was called stood in itself, for the frame that called it, which is of the same mapping.
  private var outline: (mapping: MapID, position: Int)?

  /// `thrown` is the original class of the exception the frames were thrown with.
  public init(thrown: String?, budget: inout WorkBudget) throws(TooMuchWork) {
    if let thrown {
      try budget.allocate(thrown.utf8.count)
      thrownDescriptor = descriptor(ofClass: thrown)
    }
  }

  /// A frame that no mapping is asked for: the next one is not the first, nor an outline's caller.
  public mutating func passOver() {
    thrownDescriptor = nil
    outline = nil
  }

  /// Gives back what the answers kept for the frames to come hold. The calls stay with who took them.
  public consuming func letGo(budget: inout WorkBudget) {
    budget.letGo(heldByAnswers)
  }

  /// Draws the bytes of the names of each call it answers before it makes them, and they stay drawn. What it only works with
  /// is given back, all of it where it throws; the steps never are.
  public mutating func remap(
    _ frame: ObfuscatedFrame, by mapping: Mapping, named id: MapID, budget: inout WorkBudget
  ) throws(TooMuchWork) -> Remapped {
    let position = outline.flatMap { $0.mapping == id ? $0.position : nil }
    let thrown = thrownDescriptor
    passOver()
    guard
      let className = try mapping.names.id(of: Array(frame.className.utf8)[...], budget: &budget)
    else {
      return .unknown
    }
    let lookup = Lookup(
      className: className,
      method: try mapping.names.id(of: Array(frame.method.utf8)[...], budget: &budget),
      // 0, and what a caller may send below it, is no line
      line: frame.line.flatMap { $0 > 0 ? $0 : nil })
    // nil where the mapping holds no such name, so no rule of it is about the class
    var descriptor: NameID?
    if let thrown {
      descriptor = try mapping.names.id(of: thrown[...], budget: &budget)
    }
    let question = Question(
      mapping: id, frame: lookup, thrown: descriptor, outlinePosition: position)
    switch try answer(to: question, by: mapping, budget: &budget) {
    case .unknown:
      return .unknown
    case .outline:
      thrownDescriptor = thrown
      outline = lookup.line.map { (id, $0) }
      return .leftOut
    case .leftOut:
      return .leftOut
    case .calls(let calls, let leftOut):
      return .calls(
        try mapping.originals(of: calls, sentAs: frame.method, budget: &budget), leftOut: leftOut)
    }
  }

  private mutating func answer(
    to question: Question, by mapping: Mapping, budget: inout WorkBudget
  ) throws(TooMuchWork) -> Answer {
    if let known = answers[question] {
      return known
    }
    let answer = try mapping.remap(
      question.frame, rewritingFor: question.thrown, outlinePosition: question.outlinePosition,
      budget: &budget)
    let held = inTable(Question.self, Answer.self) + answer.held
    try budget.allocate(held)
    heldByAnswers += held
    answers[question] = answer
    return answer
  }
}

extension Mapping {
  /// `calls` with their names written out, a method the mapping does not know as it was sent. Where it throws, what it had
  /// drawn is given back with what it had made.
  fileprivate func originals(
    of calls: [MappedCall], sentAs method: String, budget: inout WorkBudget
  ) throws(TooMuchWork) -> [OriginalCall] {
    let before = budget.bytesSpent
    do throws(TooMuchWork) {
      return try drawnOriginals(of: calls, sentAs: method, budget: &budget)
    } catch {
      budget.letGo(budget.bytesSpent - before)
      throw error
    }
  }

  private func drawnOriginals(
    of calls: [MappedCall], sentAs method: String, budget: inout WorkBudget
  ) throws(TooMuchWork) -> [OriginalCall] {
    // lookup: a file's name, by what it is made of
    var files: [SourceFile: String] = [:]
    var originals: [OriginalCall] = []
    for call in calls {
      try budget.step()
      var methods: [OriginalCall.Method] = []
      for one in call.methods {
        try budget.step()
        let file: String
        if let made = files[one.file] {
          file = made
        } else {
          file = try name(of: one.file, budget: &budget)
          files[one.file] = file
        }
        let className = names[one.method.className]
        let original = one.method.name.map { names[$0] }
        let bytes = className.count + (original?.count ?? method.utf8.count) + file.utf8.count
        try budget.allocate(
          MemoryLayout<OriginalCall.Method>.stride + one.lines.first.count * inArray(Int.self)
            + bytes)
        methods.append(
          OriginalCall.Method(
            className: String(decoding: className, as: UTF8.self),
            name: original.map { String(decoding: $0, as: UTF8.self) } ?? method, file: file,
            lines: one.lines.first, linesLeftOut: one.lines.leftOut))
      }
      try budget.allocate(inArray(OriginalCall.self))
      originals.append(
        OriginalCall(
          methods: methods, methodsLeftOut: call.methodsLeftOut, mayBeNone: call.mayBeNone))
    }
    return originals
  }
}
