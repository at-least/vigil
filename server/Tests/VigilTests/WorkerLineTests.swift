import Domain
import Foundation
import Ingest
import Testing
import VigilWire

@testable import Journal
@testable import Symbolicate
@testable import vigil

/// What a report of `files` crafted symbol files leaves of each kind: each with an id as long as any read, and words of
/// control characters, which JSON writes in six bytes each.
private func report(of files: Int) -> SymbolicatedReport {
  let words = String(repeating: "\u{1}", count: 5_000)
  let ids = (0..<files).map {
    let number = String($0)
    return DebugID(
      kind: .r8Mapping, id: String(repeating: "f", count: 128 - number.count) + number)
  }
  return SymbolicatedReport(
    resolved: Resolved(outcome: .crash, unreadTrace: nil, exceptions: []),
    unreadableFiles: ids.map { UnreadableFile(file: $0, reason: words) },
    refusedNames: ids.map {
      RefusedNames(file: $0, first: words, why: "takes more work than a name's budget")
    })
}

private func line(_ read: SymbolicatedReport) throws -> Data {
  try written(
    stamped(
      Symbolicated(ReportID(rawValue: .max), read, kept: kept(read.resolved)),
      time: Date(timeIntervalSince1970: 0)))
}

private struct Listed: Decodable {
  var unreadable: [String]?
  var moreUnreadable: Int?
  var refused: [String]?
  var moreRefused: Int?

  enum CodingKeys: String, CodingKey {
    case unreadable = "unreadable_files"
    case moreUnreadable = "more_unreadable_files"
    case refused = "refused_names"
    case moreRefused = "more_refused_names"
  }
}

/// journald splits a line past 48 KiB, and its parts are no JSON.
@Test func theLongestLineOfAReportIsOneJournaldKeepsWhole() throws {
  let bytes = try line(report(of: 1_000))
  #expect(bytes.count < 48 << 10, "\(bytes.count) bytes")
  let listed = try JSONDecoder().decode(Listed.self, from: bytes)
  #expect(listed.unreadable?.count == 10)
  #expect(listed.moreUnreadable == 990)
  #expect(listed.refused?.count == 10)
  #expect(listed.moreRefused == 990)
  // though it is past where a line's texts are cut, each of its files keeps its id, its name's beginning and why
  #expect(listed.unreadable?.allSatisfy { $0.hasSuffix("?…") } == true, "\(listed)")
  #expect(listed.refused?.allSatisfy { $0.hasSuffix("work than a name's budget") } == true)
}

@Test func aLineThatListsEveryFileNamesNoMore() throws {
  let all = try JSONDecoder().decode(Listed.self, from: try line(report(of: 10)))
  #expect(all.unreadable?.count == 10)
  #expect(all.moreUnreadable == nil)
  #expect(all.refused?.count == 10)
  #expect(all.moreRefused == nil)
  let none = try JSONDecoder().decode(Listed.self, from: try line(report(of: 0)))
  #expect(none.unreadable == nil)
  #expect(none.refused == nil)
}
