# What vigil is being made into

For the agents who build it. server/SPEC.md says what main does today; this file says what is decided and not built yet, and the
forms that several changes share: the records on the wire, the tables, the keys of the counts. A change that builds a part
of it moves that part's reasons into server/SPEC.md and takes the part out here, so the two never say the same thing; the file is
gone when nothing is left. A change that finds a form wrong changes it here first, in a commit that lands before the
others use it.

## Decided

**The aim.** Apps and servers of a few projects of one person, on one small machine; the only readers are agents. From a
small answer they see what broke, for how many, since which release, where it is slow, and which flow goes wrong without an
error; and what a fix brought.

1. **Everything is counted whole; nothing is sampled.** Such projects make some tens of thousands of operations a day. So
   there is no rate, weight, origin, estimate, budget, nor a setting that a phone or a server fetches: they stood for sampling
   alone. Each run of an operation is kept as a row for some days, and counted by the hour.
2. **A thing to do is a problem, one for each cause.** It takes the place of a deploy's verdict, of the daily pass, of
   findings and of briefs, which told one fault in several places.
3. **An operation of an app ends as `ok`, `refused` or `failed`, with a word, as a server's flow does** (server/SPEC.md 5.4).
4. **One test of chance decides on more, on slower and on a fix**: whether an unchanged rate would divide the events so
   between the runs before and since. What it cannot decide is said to be too little to judge, and never to be good.
5. **"Before" is all earlier releases of the service in the last 7 days together**, without those in which this problem was
   open. Several releases in one day are then not compared with one hour of traffic, and a bad release is never the measure.
6. **An app's lines are sent before a problem, and where the person writes to support**, and no others.
7. **One command, `vigil`, is the agents' way in; MCP goes.** One way in is less to hold than two, and a command costs an
   agent nothing until it is run.
8. **A lost database is an error:** vigil ends, and the last copy goes back. What copied and doubted a lost one goes.
9. **The door stays**, with its bounds on slow and unended bodies: a proxy that took bodies whole would hold a flood in its
   own memory, beside every other site that it serves.
10. **Symbol files are read on the server**, one at a time in one bound of memory. Read where a build is made, they would ask
    for a program on every such machine, for a table format with versions, and for each build's archive at every mended reader.

## The records on the wire

OneRPC's schema of the apps' method as it is to stand in `sdk/swift/Schema/v1`. The two new methods stand beside today's until all three SDKs send
them; then `SendRecords`, `GetSettings`, `SendServerRecords` and `GetServerSettings` go with all types that they alone hold.
Types that are named and not written here stay as they are. An app's key takes the first method alone and a server's the
second, so a key taken out of an app can never write a server's record.

```swift
// Schema/v1, the apps'
enum SendBatch: SignedIn {
  struct Input {
    /// A lowercase UUID the SDK gives the batch when it seals it: a batch sent again is stored once.
    var batchID: String
    /// The sender's clock as it sends, set anew at each try: what the clock is wrong by is taken off every time in the batch.
    var sentAt: Date
    var launch: AppLaunch
    /// The launch's first batch: the server counts a launch by it. Sent at once at the start.
    var launchStart: Bool
    var records: [AppRecord]
  }
  /// Tells vigil's answer from a 200 of something in front of it.
  struct Output { var batchID: String }
}

struct AppLaunch {
  /// A lowercase UUID the SDK keeps for the install: the caller of every operation of the app.
  var installID: String
  var version: String
  var build: String
  var environment: Environment
  var osVersion: String
  var deviceModel: String
  var platform: Platform
  /// When the process started: the hour that the launch is counted in, however late its first batch comes.
  var startedAt: Date
}

enum AppRecord {
  case operation(AppOperation)
  case loggedError(AppError)
  case androidExit(AppExit)
  case metricKitDiagnostic(AppDiagnostic)
  /// The lines kept on the phone, sent as the person opens the mail to support. Alone in its batch.
  case lines(KeptLines)
  case dropped(Dropped)
}

struct AppOperation {
  var name: String
  var traceID: String
  var spanID: String
  var parentSpanID: String?
  var start: Date
  var durationMicroseconds: Int64
  var outcome: Outcome
  /// Nil of an `ok` that has no kinds, and of nothing else.
  var word: String?
  /// Of a failed one alone.
  var before: [LineBefore]
}

/// `ok`: who asked got what they asked for. `refused`: a rule said no. `failed`: we, or a service we need, could not.
enum Outcome: String { case ok, refused, failed }

/// Sent once a launch for each site.
struct AppError {
  var at: Date
  var severity: ErrorSeverity   // an app sends no `warn`
  var message: String
  var attributes: [Attribute]
  var count: Int
  var site: LogSite
  var traceID: String?
  var spanID: String?
  var before: [LineBefore]
}
struct AppExit {
  var exit: AndroidExit
  var before: [LineBefore]
}
struct AppDiagnostic {
  /// When the platform gave it to the app. The payload's own times are a day's bounds at the best.
  var at: Date
  var diagnostic: MetricKitDiagnostic
  var before: [LineBefore]
}

enum ErrorSeverity: String { case warn, error, fatal }

/// A line that counts nothing: it is there for who reads the problem. At most 50 of an app's, 20 of a server's.
struct LineBefore {
  var at: Date
  var severity: LogSeverity
  var message: String
  var attributes: [Attribute]
}
struct KeptLines {
  var at: Date
  var lines: [LineBefore]
  var leftOut: Int
}

/// What the SDK threw away, by what it was: a file too old, a queue that was full.
struct Dropped {
  var at: Date
  var what: DroppedKind
  var count: Int
}
enum DroppedKind: String { case batches, records, lines }
```

