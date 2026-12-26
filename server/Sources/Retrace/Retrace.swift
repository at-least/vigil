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

public struct OriginalFrame: Equatable, Sendable {
  public var className: String
  public var method: String
  public var file: String
  public var line: Int?

  public init(className: String, method: String, file: String, line: Int?) {
    self.className = className
    self.method = method
    self.file = file
    self.line = line
  }
}

public enum Remapped: Equatable, Sendable {
  /// No mapping knows the frame's class: it stays as it is.
  case unknown
  /// Innermost first; none for an outline, a synthesized method or a frame a rewrite rule removes.
  case known([OriginalFrame])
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
/// still apply) is kept here.
public struct Remapper {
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

  /// Draws the bytes of the names of each frame it answers before it makes them.
  public mutating func remap(
    _ frame: ObfuscatedFrame, by mapping: Mapping, named id: MapID, budget: inout WorkBudget
  ) throws(TooMuchWork) -> Remapped {
    var position = outline.flatMap { $0.mapping == id ? $0.position : nil }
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
      line: frame.line.flatMap { $0 > 0 ? $0 : nil })
    // nil where the mapping holds no such name, so no rule of it is about the class
    var descriptor: NameID?
    if let thrown {
      descriptor = try mapping.names.id(of: thrown[...], budget: &budget)
    }
    switch try mapping.remap(
      lookup, rewritingFor: descriptor, outlinePosition: &position, budget: &budget)
    {
    case .outline:
      thrownDescriptor = thrown
      outline = position.map { (id, $0) }
      return .known([])
    case .unknown:
      return .unknown
    case .known(let frames):
      return .known(try mapping.originals(of: frames, sentAs: frame.method, budget: &budget))
    }
  }
}

extension Mapping {
  /// `frames` with their names written out, a method the mapping does not know as it was sent.
  fileprivate func originals(
    of frames: [MappedFrame], sentAs method: String, budget: inout WorkBudget
  ) throws(TooMuchWork) -> [OriginalFrame] {
    // lookup: a file's name, by what it is made of
    var files: [SourceFile: String] = [:]
    var originals: [OriginalFrame] = []
    for frame in frames {
      try budget.step()
      // retrace leaves out a method the compiler synthesized
      if frame.isSynthesized {
        continue
      }
      let file: String
      if let made = files[frame.file] {
        file = made
      } else {
        file = try name(of: frame.file, budget: &budget)
        files[frame.file] = file
      }
      let className = names[frame.className]
      let original = frame.method.map { names[$0] }
      let bytes = className.count + (original?.count ?? method.utf8.count) + file.utf8.count
      try budget.allocate(MemoryLayout<OriginalFrame>.stride + bytes)
      originals.append(
        OriginalFrame(
          className: String(decoding: className, as: UTF8.self),
          method: original.map { String(decoding: $0, as: UTF8.self) } ?? method, file: file,
          line: frame.line.flatMap { $0 > 0 ? $0 : nil }))
    }
    return originals
  }
}
