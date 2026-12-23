import Foundation
import Testing
import VigilHarness

/// A tool's answer as its reader takes it: the head line, each table's records by the names its first line gives, and
/// the call that reads on.
struct Lines {
  struct Table {
    var name: String
    var fields: [String]
    /// Each record's values in the fields' order, a quoted one as the text it quotes.
    var records: [[String]]

    /// The records' values of `field`, one marked as a client's by its bare name.
    func values(_ field: String) throws -> [String] {
      guard let place = place(of: field) else {
        throw HarnessError(description: "the table \(name) has no field \(field): \(fields)")
      }
      return records.map { $0[place] }
    }

    func place(of field: String) -> Int? {
      fields.firstIndex { $0 == field || $0 == "\(field)(untrusted)" }
    }
  }
  /// A table's record, read by its fields' names.
  struct Record {
    var table: Table
    var values: [String]

    /// The field's value, nil for `-`, and an error of a field the table has not.
    func value(_ field: String) throws -> String? {
      guard let place = table.place(of: field) else {
        throw HarnessError(
          description: "the table \(table.name) has no field \(field): \(table.fields)")
      }
      return values[place] == "-" ? nil : values[place]
    }
  }
  var head: String
  var tables: [Table]
  /// The calls that read on, of the last lines.
  var next: [String]

  /// Reads an answer, whose every record must hold as many fields as its table names; the last field takes the rest of
  /// the line where it is the server's sentence.
  init(_ text: String) throws {
    var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    if lines.last?.isEmpty == true {
      lines.removeLast()
    }
    guard let head = lines.first else { throw HarnessError(description: "an answer of no line") }
    self.head = head
    tables = []
    next = []
    for line in lines.dropFirst() {
      if line.hasPrefix("next: ") {
        next.append(String(line.dropFirst("next: ".count)))
      } else if let colon = line.firstRange(of: ": "),
        line[..<colon.lowerBound].allSatisfy({ $0.isLetter || $0 == "_" })
      {
        tables.append(
          Table(
            name: String(line[..<colon.lowerBound]),
            fields: line[colon.upperBound...].split(separator: " ").map(String.init), records: []))
      } else {
        guard let table = tables.last else {
          throw HarnessError(description: "a record before any table: \(line)\n\(text)")
        }
        let values = readFields(line, count: table.fields.count)
        guard values.count == table.fields.count else {
          throw HarnessError(
            description:
              "\(values.count) fields where \(table.name) names \(table.fields.count): \(line)\n\(text)"
          )
        }
        tables[tables.count - 1].records.append(values)
      }
    }
  }

  /// The records of the table `name`, none when the answer has no such table.
  func records(_ name: String) -> [Record] {
    guard let table = tables.first(where: { $0.name == name }) else { return [] }
    return table.records.map { Record(table: table, values: $0) }
  }
}

/// The fields of a record's line: a space ends one unless a quote is open, and the last of `count` takes the rest.
private func readFields(_ line: String, count: Int) -> [String] {
  var fields: [String] = []
  var field = ""
  var isQuoted = false
  var isEscaped = false
  for scalar in line.unicodeScalars {
    if scalar == " ", !isQuoted, fields.count < count - 1 {
      fields.append(field)
      field = ""
      continue
    }
    field.unicodeScalars.append(scalar)
    if isEscaped {
      isEscaped = false
    } else if scalar == "\\", isQuoted {
      isEscaped = true
    } else if scalar == "\"" {
      isQuoted.toggle()
    }
  }
  return (fields + [field]).map(unquoted)
}

/// The text a field of one quoted string holds; another field as it stands.
private func unquoted(_ field: String) -> String {
  guard field.hasPrefix("\""), field.hasSuffix("\""), field.unicodeScalars.count > 1 else {
    return field
  }
  var text = String.UnicodeScalarView()
  var isEscaped = false
  for scalar in field.unicodeScalars.dropFirst().dropLast() {
    if isEscaped {
      text.append(scalar == "n" ? "\n" : scalar)
      isEscaped = false
    } else if scalar == "\\" {
      isEscaped = true
    } else if scalar == "\"" {
      return field
    } else {
      text.append(scalar)
    }
  }
  return String(text)
}

/// Calls a tool through the CLI and reads its answer.
func lines(_ server: Server, token: String, _ arguments: [String]) async throws -> Lines {
  let run = try await server.run(arguments, environment: ["VIGIL_TOKEN=\(token)"])
  guard run.end == .exited(0) else {
    throw HarnessError(description: "\(arguments): \(run.end) \(run.stdout) \(run.stderr)")
  }
  return try Lines(run.stdout)
}

extension [Lines.Record] {
  /// Each record's value of `field`, nil for `-`.
  func values(_ field: String) throws -> [String?] {
    try map { try $0.value(field) }
  }
}
