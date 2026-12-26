public import Domain
import MarkRuns
import OneSQLite

/// The names and the ends of a service's operations as one batch meets them: each is found or made once, and what bounds them
/// is read once, the names of the service and the parts and the words of a name, and decided from there. A batch may
/// bring thousands of either that nobody met before, while the writer is held.
///
/// What a debug build alone ran is marked so (`counts`) and has the bounds to itself: it takes none of production's places. The
/// first run in production makes it production's, where that has a place left. Two texts are one where their bytes are, as
/// SQLite tells them apart: by Swift's own comparison two Unicode forms of a word would be one in a batch and two in two.
public struct RunEnds {
  private struct Name: Hashable {
    var kind: RunKind
    var name: TextByItsBytes
  }
  private struct End: Hashable {
    var name: RunNameID
    var part: TextByItsBytes
    var outcome: RunOutcome
    var word: TextByItsBytes
  }
  private struct TextOfAName: Hashable {
    var name: RunNameID
    var text: TextByItsBytes
  }

  /// The texts of one kind that there are, those that production ran and those that debug builds alone did.
  private struct Texts {
    let most: Int
    // lookup: what is there already takes no place
    private var ofProduction: Set<TextByItsBytes> = []
    // lookup: as of production's
    private var ofDebug: Set<TextByItsBytes> = []

    init(most: Int) { self.most = most }

    mutating func hold(_ text: String, counts: Bool) {
      guard !takesNoPlace(text) else { return }
      let text = TextByItsBytes(text)
      if counts {
        ofProduction.insert(text)
        ofDebug.remove(text)
      } else if !ofProduction.contains(text) {
        ofDebug.insert(text)
      }
    }

    /// Whether the text is there for who asks, or has a place, which it then takes.
    mutating func takes(_ text: String, counts: Bool) -> Bool {
      let key = TextByItsBytes(text)
      let isThere =
        takesNoPlace(text) || ofProduction.contains(key) || (!counts && ofDebug.contains(key))
      guard isThere || (counts ? ofProduction : ofDebug).count < most else { return false }
      hold(text, counts: counts)
      return true
    }

    /// None at all, as of an end with no part, and `otherRuns`.
    private func takesNoPlace(_ text: String) -> Bool { text.isEmpty || text == otherRuns }
  }

  private let service: ServiceID
  /// The kind of a run that is counted under `otherRuns`, by its sender and never by what came: were it a flow by the first, the
  /// `ok` runs of everything past the bound would be kept as long as a flow's.
  private let kindOfOthers: RunKind
  /// Whether the batch is production's.
  private let counts: Bool
  public private(set) var others = PastTheBounds()
  // lookup: the rows of the names met so far, found by what the runs say
  private var names: [Name: RunNameID] = [:]
  // lookup: as of the names
  private var ends: [End: RunEndID] = [:]
  /// The service's names, once one was met that it lacks.
  private var namesThere: Texts?
  // lookup: the parts and the words of each name of which an end was met that it lacks, found by the name
  private var textsOfNames: [RunNameID: (parts: Texts, words: Texts)] = [:]
  // lookup: what is past its bound, to count each once
  private var otherNames: Set<TextByItsBytes> = []
  // lookup: as of the names
  private var otherParts: Set<TextOfAName> = []
  // lookup: as of the names
  private var otherWords: Set<TextOfAName> = []

  public init(of service: ServiceID, sender: IngestKeyKind, counts: Bool) {
    self.service = service
    self.counts = counts
    kindOfOthers =
      switch sender {
      case .app: .app
      case .server: .work
      }
  }

  /// The name of a run, made where the service has none so, or `otherRuns` where that would be one too many.
  public mutating func name(_ name: String, kind: RunKind, in tx: WriteTx) throws -> RunNameID {
    let key = Name(kind: kind, name: TextByItsBytes(name))
    if let held = names[key] { return held }
    let id = try ownName(name, kind: kind, in: tx) ?? nameOfOthers(in: tx)
    names[key] = id
    return id
  }

  /// The name of a flow whose rule the batch says, nil where that would be one too many: a rule alone is of no run that is to be
  /// counted under `otherRuns`, which is no flow either.
  public mutating func flow(_ name: String, in tx: WriteTx) throws -> RunNameID? {
    guard name != otherRuns else { return nil }
    return try ownName(name, kind: .flow, in: tx)
  }

  /// The end under which a run is counted whose own hour has no row and gets none (`maxNewRunCountsPerDay`).
  public mutating func endOfOthers(_ outcome: RunOutcome, in tx: WriteTx) throws -> RunEndID {
    try end(of: nameOfOthers(in: tx), part: "", outcome: outcome, word: "", in: tx)
  }

  private mutating func nameOfOthers(in tx: WriteTx) throws -> RunNameID {
    try tx.heldOrMadeName(otherRuns, kind: kindOfOthers, of: service, counts: counts)
  }

