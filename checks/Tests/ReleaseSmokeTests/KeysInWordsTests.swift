import Foundation
import ProcessRunner
import TestFolder
import Testing

@testable import ReleaseSmoke

/// A server and a curl that answer the smoke as it wants, each of which writes down the words of every process there is,
/// as Linux has them, each word ended by a zero byte. A word is any bytes, a file's name that is no UTF-8 too: the `cat` that
/// reads them has one such word itself, of a file that is not there.
/// `$1` is the folder both are made in, and the key and the token they give hold `$2`, made for the run, as another
/// process may name whatever is written here. `$3` is what its status runs.
private let making = """
  cat >"$1/noted" <<'END'
  cat /proc/self/cmdline /proc/[0-9]*/cmdline "$(printf 'no-UTF-8-\\377')" 2>/dev/null | tr '\\0' ' ' >>"${0%/*}/words"
  END
  printf '%s\\n' "$3" >"$1/status"
  printf '#!/bin/sh\\nsecret=%s\\n' "$2" >"$1/vigil"
  cat >>"$1/vigil" <<'END'
  . "${0%/*}/noted"
  case "$*" in
  version) echo "vigil test" ;;
  init) : >"$DATABASE_PATH"; chmod 640 "$DATABASE_PATH" ;;
  "project create android") echo "created android, ingest key key-$secret" ;;
  "token create release-smoke") echo "token release-smoke (agent): token-$secret" ;;
  status) . "${0%/*}/status" ;;
  serve)
    echo '{"level":"info","msg":"serve: listening","port":9003,"version":"test"}'
    echo '{"level":"info","msg":"ingest: batch stored","reports":1}'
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

/// An answer of `vigil status` as the server writes one once it holds the smoke's batch, as a shell prints it.
private let goodStatus = """
  cat <<'END'
  status; newest_release is the one that a batch or a release step named first last, and last_heard when the service's newest batch arrived
  services: project service newest_release(untrusted) last_heard
  android android "deploy-check (test)" 2026-12-26T18:43:00Z
  END
  """

/// Runs the smoke in `folder` with those two, whose status runs `status`. This process's PATH has them first from then on.
private func smoke(
  in folder: URL, secret: String, status: String, timeToRun: Duration = programTimeBound
) throws {
  try run(
    ["bash", "-c", making, "bash", folder.path, secret, status], output: .ofThisProcess,
    errors: .ofThisProcess)
  let path = try #require(ProcessInfo.processInfo.environment["PATH"])
  unsafe setenv("PATH", "\(folder.path):\(path)", 1)
  try smoke(
    Box(
      here: folder.appending(path: "vigil").path, data: folder.path, unit: "", timeToRun: timeToRun),
    version: "test",
    journal: Journal(path: folder.appending(path: "journal").path),
    errors: folder.appending(path: "stderr").path)
}

#if os(Linux)
  private let isLinux = true
#else
  private let isLinux = false
#endif

private let whyLinuxAlone: Comment =
  "the smoke is of a Linux binary, and asks GNU's stat what no other answers"

/// Its warning stands on its errors, which are no part of the answer. One that fails, or that answers something else, is
/// named, with all that it said and how it ended.
@Test(.enabled(if: isLinux, whyLinuxAlone))
func aWarningDoesNotSpoilTheStatusAndAStatusThatIsNoneIsToldWhole() async {
  // in a process of its own, as its PATH is the whole process's
  await #expect(processExitsWith: .success) {
    do {
      try withFolder {
        try smoke(in: $0, secret: "x", status: "echo 'a warning' >&2\n\(goodStatus)")
      }
      let release = #"android android "deploy-check (test)" -"#
      for (first, end) in [(release, 3), ("status; of a server without the batch", 0)] {
        let refused = try withFolder { folder in
          #expect(throws: Refused.self) {
            try smoke(
              in: folder, secret: "x", status: "echo why >&2; echo '\(first)'; echo ok; exit \(end)"
            )
          }
        }
        #expect(
          refused?.description
            == """
            vigil status, the binary's own HTTP client, is to end with exit status 0 and an answer that has the release of the batch sent before, a line that begins android android "deploy-check (test)"\u{20}
            Its errors: why
            Its answer: \(first)
            ok
            It ended with exit status \(end)
            """)
      }
    } catch {
      Issue.record(
        """
        smoke(in:secret:status:), over stand-ins in a folder made for it: wanted no error for a status that has the batch, \
        whatever stands on its errors, and Refused for one that is none, came \(error)
        """)
    }
  }
}

/// As of the other commands in aCommandThatIsStoppedPastItsBoundIsSaidWithNoArgumentOfACall. The bound is `init`'s too, which
/// ends at once.
@Test(.enabled(if: isLinux, whyLinuxAlone))
func aStatusThatIsStoppedPastItsBoundIsSaidWithNoArgumentOfACall() async {
  await #expect(processExitsWith: .success) {
    do {
      let refused = try withFolder { folder in
        #expect(throws: Refused.self) {
          try smoke(
            in: folder, secret: "x", status: "echo status; exec sleep 600", timeToRun: .seconds(5))
        }
      }
      let end = Stop(after: .seconds(5), isKilled: false).whatHappened
      let said = try #require(refused).description
      #expect(said.hasSuffix("Its answer: status\nIt ended with \(end)"), "\(said)")
    } catch {
      Issue.record(
        """
        smoke(in:secret:status:), over stand-ins in a folder made for it, with a status that runs past its bound: \
        wanted Refused, came \(error)
        """)
    }
  }
}

@Test(.enabled(if: isLinux, whyLinuxAlone))
func theSmokesKeyAndTokenAreInNoProgramsWords() async throws {
  // in a process of its own, as its PATH is the whole process's
  await #expect(processExitsWith: .success) {
    // an error that leaves this closure ends the process by a trap, which says nothing of what was refused
    do {
      try withFolder { folder in
        let secret = UUID().uuidString
        try smoke(
          in: folder, secret: secret,
          status: goodStatus + "\n" + #"echo "asked with $VIGIL_TOKEN" >>"${0%/*}/asked""#)
        func read(_ name: String) throws -> String {
          // what is no UTF-8 is read as U+FFFD, and the secret is ASCII
          String(decoding: try Data(contentsOf: folder.appending(path: name)), as: UTF8.self)
        }
        let words = try read("words")
        #expect(words.contains("no-UTF-8-\u{FFFD}"))
        #expect(words.contains("vigil status"))
        #expect(words.contains("/v1/SendBatch"))
        let holding = words.split(separator: " ").filter { $0.contains(secret) }
        #expect(holding.isEmpty, "\(holding)")
        #expect(
          try read("asked")
            == "Authorization: Bearer key-\(secret)\nasked with token-\(secret)\n")
      }
    } catch {
      Issue.record(
        """
        smoke(in:secret:status:), over stand-ins in a folder made for it, then a read of what they wrote down: \
        wanted no error, came \(error)
        """)
    }
  }
}

/// RUNBOOK.md's deploy check is sent to a server by the server's own tests, so the smoke's batch is one that it takes, and its
/// path one that it has, as long as they are the page's.
@Test func theSmokesBatchIsTheRunbooksDeployCheck() throws {
  let checkout = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../..").standardizedFileURL
  let page = try String(contentsOf: checkout.appending(path: "RUNBOOK.md"), encoding: .utf8)
  let call = try #require(
    page.firstMatch(of: /curl -X POST https:\/\/[^\/]+(\/\S+) \\\n.*\\\n +-d '([^']+)'/)?.output)
  #expect(String(call.1) == batchPath)
  /// Its JSON with the keys in order and the times and the batch's id, which each sender makes, left out.
  func sameEachTime(_ batch: String) throws -> String {
    let made = batch.replacing(/"batchID":"[^"]+"/, with: #""batchID":"""#)
      .replacing(/"(sentAt|startedAt|at)":[0-9]+/) { "\"\($0.output.1)\":0" }
    let value = try JSONSerialization.jsonObject(with: Data(made.utf8))
    return String(
      decoding: try JSONSerialization.data(withJSONObject: value, options: .sortedKeys),
      as: UTF8.self)
  }
  let theirs = String(call.2).replacing("<now in ms>", with: "1").replacing(
    "<vigil version>", with: "test")
  #expect(try sameEachTime(deployCheckBatch(version: "test")) == sameEachTime(theirs))
}
