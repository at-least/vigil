# vigil

Agents write this project entirely. It is fully optimized for agent vibe
coding and debugging.

This README is the only file written for people. Everything else — code,
comments, DESIGN.md, RUNBOOK.md, server/SPEC.md — is written for agents: whatever code can
express is code, and comments hold only what code cannot express.

## What it is

vigil tells a coding agent what a project's apps and servers did in
production, so it can find what broke, fix it, see whether the fix held and see
where to improve next. Only agents read it: you open a Claude Code session, and
its agent pulls from vigil through MCP or the CLI. vigil pushes
nothing, runs no agent of its own and has no page.

A project is one codebase: its iOS and Android apps and its servers, however
many machines they run on, all report to one vigil. Apps carry vigil's
own SDK (`sdk/android`, `sdk/swift`), which sends the platform's own reports
of a crash, a hang or a kill (Android's exit records, iOS's MetricKit), each
error the app logs with where it was logged, and operations: a named piece of
work (a purchase, a sign-in) with its outcome and duration. An app's log lines
stay on the device, and are sent with a problem they came before, or as its user
writes to support.
An app says that second sending beside the button that opens the support mail, in
Traditional Chinese by this sentence: 「開啟這封信時，App 會把這支裝置上最近的使用紀錄傳給我們，用來查明問題。」
("As this mail opens, the app sends us the latest records of its use on this device, to
find out what went wrong."). How long they are kept stands in the app's privacy policy.
Servers carry the servers' SDK (`sdk/swift-server`), which sends the same vigil
every request with how it ended, and each error they log with the lines of its
request before it, and a request an app makes carries its trace, so the app's
failure and the server's error of that request read as one. Each SDK is taken by this repository's git URL at a tag; a server
also enables the package trait `Server`, which is off by default, so that an app
gets none of the packages the servers' SDK takes (DESIGN.md has the lines).

An app sends every operation and every problem, and a server every request and
every error, which vigil stores and counts. Three of its answers (`report`,
`groups` of one group and `trace`) show the problems; none shows the operations,
the requests or the counts yet. A problem (a crash, an error, an app's failed
operation) comes with the lines that led to it.
That keeps a whole cluster in one SQLite file. A project also stores no more
than a set amount in a day, whatever sends to it: past that everything is
still counted, and `vigil status` says since when and what to lower.

After each release vigil compares it with the releases before and opens a
finding for whatever got worse: a new or returning crash or error, a higher
crash, error or failure rate, an operation that got slower or is used less.
Once a day it also opens a few for problems no finding names yet, so a project
just connected gives an agent work from its first day. An agent reads the
finding, fixes the code and names the fix commit; vigil closes the finding
only after a release brings that commit and the problem is gone, or its rate is
back down.

The code is at github.com/at-least/vigil, under the MIT License. No SDK,
service or wire format of Sentry's is used; the open-source code vigil's
symbolication is ported from is listed in THIRD_PARTY_NOTICES.md.

## How it fits together

```
a deploy ────► verification (the new release vs the ones before)
                    │ enough evidence, or its deadline
                    ▼
                verdict ── pass / regressed / inconclusive
                    │ regressed
                    ▼
                finding ──► an agent reads the brief, fixes the code,
                    ▲         names the fix commit
                    │ the problem stayed away
                    └──── the release holding the fix commit is deployed
```

```
Android apps (vigil SDK)   ──every operation and problem─────┐
iOS apps (vigil SDK)       ──every operation and problem─────┤
servers (vigil SDK)        ──every request and error─────────┼──► vigil ──► SQLite, files
release and deploy steps       ──symbol files, commits───────────┘        ▲
                                                                          │ status, findings, briefs, queries
                                               an agent in a Claude Code session (MCP or the CLI)
```

The SPEC (server/SPEC.md) is the design both of these come from, including the
parts its build order has not reached yet.

## Running it

`one-gate test --all` is the whole gate: it runs every step its system can, and a
run that passes names those it left to the other system, Linux or macOS. `one-gate` is
OneGate's command (github.com/at-least/one-gate, whose README installs it), which
runs what one-gate.json says. What it needs:

- On Linux, `one-gate test --all` runs in a container made from one-gate.Dockerfile
  for the run, which installs every package and tool the steps run (Swift, the
  JDK, the Android SDK with its NDK, emulator and system image) and is given
  the machine's KVM for the emulator; `one-gate test` runs the same steps on the
  machine, which needs what that file installs. Their first build fetches the
  server's packages, ktfmt and detekt, so they need the network.
- On macOS: Xcode, and xcodegen for the iOS app's end-to-end test.

The server is built and run on a Mac too, and its tests are run there by hand
(`swift test --package-path server --build-system native --skip MacAcceptanceTests`), but
for those that need Linux. `one-gate test` runs MacAcceptanceTests, with the simulator and
the app that they take. The gate holds on a Mac that the server builds with its tests, that the Swift SDK
reaches it and that the iOS app's end-to-end test passes. That the server's own tests
pass it holds on Linux, where the server runs in production.

one-gate.json has the checks and the steps in their order; `one-gate test <part>` runs one
part, and `one-gate test --step <part>/<step>` one step. The rules no compiler holds
(server/SPEC.md sections 7 and 8) are the package checks/. The gate stops at the first
format, build or rule check that fails; a failing test lets the other tests run, and
the last line names every step that failed. The test that runs the Android app on an
emulator is a step of its own, `android-end-to-end`, which begins once the server's
other tests have ended, as it leaves them too little of a small machine.

A pass is recorded for the tree of the files and the machine's system: `one-gate test --all`
on a tree that already passed says so and runs nothing. `one-gate test`, before each
commit, runs every check and only the test steps that have not passed for the files
they read, and records no pass of the tree. At a push to main Linux's `one-gate test --all`
runs on GitHub's machine (.github/workflows/gate.yml); macOS's runs on main's tip by
night, on a Mac of the maintainer's, who is told what failed. By hand it runs before a
release. `one-gate passed` says whether a commit passed on both systems, from the notes
those runs push on it.

`one-gate format` rewrites the layout of the Swift and, on Linux, the Kotlin.
The programs of checks/ run from the repository's root:

- `swift run --package-path checks --build-system native GenerateAPI` writes the
  APIs' generated code anew, from sdk/swift/Schema.
- `swift run --package-path checks --build-system native ReleaseSmoke` builds the
  server's binary, for a Debian 13 server, and starts it once; with `--in-debian`
  after it, it also runs it alone in a bare Debian 13 container.

Deployment and operations are RUNBOOK.md, an app's and a server's setup DESIGN.md, and the
server's design server/SPEC.md. All three are for agents.
