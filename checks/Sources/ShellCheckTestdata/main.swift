// Run from the repository's root: ShellCheck over the scripts that record server/testdata's answers and sdk/testdata's
// vectors, as OneGate's standard reads no testdata folder. Exits 1 when ShellCheck finds something.
import Foundation

do {
  print("ShellCheckTestdata: \(try shellCheckTestdata(of: ".")) scripts read, nothing found")
} catch {
  print("ShellCheckTestdata: \(error)")
  exit(1)
}
