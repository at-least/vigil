# vigil

NEXT.md says what vigil is being made into, with the forms on the wire and in the database that every change of the
server and the SDKs is written to: read it before server/SPEC.md. server/SPEC.md is the design of what main does today, and
DESIGN.md an app's and a server's setup, both for agents; README.md is for people. This file
holds only what the maintainer's global ~/.claude/CLAUDE.md asks of every repo. boss, a Linux
worker (both Debian 13) and the mini (a Mac) are the maintainer's machines that this file names: on others, read Linux for
a worker and macOS for the mini, and run a command there without the `on-worker` or `on-mini` before it.

## The gate's runs

README.md (Running it) says what runs the gate, when and where. What failed on GitHub's machine (Linux), with the run's
address, is a note on the commit: `git fetch origin '+refs/notes/*:refs/notes/*' && git notes --ref=gate-failed show <commit>`;
`gh run view <id> --log-failed` has the rest. macOS's `one-gate test --all` runs on main's tip in the night of whole gates on
the maintainer's machines, whose message tells the maintainer what failed. A change that needs the Mac's word before it is on main has it from
`on-mini one-gate test`, run from the checkout on boss. While the mini does not answer, one run of `one-gate test --all`
on GitHub's hosted Mac stands for it, where it ended with 0 on exactly the tree that lands. The run is of the workflow
`trial-macos.yml`, which lives in `.github/workflows/` on the branch `fleet/20261228-203351-6163` alone and is never merged: the
workflow runs at a push to a `fleet/**` branch, checks out the commit its `TESTED` names, and is given GitHub's token of
the run for `contents: read` alone, so it notes no pass and pushes nothing. To have the Mac's word for a commit, set
`TESTED` to it on that branch and push the branch; `gh run list --workflow trial-macos.yml` names the runs, and the step of a
run named `the commit and the tree that are tested` says whose tree it is. Parts that passed in several runs are not put
together to one. As it notes no pass, the mini's next night runs the whole gate on main all the same.

## Where a command runs

boss holds the checkout and gives work out: nothing is built, tested or gated there. A command on what the checkout holds,
committed or not, is run from it as `on-worker <command>`, on a Linux worker, or as `on-mini <command>`, on the mini
(dotfiles bin/on-machine): `on-worker one-gate test` before a commit. `fleet gate` runs a commit's whole gate.

## On macOS

What an agent runs by hand is done on a Linux worker, but for this, which is the mini's alone:

- The Swift SDK's acceptance and end-to-end tests: `on-mini one-gate test` builds MacAcceptanceTests, which macOS alone
  lists, with VigilSDK, and the iOS app by xcodegen (Homebrew) and Xcode; `theIOSAppsReleaseStepAndLaunchReachTheServer`
  runs that app in a simulator the gate makes for the run and deletes after it. A test that needs neither the Swift SDK nor
  a simulator is Linux's, in AcceptanceTests, or in AndroidEndToEndTests where it runs an Android emulator.
- That the server and its tests build with macOS's Foundation: `on-mini one-gate test` builds them all there, and of the
  server's own tests runs none but OutboundTests, whose client sends by Network.framework there.
- The Swift SDK: `on-mini one-gate test` builds the root `Package.swift`, which an app and a server take their SDKs by, and
  runs `sdk/swift`'s tests.
- What the servers' SDK does on macOS, where it has code that Linux does not compile and sends by Network.framework:
  `on-mini one-gate test` builds `sdk/swift-server` and runs its tests there, as `on-worker one-gate test` does on a
  Linux worker.
- The reference answers of Apple's tools, which the server's `swift test` reads on any machine:
  `server/testdata/debuginfo/record-atos.sh` (atos; after a fixture is rebuilt or `record-llvm-symbolizer.sh` ran on
  a Linux worker) and `server/testdata/swiftdemangle/record-swift-demangle.sh` (swift-demangle; when the port moves to another
  Swift tag).
- The Mach-O fixtures of `server/testdata/debuginfo`: `src/names/build-macho.sh <out dir>` (names.dSYM),
  `src/swift/build.sh <out dir>` (SwiftApp.dSYM's DWARF file and SwiftAppNoDebug) and `src/swift-shapes/build.sh <out
  dir>` (SwiftShapes.dSYM's DWARF file), run from a path that names no account; the scripts print the debug ids the
  tests name.

Each is run from the checkout on boss as `on-mini <command>`, on what that checkout holds. What a
script writes lies in the mini's worktree, `~/.cache/on-mini/vigil`, until the next run: fetch it with scp before then.
