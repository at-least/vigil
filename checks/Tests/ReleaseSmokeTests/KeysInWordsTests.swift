import Foundation
import ProcessRunner
import TestFolder
import Testing

@testable import ReleaseSmoke

/// A server and a curl that answer the smoke as it wants, each of which writes down the words of every process there is,
/// as Linux has them, each word ended by a zero byte.
/// Its status warns on its errors, which are no part of the answer that the smoke reads.
/// `$1` is the folder both are made in, and the key and the token they give hold `$2`, made for the run, as another
/// process may name whatever is written here.
private let making = """
  cat >"$1/noted" <<'END'
  cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\\0' ' ' >>"${0%/*}/words"
  END
  printf '#!/bin/sh\\nsecret=%s\\n' "$2" >"$1/vigil"
  cat >>"$1/vigil" <<'END'
  . "${0%/*}/noted"
  case "$*" in
  version) echo "vigil test" ;;
  init) : >"$DATABASE_PATH"; chmod 640 "$DATABASE_PATH" ;;
  "project create android") echo "created android, ingest key key-$secret" ;;
  "token create release-smoke") echo "token release-smoke (agent): token-$secret" ;;
  status) echo "a warning" >&2; echo status; echo ok; echo "asked with $VIGIL_TOKEN" >>"${0%/*}/asked" ;;
  serve)
    echo '{"level":"info","msg":"serve: listening","port":9003,"version":"test"}'
    echo '{"level":"info","msg":"ingest: stored","reports":1}'
    trap 'exit 0' TERM
    while :; do sleep 0.1; done
    ;;
  esac
  END
  cat >"$1/curl" <<'END'
  #!/bin/sh
  . "${0%/*}/noted"
  case "$*" in
  */health) echo ok, ;;
  */v1/batches*) printf 400 ;;
  *"-H @-"*) cat >>"${0%/*}/asked"; printf 200 ;;
  *) printf 200 ;;
  esac
  END
  chmod 755 "$1/vigil" "$1/curl"
  """

#if os(Linux)
  private let isLinux = true
#else
  private let isLinux = false
#endif

@Test(
  .enabled(if: isLinux, "the smoke is of a Linux binary, and asks GNU's stat what no other answers")
)
func theSmokesKeyAndTokenAreInNoProgramsWords() async throws {
  // in a process of its own, as its PATH is the whole process's
  await #expect(processExitsWith: .success) {
    // an error that leaves this closure ends the process by a trap, which says nothing of what was refused
    do {
      try withFolder { folder in
        let secret = UUID().uuidString
        try run(
          ["bash", "-c", making, "bash", folder.path, secret], output: .ofThisProcess,
          errors: .ofThisProcess)
        let path = try #require(ProcessInfo.processInfo.environment["PATH"])
        unsafe setenv("PATH", "\(folder.path):\(path)", 1)
        try smoke(
          Box(here: folder.appending(path: "vigil").path, data: folder.path, unit: ""),
          version: "test",
          journal: Journal(path: folder.appending(path: "journal").path),
          errors: folder.appending(path: "stderr").path)
        func read(_ name: String) throws -> String {
          try String(contentsOf: folder.appending(path: name), encoding: .utf8)
        }
        let words = try read("words")
        #expect(words.contains("vigil status"))
        #expect(words.contains("/v1/SendRecords"))
        let holding = words.split(separator: " ").filter { $0.contains(secret) }
        #expect(holding.isEmpty, "\(holding)")
        #expect(
          try read("asked")
            == "Authorization: Bearer key-\(secret)\nasked with token-\(secret)\n")
      }
    } catch {
      Issue.record("\(error)")
    }
  }
}
