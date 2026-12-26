public import Domain

/// The most bytes of a query's answer (a guess, measured on no app): past it rows are left out, and the head line says
/// which and how to read them.
public let maxAnswerBytes = 16 << 10

/// The most bytes shown of a client's text a column gives no bound of its own: a title, a version, a name.
public let maxFieldBytes = 200

/// What a tool answers: one head line, then tables, each a line that names its fields and one line a record with its
/// fields in that order, one space between two.
///
///     groups project=shop service=ios from=2026-12-22T08:00:00Z to=2026-12-23T08:00:00Z
///     groups: id outcome events title(untrusted)
///     3 crash 12 "java.lang.IllegalStateException: cart is gone"
///
/// A field with no value is `-`. A client's or an agent's text goes in a column `Column.untrusted` makes, which quotes
/// it, or in the head line by `Asked.untrusted`; the server's own is a word with no space, or the sentence that ends a
/// table's line.
public struct Answer: Sendable {
  private var head: String
  /// What the head line says after what was asked: no data, where a partial window starts, what was cut.
  private var remarks: [String] = []
  private var tables: [WrittenTable] = []

  /// An answer of `tool`, whose head line repeats what it was asked or is of.
  public init(_ tool: String, _ asked: [Asked] = []) {
    head = ([tool] + asked.map(\.written)).joined(separator: " ")
  }

  /// Adds words of the server's own to the head line.
  public mutating func remark(_ words: String) {
    remarks.append(oneLine(words))
  }

  /// Adds a table of `rows`, left out whole when there is none. `sentence` is the server's own words, which run to the
  /// line's end after the last column. `isCut` says that more rows follow the given ones. Where not every row is shown,
  /// `cut` words it for the head line, given how many are, and `next` is the call that reads on, the answer's last line.
  /// `keeping` of its first rows are cut only once no other table has a row left to cut. `spare` of its last rows are cut
  /// before every other table's rows but those that are spare too. `rest` says where what is cut of it is: once, after the
  /// last cut of the tables that say the same.
  public mutating func add<Row>(
    _ name: String, _ rows: [Row], _ columns: [Column<Row>],
    sentence: (name: String, words: (Row) -> String)? = nil, isCut: Bool = false, keeping: Int = 0,
    spare: Int = 0, cut: @escaping @Sendable (Int) -> String, rest: String? = nil,
    next: (@Sendable (Int) -> String)? = nil
  ) {
    guard !rows.isEmpty else { return }
    var names = columns.map { $0.isUntrusted ? "\($0.name)(untrusted)" : $0.name }
    if let sentence {
      names.append(sentence.name)
    }
    let written = rows.map { row in
      var fields = columns.map { $0.written(row) }
      if let sentence {
        fields.append(oneLine(sentence.words(row)))
      }
      return fields.joined(separator: " ")
    }
    var following: (@Sendable (Int) -> String)?
    if let next {
      following = { oneLine(next($0)) }
    }
    tables.append(
      WrittenTable(
        fields: "\(name): " + names.joined(separator: " "), rows: written, isCut: isCut,
        kept: min(keeping, written.count), needed: max(0, written.count - spare),
        cut: { oneLine(cut($0)) }, rest: rest.map(oneLine),
        next: following))
  }

  /// The answer as it is sent: its head line whole, and of the tables, in their order, the first rows that fit in
  /// `maxBytes` with it. The one exit of every tool's lines, so no character of any field is one a reader acts on.
  public func text(atMost maxBytes: Int) -> String {
    var shown = tables.map(\.rows.count)
    func written() -> String {
      let short = zip(tables, shown).filter { table, rows in
        table.isCut || rows < table.rows.count
      }
      let cuts = short.enumerated().map { place, one in
        let rest = one.0.rest
        // where the rest is, is said once, after the last cut that it holds of
        let isSaidLater = short.dropFirst(place + 1).contains { $0.0.rest == rest }
        return "cut: " + one.0.cut(one.1) + (rest.map { isSaidLater ? "" : "; " + $0 } ?? "")
      }
      // the first table cut is the one to read on in: the call after it leads to what a later one left out
      let next = short.lazy.compactMap { table, rows in table.next.map { "next: " + $0(rows) } }
        .prefix(1)
      let lines = zip(tables, shown).flatMap { table, rows in
        rows == 0 ? [] : [table.fields] + table.rows.prefix(rows)
      }
      return withoutActingCharacters(
        ([([head] + remarks + cuts).joined(separator: "; ")] + lines + next).joined(
          separator: "\n"))
    }
    // the last table's last rows go first, spare ones before any other: each goes whole, and what was cut is said again
    // of what is left
    for kept in [tables.map(\.needed), tables.map(\.kept), tables.map { _ in 0 }] {
      for table in tables.indices.reversed() {
        while shown[table] > kept[table] {
          let excess = written().utf8.count - maxBytes
          guard excess > 0 else { return written() }
          // as many rows as hold the excess, one at least
          var freed = 0
          while shown[table] > kept[table], freed < excess {
            shown[table] -= 1
            freed += tables[table].rows[shown[table]].utf8.count + 1
          }
        }
      }
    }
    return written()
  }
}

/// The answer of as many of a page's `count` first rows as `maxAnswerBytes` hold with the tables that name what those rows
/// share, one at least: tables of what every row shares would push each row out, and the page's next call would be the
/// same one again.
func fitting(_ count: Int, _ answer: (Int) -> Answer) -> String {
  func whole(_ rows: Int) -> String? {
    let text = answer(rows).text(atMost: .max)
    return text.utf8.count <= maxAnswerBytes ? text : nil
  }
  if let text = whole(count) { return text }
  var fits = 1
  var isPast = count
  while isPast - fits > 1 {
    let middle = (fits + isPast) / 2
    if whole(middle) == nil {
      isPast = middle
    } else {
      fits = middle
    }
  }
  return answer(fits).text(atMost: maxAnswerBytes)
}