  /// Nil where the name is past the bound.
  private mutating func ownName(_ name: String, kind: RunKind, in tx: WriteTx) throws -> RunNameID?
  {
    guard name != otherRuns else { return try nameOfOthers(in: tx) }
    let held = try tx.heldName(name, of: service)
    if let held, held.counts || !counts {
      // what a debug build says of a name is taken of its own alone; and one that was once said to be a flow stays one
      if kind == .flow, held.kind != .flow, held.counts == counts {
        try tx.setKind(.flow, of: held.id)
      }
      return held.id
    }
    var there = try namesThere ?? readNames(in: tx)
    let takes = there.takes(name, counts: counts)
    namesThere = there
    guard takes else {
      if otherNames.insert(TextByItsBytes(name)).inserted {
        others.names += 1
        others.first = others.first ?? name
      }
      return nil
    }
    return try tx.heldOrMadeName(name, kind: kind, of: service, counts: counts)
  }

  /// The name's end, made where it has none so. A part or a word that is one more than the name may have is `otherRuns`.
  public mutating func end(
    of name: RunNameID, part: String, outcome: RunOutcome, word: String, in tx: WriteTx
  ) throws -> RunEndID {
    let key = End(
      name: name, part: TextByItsBytes(part), outcome: outcome, word: TextByItsBytes(word))
    if let held = ends[key] { return held }
    let id = try endThere(of: name, part: part, outcome: outcome, word: word, in: tx)
    ends[key] = id
    return id
  }

  private mutating func endThere(
    of name: RunNameID, part: String, outcome: RunOutcome, word: String, in tx: WriteTx
  ) throws -> RunEndID {
    let held = try tx.heldEnd(of: name, part: part, outcome: outcome, word: word)
    if let held, held.counts || !counts { return held.id }
    var there = try textsOfNames[name] ?? readTexts(of: name, in: tx)
    let takesPart = there.parts.takes(part, counts: counts)
    let takesWord = there.words.takes(word, counts: counts)
    textsOfNames[name] = there
    if !takesPart,
      otherParts.insert(TextOfAName(name: name, text: TextByItsBytes(part))).inserted
    {
      others.parts += 1
      others.first = others.first ?? part
    }
    if !takesWord,
      otherWords.insert(TextOfAName(name: name, text: TextByItsBytes(word))).inserted
    {
      others.words += 1
      others.first = others.first ?? word
    }
    return try tx.heldOrMadeEnd(
      of: name, part: takesPart ? part : otherRuns, outcome: outcome,
      word: takesWord ? word : otherRuns, counts: counts)
  }

  private func readNames(in tx: WriteTx) throws -> Texts {
    var there = Texts(most: maxRunNames)
    try tx.db.forEachRow(
      "SELECT name, counts FROM run_names WHERE service_id = \(service.rawValue)"
    ) { there.hold(try $0["name"], counts: try $0["counts"]) }
    return there
  }

  private func readTexts(of name: RunNameID, in tx: WriteTx) throws -> (parts: Texts, words: Texts)
  {
    var (parts, words) = (Texts(most: maxPartsPerName), Texts(most: maxWordsPerName))
    try tx.db.forEachRow("SELECT part, word, counts FROM run_ends WHERE name_id = \(name.rawValue)")
    {
      parts.hold(try $0["part"], counts: try $0["counts"])
      words.hold(try $0["word"], counts: try $0["counts"])
    }
    return (parts, words)
  }
}

extension WriteTx {
  fileprivate func heldName(_ name: String, of service: ServiceID) throws -> (
    id: RunNameID, kind: RunKind, counts: Bool
  )? {
    try db.row(
      """
      SELECT id, kind, counts FROM run_names WHERE service_id = \(service.rawValue) AND name = \(name)
      """
    ).map { (try $0.raw("id"), try $0.raw("kind"), try $0["counts"]) }
  }

  fileprivate func setKind(_ kind: RunKind, of name: RunNameID) throws {
    try db.execute(
      "UPDATE run_names SET kind = \(kind.rawValue) WHERE id = \(name.rawValue)")
  }

  /// Production's first run of a name that debug builds alone ran says anew what kind it is; `otherRuns` keeps the one it has.
  fileprivate func heldOrMadeName(
    _ name: String, kind: RunKind, of service: ServiceID, counts: Bool
  ) throws -> RunNameID {
    RunNameID(
      rawValue: try db.insert(
        """
        INSERT INTO run_names (service_id, name, kind, counts)
        VALUES (\(service.rawValue), \(name), \(kind.rawValue), \(counts))
        ON CONFLICT DO UPDATE SET counts = MAX(counts, excluded.counts),
        kind = iif(counts OR name = \(otherRuns), kind, excluded.kind)
        """))
  }

  fileprivate func heldEnd(
    of name: RunNameID, part: String, outcome: RunOutcome, word: String
  ) throws -> (id: RunEndID, counts: Bool)? {
    try db.row(
      """
      SELECT id, counts FROM run_ends WHERE name_id = \(name.rawValue) AND part = \(part)
      AND outcome = \(outcome.rawValue) AND word = \(word)
      """
    ).map { (try $0.raw("id"), try $0["counts"]) }
  }

  fileprivate func heldOrMadeEnd(
    of name: RunNameID, part: String, outcome: RunOutcome, word: String, counts: Bool
  ) throws -> RunEndID {
    RunEndID(
      rawValue: try db.insert(
        """
        INSERT INTO run_ends (name_id, part, outcome, word, counts)
        VALUES (\(name.rawValue), \(part), \(outcome.rawValue), \(word), \(counts))
        ON CONFLICT DO UPDATE SET counts = MAX(counts, excluded.counts)
        """))
  }
}
