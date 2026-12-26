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
3. **A flow ends as `ok`, `refused` or `failed`, with a word that the compiler knows and with who asked.** A person refused
   again and again is a fault with no error, and no count of errors shows it.
4. **One test of chance decides on more, on slower and on a fix**: whether an unchanged rate would divide the events so
   between the runs before and since. What it cannot decide is said to be too little to judge, and never to be good.
5. **"Before" is all earlier releases of the service in the last 7 days together**, without those in which this problem was
   open. Several releases in one day are then not compared with one hour of traffic, and a bad release is never the measure.
6. **A server's ordinary lines are not sent:** its own log holds them. An error brings up to 20 lines before it of its own
   request. An app's lines are sent before a problem, and where the person writes to support.
7. **One command, `vigil`, is the agents' way in; MCP goes.** One way in is less to hold than two, and a command costs an
   agent nothing until it is run.
8. **A lost database is an error:** vigil ends, and the last copy goes back. What copied and doubted a lost one goes.
9. **The door stays**, with its bounds on slow and unended bodies: a proxy that took bodies whole would hold a flood in its
   own memory, beside every other site that it serves.
10. **Symbol files are read on the server**, one at a time in one bound of memory. Read where a build is made, they would ask
    for a program on every such machine, for a table format with versions, and for each build's archive at every mended reader.

## The records on the wire

OneRPC's schema as it is to stand in `sdk/swift/Schema`. The two new methods stand beside today's until all three SDKs send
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

```swift
// Schema/server-v1, the servers'. Outcome, ErrorSeverity, LineBefore (with this folder's ServerSeverity and ServerAttribute),
// Dropped and DroppedKind are written there again, as each folder stands alone.
enum SendServerBatch: SignedIn {
  struct Input {
    var batchID: String
    var sentAt: Date
    var process: ServerProcessRun
    /// Empty is a sign of life, sent where nothing else was for 5 minutes.
    var records: [ServerSent]
  }
  struct Output { var batchID: String }
}

struct ServerProcessRun {
  var service: String
  /// The commit its release was built from.
  var version: String
  var environment: ServerEnvironment
  /// A lowercase UUID the SDK makes at each start.
  var instance: String
  var host: String
  var startedAt: Date
}

enum ServerSent {
  case operation(ServerOperation)
  case loggedError(ServerError)
  /// The same error more often than a minute sends whole: how many more came.
  case moreErrors(MoreErrors)
  /// What the code says of a flow: before the first run of that flow in this process, and again with a later run until a
  /// batch that holds it is stored.
  case flow(FlowRule)
  /// The process ends as it was told to: its last record.
  case stopped(Stopped)
  case dropped(Dropped)
}

struct ServerOperation {
  var kind: OperationKind
  var name: String
  /// Which kind of the flow this run was (a way to sign in), of an enum of its code: it is counted.
  var part: String?
  var traceID: String
  var spanID: String
  var parentSpanID: String?
  var start: Date
  var durationMicroseconds: Int64
  var outcome: Outcome
  var word: String?
  /// A short word of no enum (a country, another service's code): on the row alone, counted by nothing.
  var detail: String?
  var caller: Caller?
  /// What the run was about (an order's number), by which one flow is joined to another.
  var subject: String?
  /// The request's id in the server's own log.
  var requestID: String?
  /// The time in which at least one database call ran, and that in which a call to another service ran and no database call:
  /// the two and the rest make the duration.
  var databaseMicroseconds: Int64
  var outsideMicroseconds: Int64
  /// The three that took most, longest first.
  var calls: [CallsMade]
  var callsLeftOut: Int
}
/// `request`: one answered by the server's framework. `flow`: a piece of a user's business, or a job. `work`: any other span
/// that the process began.
enum OperationKind: String { case request, flow, work }

/// Never a person's data: a device's id, a browser's mark, or a keyed hash of what is neither.
struct Caller {
  var kind: CallerKind
  var id: String
}
enum CallerKind: String { case device, browser, hash }

struct CallsMade {
  var to: CallTarget
  var name: String
  var count: Int
  var microseconds: Int64
}
enum CallTarget: String { case database, outside }

struct ServerError {
  var at: Date
  var severity: ErrorSeverity
  var message: String
  var attributes: [ServerAttribute]
  var site: ServerSite
  var traceID: String?
  var spanID: String?
  var requestID: String?
  /// Of the same request; of the process, where the error is of none.
  var before: [LineBefore]
}
struct MoreErrors {
  /// Of the last of them: the hour they are counted in.
  var at: Date
  var site: ServerSite
  var severity: ErrorSeverity
  var message: String
  var count: Int
}
struct Stopped {
  var at: Date
}

struct FlowRule {
  var name: String
  /// Words of a refusal that are a fault at their first time.
  var faults: [String]
  /// How often one caller is refused within 10 minutes until it is a problem.
  var repeatedAfter: Int
  /// How long the flow may have no `ok`; nil where its code gives none, and then silence is no problem.
  var longestSilenceSeconds: Int64?
  var followedBy: [FollowRule]
}
/// After an `ok` of the flow with this word, `flow` has an `ok` of the same subject within the time.
struct FollowRule {
  var word: String?
  var flow: String
  var withinSeconds: Int64
}
```

A server refuses a record as today: what cannot be read is left out and counted, and never costs its batch. A record of
more than 7 days ago is left out so too; a batch's id is kept for 8 days, so one sent twice is never counted twice. A time
in the future is the time of arrival.