/// A table as written, before the answer's bound.
private struct WrittenTable: Sendable {
  var fields: String
  var rows: [String]
  var isCut: Bool
  /// How many of its first rows go last.
  var kept: Int
  /// How many of its first rows are not spare.
  var needed: Int
  var cut: @Sendable (Int) -> String
  var rest: String?
  var next: (@Sendable (Int) -> String)?
}

/// One thing a head line repeats, as `name=value`.
public struct Asked: Sendable {
  let written: String

  /// The server's own word, `-` where there is none.
  public static func own(_ name: String, _ value: String?) -> Asked {
    Asked(written: "\(name)=\(word(value))")
  }

  /// A client's or an agent's text, `-` where there is none.
  public static func untrusted(_ name: String, _ text: String?) -> Asked {
    Asked(written: "\(name)(untrusted)=\(text.map { quoted($0, atMost: maxFieldBytes) } ?? "-")")
  }
}

/// A table's column: its name, whether a client or an agent wrote it, and a row's value in it.
public struct Column<Row> {
  let name: String
  let isUntrusted: Bool
  let written: (Row) -> String

  /// The server's own word: a number, a time, an id, a name it checked.
  public static func own(_ name: String, _ value: @escaping (Row) -> String?) -> Column {
    Column(name: name, isUntrusted: false) { word(value($0)) }
  }

  /// Several words of the server's own, a comma between two, those past `maxBytes` counted.
  public static func own(
    _ name: String, each words: @escaping (Row) -> [String], atMost maxBytes: Int
  ) -> Column {
    Column(name: name, isUntrusted: false) { list(words($0).map(word), atMost: maxBytes) }
  }

  /// A client's or an agent's text, quoted, at most `maxBytes` of it.
  public static func untrusted(
    _ name: String, atMost maxBytes: Int = maxFieldBytes, _ text: @escaping (Row) -> String?
  ) -> Column {
    Column(name: name, isUntrusted: true) { row in
      text(row).map { quoted($0, atMost: maxBytes) } ?? "-"
    }
  }

  /// Several texts of a client's, each quoted, a comma between two, those past `maxBytes` counted.
  public static func untrusted(
    _ name: String, each texts: @escaping (Row) -> [String], atMost maxBytes: Int
  ) -> Column {
    Column(name: name, isUntrusted: true) { row in
      list(texts(row).map { quoted($0, atMost: maxFieldBytes) }, atMost: maxBytes)
    }
  }

  /// A client's attributes, each `"key"="value"`, a comma between two, a value at most `maxValueBytes` of itself, and
  /// those past `maxBytes` counted.
  public static func untrusted(
    _ name: String, attributes: @escaping (Row) -> [Attribute], atMost maxBytes: Int,
    eachAtMost maxValueBytes: Int = maxFieldBytes
  ) -> Column {
    Column(name: name, isUntrusted: true) { row in
      list(
        attributes(row).map {
          quoted($0.key, atMost: maxFieldBytes) + "=" + quoted($0.value, atMost: maxValueBytes)
        }, atMost: maxBytes)
    }
  }
}

/// The first of `items` that `maxBytes` hold, one at least, a comma between two, then how many more there were; `-` for
/// none.
public func list(_ items: [String], atMost maxBytes: Int) -> String {
  var written: [String] = []
  var bytes = 0
  for item in items {
    bytes += item.utf8.count + 1
    guard written.isEmpty || bytes <= maxBytes else { break }
    written.append(item)
  }
  if written.count < items.count {
    written.append("+\(items.count - written.count)_more")
  }
  return written.isEmpty ? "-" : written.joined(separator: ",")
}

/// A word of the server's own, `-` for none. One that could not stand bare, as it is empty, is the dash itself, holds a
/// space, a quote or a line's end, or is past `maxFieldBytes`, is quoted as a client's text is: a mistake here ends no
/// field.
private func word(_ text: String?) -> String {
  guard let text else { return "-" }
  let isBare =
    !text.isEmpty && text != "-" && text.utf8.count <= maxFieldBytes
    && text.unicodeScalars.allSatisfy { $0 != "\"" && !$0.properties.isWhitespace }
  return isBare ? text : quoted(text, atMost: maxFieldBytes)
}

/// The server's own words on one line.
private func oneLine(_ words: String) -> String {
  String(String.UnicodeScalarView(words.unicodeScalars.map { $0 == "\n" ? " " : $0 }))
}

/// `text` as a quoted string: its quote and backslash behind a backslash, a line feed as `\n`, so it ends no field and
/// begins no line. Past `maxBytes` its first ones stand, whole characters, and after the closing quote how many bytes
/// were left out, with the `leftOut` that its caller had left out already. Read by scalar: a quote followed by a
/// combining mark, and a line feed after a carriage return, are one Character that equals neither.
public func quoted(_ text: String, atMost maxBytes: Int, leftOut: Int = 0) -> String {
  var written = "\""
  var bytes = 0
  for scalar in text.unicodeScalars {
    let width = scalar.utf8.count
    guard bytes + width <= maxBytes else {
      return written + "\"+\(text.utf8.count - bytes + leftOut)_bytes"
    }
    bytes += width
    switch scalar {
    case "\"": written += "\\\""
    case "\\": written += "\\\\"
    case "\n": written += "\\n"
    default: written.unicodeScalars.append(scalar)
    }
  }
  return written + (leftOut == 0 ? "\"" : "\"+\(leftOut)_bytes")
}
