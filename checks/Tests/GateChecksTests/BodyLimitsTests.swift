import Testing

@testable import GateChecks

private func said(_ test: String, at path: String = "server/Tests/AcceptanceTests/A.swift")
  -> [Finding]
{
  limitsNoTestMeets([
    RepositoryFile(
      path: "server/Sources/HTTP/Registration.swift",
      text: """
        import Domain
        /// A registration's body.
        let registrationLimitBytes = 4 << 20
        func f() { let ofACallLimitBytes = 1 }
        """),
    RepositoryFile(path: path, text: test),
  ])
}

@Test func aLimitThatNoAcceptanceTestUsesIsRefused() {
  let unmet = said("@Test func a() {}")
  #expect(unmet.map(\.place) == ["server/Sources/HTTP/Registration.swift:3"])
  #expect(
    unmet.first?.message.contains("registrationLimitBytes is used by no test in") == true,
    "\(unmet)")
  // named, and used by nothing
  #expect(said("/// registrationLimitBytes\nlet registrationLimitBytes = 1").count == 1)
  // in a relation of numbers alone, which sends nothing
  let used = "@Test func a() { send(count: registrationLimitBytes + 1) }"
  #expect(said(used, at: "server/Tests/HTTPTests/A.swift").count == 1)
  #expect(said(used) == [])
}

@Test func aFolderThatDeclaresNoLimitIsRefused() {
  let nothing = limitsNoTestMeets([RepositoryFile(path: "server/Sources/HTTP/A.swift", text: "")])
  #expect(nothing.map(\.place) == ["server/Sources/HTTP/"])
}