## The tables

No database of this schema holds anybody's data yet, so no migration is written: the schema is changed where it stands, and
a new table has a name that none of today's has, as both are written until the last SDK has moved.

| Today's | What becomes of it |
|---|---|
| `projects`, `ingest_keys`, `api_tokens`, `release_debug_ids`, `batch_launches`, `symbol_files`, `symbolless_binaries`, `tool_days` | stay |
| `services` | loses `settings` |
| `releases` | each commit gets its subject line |
| `release_installs` | no more rows for a release than decide that it is live |
| `instances` | gets `release_id`, `started_at`, `last_at`, `stopped_at`, and `counts` (whether it runs in production, as a debug one that ends is no problem) |
| `batches` | kept for 8 days; `is_timed` tells an id of the two new methods from one of today's, which is kept 30 days until they go |
| `groups`, `reports` | stay, for servers' errors too; `reports` gets `request_id`, `at`, `span_id` and the small texts. Both, and `releases`, are kept for as long as hours are counted of them: `has_hours` marks such a group and release |
| `operations`, `operation_names`, `operation_minutes` | go: `runs`, `run_names` with `run_ends`, `run_hours` |
| `error_minutes`, `group_releases` | go: `group_hours` |
| `exposure_minutes` | goes: `launch_hours`, and a server's exposure is its runs |
| `project_days`, `service_days` | go: `sender_days` |
| `group_installs`, `group_shares`, `unsymbolicated_minutes` | go: counted of the rows of `reports` and `batch_launches` |
| `lines` | goes: a line stands with the report or the run it came before |
| `deploys` | goes: a release has the time since when it is live |
| `findings`, `finding_log` | go: `problems`, `problem_log` |

The new ones:

| Table | Key | Holds |
|---|---|---|
| `run_names` | `id`; unique `service_id`, `name` | `kind` (a server's, or `app`), `rule` and `rule_from` (the flow's, and when the process that said it started: one that started earlier does not replace it, so two releases side by side do not turn it back and forth), `last_ok_at`. Bounded for each service, as today |
| `run_ends` | `id`; unique `name_id`, `part`, `outcome`, `word` | one row for each way that a name ended. The parts and the words are bounded for each name, each by itself; one past its bound is `(other)`, which no word of an enum can be, and the answer says so. `part` and `word` are empty and never NULL where there is none, as a unique key takes each NULL for another |
| `runs` | `id` | `end_id`, `release_id`, `instance`, `at`, `duration_us`, `database_us`, `outside_us`, `calls`, `detail`, `caller`, `subject`, `request_id`, `trace_id`, `span_id`, `parent_span_id`, `before` (an app's failed one's lines), `counts` (whether its sender was in production). Ids of a trace and a span as BLOB. Indexes: `at`; `end_id`, `at`; `caller`, `at`; `subject`, `at`; `request_id`; `trace_id`; those on a column that may be NULL are partial |
| `run_hours` | `end_id`, `release_id`, `hour`, WITHOUT ROWID | `runs`, and `durations`: for each bucket of duration that has any, its runs, its time in the database and outside |
| `group_hours` | `group_id`, `release_id`, `hour`, WITHOUT ROWID | `events` |
| `launch_hours` | `release_id`, `hour`, WITHOUT ROWID | `launches`, `crashed` |
| `problems` | `id`; unique `project_id`, `cause` | `rule` (which opened it first), `state`, `opened_at`, `release_id`, `facts`. **One row for a cause for good**: one that comes back is opened again, with its history |
| `problem_log` | `id`, by `problem_id` | who, when, what: opened, marked, gone, back, noted |
| `sender_days` | `project_id`, `day`, `sender` (`app`, `server`) | rows, bytes, since when only problems and since when only counts are stored, new groups. Each sender has a bound of its own, half of what a project's day has today, so an app's key cannot fill a server's day |

- **The hour** is that in which a thing happened, by the corrected clock, and not that of its arrival. After 30 days a sweep
  adds a day's hours into its first one, which stays for a year: one table, one way to read it.
- **Counted is production alone**; a debug build's rows are kept and shown, and counted in nothing.
- **Kept:** an `ok` run of a `request`, of `work` or of an `app` 7 days; every other run, report and kept line 30 days;
  problems, names and releases that a problem or a symbol file names for as long as these stand.
- **How many people** a problem touched is counted of the rows (`caller`, `instance`), so of the last 30 days.
- Every error is a row of `reports`, a server's too, with its `request_id`. Small texts (its message, attributes and lines before it) lie there as JSON; what a platform wrote, and kept lines, as a
  file, as today.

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

- **2.** First the two methods, the new tables, and the server that takes, counts and keeps what comes by them, today's beside
  them. Then the two apps' SDKs send by the new one, each by itself, with the lines for support.
- **3.** The servers' SDK: the flow's call, the request's id, the split of time, the sign of life. Then today's methods,
  settings, sampling and the tables of both go.
- **4.** What opens a problem, and a fix. Verification, the daily pass and findings go.
- **5.** The five words `problems`, `problem`, `operations`, `show`, `mark`. Briefs, today's tools and MCP go.
- **6.** The sweep, a project's deletion, the copy and the restore for the new tables. What served a lost database goes.
- **7.** server/SPEC.md and RUNBOOK.md say what stands, and this file is gone.
