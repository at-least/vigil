import Foundation
public import ProcessRunner

/// The variables that a test's git, and a program that starts one, begins with: `adding` over this process's own, with none
/// that git reads. A hook that runs the tests has set `GIT_DIR` or `GIT_INDEX_FILE`, by which an `add` and a `commit` in a
/// test's folder go to the hook's repository. The machine's settings are left out too, its hooks, signing and ignored files
/// among them, and its language, as a test may look for git's own words.
public func environmentOfATestsGit(adding: [String: String] = [:]) -> ProgramEnvironment {
  let own = [
    "LC_ALL": "C",
    "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
    // the machine's ignored files are read with no setting that names them
    "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.excludesFile",
    "GIT_CONFIG_VALUE_0": "/dev/null",
  ]
  // a name that is added and left out is left out
  let others = ProcessInfo.processInfo.environment.keys.filter {
    $0.hasPrefix("GIT_") && own[$0] == nil
  }
  return .ofThisProcess(adding: own.merging(adding) { _, added in added }, leavingOut: others)
}
