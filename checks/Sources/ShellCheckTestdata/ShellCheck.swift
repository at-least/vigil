import ListedFiles
import ProcessRunner

/// Refuses what ShellCheck finds in the scripts of the testdata folders of `repository` that git has or that are not added
/// yet, with its text; answers how many it read. git is started with `environment`.
func shellCheckTestdata(of repository: String, environment: ProgramEnvironment) throws -> Int {
  let scripts = try listedFiles(
    in: repository, matching: ["server/testdata/*.sh", "sdk/testdata/*.sh"],
    environment: environment
  ).map(\.path)
  guard !scripts.isEmpty else {
    throw Refused(
      "git lists no script in server/testdata or sdk/testdata: delete this check, which reads none")
  }
  let (end, log) = try attemptInOneLog(
    ["shellcheck", "-x", "-P", "SCRIPTDIR"] + scripts, in: repository)
  guard end == .exited(0) else {
    throw Refused("\(log)\nshellcheck over \(scripts.count) scripts ended with \(end)")
  }
  return scripts.count
}
