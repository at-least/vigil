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

/// Remaps one exception's frames in turn, innermost first, so its caller can stop once it keeps enough of them: what
/// one frame leaves for the next (an outline's position, whether a rewrite rule may still apply) is kept here.
public struct Remapper {
  private let mappings: [Mapping]
  /// The thrown class's descriptor as each mapping knows it, nil where it holds no such name, so no rule of it is about
  /// the class; all nil once rewrite rules no longer apply: only the first frame that is no outline can be rewritten.
  private var thrownDescriptors: [NameID?]
  private var outlinePositions: [Int?]

  /// `thrown` is the obfuscated class of the exception the frames were thrown with.
  public init(thrown: String?, using mappings: [Mapping], budget: inout WorkBudget)
    throws(TooMuchWork)
  {
    self.mappings = mappings
    thrownDescriptors = [NameID?](repeating: nil, count: mappings.count)
    if let thrown {
      let original = try originalClass(of: thrown, in: mappings, budget: &budget) ?? thrown
      try budget.allocate(original.utf8.count)
      let descriptor = descriptor(ofClass: original)[...]
      for (i, mapping) in mappings.enumerated() {
        try budget.step()
        thrownDescriptors[i] = try mapping.names.id(of: descriptor, budget: &budget)
      }
    }
    outlinePositions = [Int?](repeating: nil, count: mappings.count)
  }

  /// Draws the bytes of the names of each frame it answers before it makes them.
  public mutating func remap(_ frame: ObfuscatedFrame, budget: inout WorkBudget)
    throws(TooMuchWork) -> Remapped
  {
    let (className, method) = (Array(frame.className.utf8)[...], Array(frame.method.utf8)[...])
    for (i, mapping) in mappings.enumerated() {
      try budget.step()
      guard let className = try mapping.names.id(of: className, budget: &budget) else {
        // a frame that follows an outline takes its position, whichever class it is of
        outlinePositions[i] = nil
        continue
      }
      let lookup = Lookup(
        className: className, method: try mapping.names.id(of: method, budget: &budget),
        line: frame.line.flatMap { $0 > 0 ? $0 : nil })
      switch try mapping.remap(
        lookup, rewritingFor: thrownDescriptors[i], outlinePosition: &outlinePositions[i],
        budget: &budget)
      {
      case .outline:
        return .known([])
      case .unknown:
        continue
      case .known(let frames):
        stopRewriting()
        return .known(try mapping.originals(of: frames, sentAs: frame.method, budget: &budget))
      }
    }
    stopRewriting()
    return .unknown
  }

  private mutating func stopRewriting() {
    thrownDescriptors = [NameID?](repeating: nil, count: mappings.count)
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
