public import Foundation
import ProcessRunner

/// Writes the program `text` to `file`, for a test to run. A child writes it: a file this process has open for writing is open
/// in each child another test starts at that moment too, until that child's exec, and Linux runs no program that is open for
/// writing ("Text file busy").
public func writeProgram(_ text: String, to file: URL) throws {
  _ = try answer(
    ["sh", "-c", #"printf '%s' "$1" >"$2" && chmod 755 "$2""#, "sh", text, file.path])
}