The second, the servers', stands in `sdk/swift/Schema/server-v1`, and the servers' SDK sends by it (server/SPEC.md 5.4).

What the server does with them, and why, is server/SPEC.md 6.7.

## The tables

The server has the tables that the two methods fill (server/Sources/Store/Schema.swift; server/SPEC.md 6.7 says why). No
database of this schema holds anybody's data yet, so no migration is written: the schema is changed where it stands, and a new
table has a name that none of today's has, as both are written until the last SDK has moved.

| Today's | What becomes of it |
|---|---|
| `projects`, `ingest_keys`, `api_tokens`, `release_debug_ids`, `batch_launches`, `symbol_files`, `symbolless_binaries`, `tool_days`, `instances`, `groups`, `reports` | stay |
| `services` | loses `settings` |
| `releases` | each commit gets its subject line; one that a problem or a symbol file names stays as long as that does |
| `release_installs` | no more rows for a release than decide that it is live, which the two methods do not say yet |
| `batches` | loses `is_timed`, as every id is kept as long as those of the two methods |
| `operations`, `operation_names`, `operation_minutes` | go: `runs`, `run_names` with `run_ends`, `run_hours` |
| `error_minutes`, `group_releases` | go: `group_hours` |
| `exposure_minutes` | goes: `launch_hours`, and a server's exposure is its runs |
| `project_days`, `service_days` | go: `sender_days` |
| `group_installs`, `group_shares`, `unsymbolicated_minutes` | go: counted of the rows of `reports` and `batch_launches` |
| `lines` | goes: a line stands with the report or the run it came before |
| `deploys` | goes: a release has the time since when it is live |
| `findings`, `finding_log` | go: `problems`, `problem_log` |

The new ones that are not built:

| Table | Key | Holds |
|---|---|---|
| `problems` | `id`; unique `project_id`, `cause` | `rule` (which opened it first), `state`, `opened_at`, `release_id`, `facts`. **One row for a cause for good**: one that comes back is opened again, with its history |
| `problem_log` | `id`, by `problem_id` | who, when, what: opened, marked, gone, back, noted |

- **Kept:** a problem, a name that one is of, and a release that a problem or a symbol file names, for as long as these stand.
- **An answer says where `(other)` stands in it**, and that a day stored counts alone.
- **How many people** a problem touched is counted of the rows (`caller`, `instance`), so of the last 30 days.

**A cause** is a text that vigil makes, one for each thing that can go wrong: `group:<id>`; `end:<name id>:<outcome>:<word>`,
over all parts, for `failed`, `more` and `repeated`; `slow:<name id>`; `restarted:<service id>:<host>`; `silent:<service id>:<host>`; `silent-flow:<name id>`;
`not-followed:<name id>:<flow>`. `more` of a group is the group's. Whichever rule finds it first opens it, and its answer tells what the others found.

## What opens a problem

As a batch arrives: a new group of a crash or an error. Once a minute: the ends of runs. Once an hour: the rest.

| Rule | Opens when |
|---|---|
| `crash`, `error` | a group is first met; a `warn` opens none by itself, only `more` does |
| `failed` | a flow ends `failed`, or with one of its `faults`, and no error of the same trace has a problem. Looked at a minute after the end, as the error may come in a later batch |
| `more` | the share of a group's events or of an end's runs rose |
| `slower` | the share of runs longer than the p95 of before rose, and the p95 is past 1.5 times that one |
| `repeated` | one caller is refused `repeatedAfter` times in one flow with one word within 10 minutes. By the word, so that it is one problem with what else is found of that word; one whose words change is found a few refusals later |
| `restarted` | a process started on a host, and the one before it there neither said `stopped` nor sent anything within 5 minutes of that start |
| `silent` | a process sent nothing for 15 minutes and never said `stopped`; a flow passed its `longestSilence`; a run was not followed as its rule says |

A fix is marked with a commit. Counted from then on are the runs of releases that hold it, and no others, as old versions
of an app go on for months. It is `gone` when the test shows a fall and the share is under a fifth; it is `back` when it is met
again in such a release; it is `quiet` after 30 days with none and too few runs to tell. A dismissed one opens again at twice
the rate at which it was dismissed.

## The order

By the numbers of the plan; 0 and 1, mends of parts that stay, are not of this file. Each stage takes out what it makes
needless.

- **2.** The Swift SDK sends by the new method, with the lines for support, and what the gate lists as one app's SDK's alone
  (`namesOfOneSDK`, `linesOfOneSDK`) goes. The server takes, counts and keeps
  what comes by it already, today's beside it.
- **3.** Today's methods, settings, sampling and the tables of both go.
- **4.** What opens a problem, and a fix; and when a release of an app is live, decided of what comes by the new method, as these
  rules are the first to ask it. Verification, the daily pass and findings go.
- **5.** The five words `problems`, `problem`, `operations`, `show`, `mark`. Briefs, today's tools and MCP go.
- **6.** The sweep and a project's deletion for `problems`, the copy and the restore. What served a lost database goes.
- **7.** server/SPEC.md and RUNBOOK.md say what stands, and this file is gone.
