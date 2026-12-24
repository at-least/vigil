import ProcessRunner

/// Refuses what ShellCheck finds in the scripts git lists in the testdata folders of `repository`, with its text;
/// answers how many it read. git is started with `environment`.
func shellCheckTestdata(of repository: String, environment: ProgramEnvironment) throws -> Int {
  let scripts = try answer(
    ["git", "ls-files", "server/testdata/*.sh", "sdk/testdata/*.sh"], in: repository,
    environment: environment
  ).split(separator: "\n").map(String.init)
  guard !scripts.isEmpty else {
    throw Refused(
      "git lists no script in server/testdata or sdk/testdata: delete this check, which reads none")
  }
  let (end, text) = try attempt(["shellcheck", "-x", "-P", "SCRIPTDIR"] + scripts, in: repository)
  guard end == .exited(0) else {
    throw Refused("\(text)\nshellcheck ended with \(end) over \(scripts.count) scripts")
  }
  return scripts.count
}
