import Foundation
import ProcessRunner

/// `swift run --package-path checks --build-system native ReleaseSmoke [--in-debian]`, from the repository's root:
/// builds bin/vigil-linux-amd64, the binary the box runs, then starts it once here, and with `--in-debian` then alone
/// in a bare Debian 13 container too, which RUNBOOK.md asks before the binary is copied to the box. No step of the
/// gate, which builds the debug configuration alone: a release build after a change takes 20 s to 4 minutes.
@main struct ReleaseSmoke {
  static func main() {
    let words = Array(CommandLine.arguments.dropFirst())
    guard words.isEmpty || words == ["--in-debian"] else {
      print(
        "ReleaseSmoke takes no word, or --in-debian, and was given \(words.joined(separator: " "))")
      exit(2)
    }
    do {
      try run(["scripts/release-build.sh"], output: .ofThisProcess, errors: .ofThisProcess)
      try releaseSmoke(inDebian: false)
      if words.isEmpty {
        print("release-smoke: not run in a bare Debian 13 container, which --in-debian adds")
      } else {
        try releaseSmoke(inDebian: true)
      }
      // a signal that came as the container was removed stopped nothing: the command after this one, as the copy to the
      // box, is not to run
      try refuseIfInterrupted()
    } catch {
      print("ReleaseSmoke: \(error)")
      exit(1)
    }
  }
}
