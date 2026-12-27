import Budget
import HTTPTypes
import Symbolicate
import Testing

@testable import HTTP

/// The mapping whose upload `identify` refuses, as the release step's curl prints the refusal.
private func refusal(ofMapping lines: String) throws -> APIError? {
  try refusal(ofMapping: Array(lines.utf8))
}

private func refusal(ofMapping lines: [UInt8]) throws -> APIError? {
  let mapping = Array("# pg_map_id: 5cb7\n".utf8) + lines
  do throws(UploadRefusal) {
    _ = try identify(mapping, sharing: maxBytes)
    return nil
  } catch {
    return APIError(error)
  }
}

@Test func aBrokenMappingsRefusalSaysTheLineWhatIsWrongThereAndWhatToDo() throws {
  let end =
    ". R8 writes no such line, so the file was cut or changed after the build: upload the mapping.txt that the build "
    + "wrote, whole"
  for (lines, words) in [
    (
      "    void m() -> a\n",
      #"line 2 is a class's member, as it is indented, and no class stands before it; the line is "    void m() -> a""#
    ),
    (
      "A -> a:\n<!DOCTYPE html>\n",
      #"line 3 is not indented, and is no class: `original -> obfuscated:`; the line is "<!DOCTYPE html>""#
    ),
    (
      "A -> a:\n    1:1:void m(int",
      #"line 3 is indented, and is neither a field nor a method of a class: `type name -> obfuscated`, or "#
        + #"`start:end:type name(arguments):start:end -> obfuscated`; the line is "    1:1:void m(int""#
    ),
    (
      String(repeating: "é", count: 500),
      "line 2 is not indented, and is no class: `original -> obfuscated:`; the line is \""
        + String(repeating: "é", count: 100) + "\"+800_bytes"
    ),
  ] {
    let refused = try #require(try refusal(ofMapping: lines))
    #expect(refused.status == .badRequest)
    #expect(refused.detail == "the R8 mapping is broken: \(words)\(end)")
  }
}

/// What is left out is counted in the file's bytes, of which one that is no UTF-8 is three of the text that is quoted.
@Test func aBrokenLineOfNoUTF8SaysHowManyOfTheFilesBytesItLeavesOut() throws {
  let refused = try #require(try refusal(ofMapping: [UInt8](repeating: 0xFF, count: 100)))
  let quoted = String(repeating: "\u{FFFD}", count: 66)
  #expect(
    refused.detail.hasPrefix(
      "the R8 mapping is broken: line 2 is not UTF-8; the line is \"\(quoted)\"+34_bytes. R8 writes"
    ),
    "\(refused.detail)")
}

@Test func anUploadTooLargeForTheServerIsWordedApartFromACraftedOne() {
  #expect(
    APIError(UploadRefusal.tooLarge(bytes: symbolFileLimitBytes, sharing: maxBytes)).detail
      == "the symbol file is 100663296 bytes, and takes with what is made of it more than the 536870912 bytes the "
      + "server may hold: uploading it again changes nothing, and only a server whose maxBytes "
      + "(server/Sources/Budget/WorkBudget.swift) is raised takes it")
  let spent = TooMuchWork(resource: .steps, limit: 5)
  #expect(
    APIError(UploadRefusal.tooMuchWork(spent)).detail
      == "the symbol file costs more to read than a symbol file of its size (\(spent)): it is corrupt or crafted; "
      + "upload the file the build wrote")
}

/// The answer of a file near the limit has both numbers, and that of one below the share has no word of it.
@Test func anUploadIsToldOfTheLimitPastItsShareAlone() throws {
  let share = symbolFileLimitBytes / 100 * percentNearLimit
  #expect(nearLimit(bytes: share) == nil)
  let told = try #require(nearLimit(bytes: share + 1))
  #expect(told.contains("\(share + 1) bytes of the \(symbolFileLimitBytes)"), "\(told)")
  func answer(_ bytes: Int) -> String {
    String(
      decoding: encoded(SymbolFileAnswer(symbolFiles: [], nearLimit: nearLimit(bytes: bytes))),
      as: UTF8.self)
  }
  #expect(answer(share) == #"{"symbol_files":[]}"#)
  #expect(answer(symbolFileLimitBytes).contains(#""near_limit":"the symbol file is stored"#))
}

/// A mapping's look takes two steps for each byte at the most (`aMappingsLookTakesAtMostTwoStepsForEachByte`), and its id
/// the only bytes.
@Test func theLargestMappingIsWithinTheStepsOfItsLook() {
  let budget = WorkBudget(readingHeld: symbolFileLimitBytes, sharing: maxBytes)
  #expect(2 * symbolFileLimitBytes <= budget.stepsLimit)
  #expect(budget.bytesLimit > 1_024)
}
