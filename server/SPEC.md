# vigil server: the specification

For agents. This is the design the server in server/ is built from. Once a part is built, its code is the spec
for what code can say (a constant's value, a route, a column); this file keeps what code cannot: what vigil is
for, what the outside fixes, the concepts and their names, why each rule and threshold is what it is, and what makes
each known mistake impossible. Section 10 says which stages are built: where this file and the code of a built stage
disagree, one of them is a bug, and the change that settles it corrects both; what a stage not built yet changes is
this file's until that stage is built. "The Go server" in it is the first vigil, which this one replaces; its code
is not in this repository.

NEXT.md, at the root, holds what is decided and not built yet: sampling, settings, a deploy's verdict, findings, briefs,
servers' ordinary lines and MCP, which this file describes, go by it. Nothing new is built on them. What of it the server has
already, the two methods that send everything with their counts, is section 6.7.

## 1. What vigil is for

vigil tells a coding agent what a project's apps and servers did in production, so that it can find what broke,
fix it, learn whether the fix held, and see where to improve next. Its reader is an agent alone: the owner opens a
Claude Code session and its agent pulls from vigil through one tool table (MCP or the CLI). vigil pushes
nothing, runs no agent, serves no page and tells no person anything by itself.

A project is one codebase: its iOS and Android apps and its servers are its **services**, and every instance of each
(an install of an app, a process of a server, however many machines a cluster runs) reports to the one vigil.
Apps send through vigil's own SDKs: their platform's crash, hang and exit reports, their log lines, an error they
log with where it was logged, and **operations**, a named piece of work (a purchase, a sign-in, a sync) with its
outcome and duration. Servers send through the servers' SDK, by an API of their own (5.4): their log lines, and each
span their framework or libraries make is an operation too. An app's request carries a W3C `traceparent`, so a failure the app saw and the server's lines of that
request are one trace.

The aim is enough to judge, never every record. Normal traffic is sampled at its source, by install for an app and by
trace for a server, at a rate vigil sets; a **problem** (a crash, a hang, a kill the user saw, a log line at or
above the threshold, a failed operation, an operation past its time budget) is always sent, with the lines that led
to it. Each record carries its sampling weight, so counts and rates are estimated from what was sampled, and one SQLite file
on one machine holds a cluster's traffic: what is written grows with the rate, up to what a project stores in a day
(6.3), and what is kept with problems and days.

CI and a server's deploy step register each release with its commits, and an app's release step uploads its symbol
files. A release becomes a **deploy** once it runs in production, an app's only where its release step registered it, and
vigil then compares it with the releases before. Whatever got worse becomes a **finding**: a new or returning crash or error, a higher crash rate or error
rate, an operation that fails more, takes longer or is used less. A problem that no finding names yet, an older one
included, becomes a finding too, a few at a time, by the daily pass (`untracked`): an existing crash is an agent's work
as much as a new one. The agent takes open findings, reads each one's brief, fixes the code and names the fix commit.
vigil closes a finding only on evidence: a deploy that holds the fix commit, followed by a window in which the
problem did not come back. What only the server knows (reports stuck, a service gone silent, a fix no deploy settled,
a release step's gaps) heads the agent's first answer, `status`.

It is one process and one SQLite file on one machine, for one developer who debugs their own apps and servers.

## 2. What the outside fixes

None of these can be redesigned; the design takes them as they are.

- **Android**: `ApplicationExitInfo` (API 30+) is read by a later launch. Its fields: reason, status, importance, pss,
  rss, timestamp, description, pid, and the trace stream (an ANR's text dump; a native crash's tombstone protobuf from
  API 31, from a buffer other apps' crashes overwrite, so it can be absent). Before Android 11 there are no records. A
  record holds no Java stack, so the SDK's uncaught-exception handler keeps one; before Android 11 the main
  process's handler's `fatal` line is a logged error at the throwable's frames, the one report such a crash leaves (a
  crash of the app's other processes before 11 leaves none, as they record no line). A record names no app version, so the
  SDK plants the release with `setProcessStateSummary`, capped at 128 bytes. The reason is not what tells a crash or a
  hang: Android kills a crashed process for something else while its crash dialog shows (`REASON_EXCESSIVE_RESOURCE_USAGE`, on API
  34's emulator), and an ANR stopped by the user leaves `REASON_USER_REQUESTED` with the dump; a record with a kept Java stack is a crash, one with a thread dump
  a hang. R8 writes `r8-map-id-<id>` as the source file of every class it processes; `-renamesourcefileattribute`
  removes it. Play's testing tracks and production install the same build.
- **iOS**: MetricKit hands `MXDiagnosticPayload` to an in-app subscriber as `jsonRepresentation()`, whose times name
  no time zone. A device (iPhone SE, iOS 26.5.2) delivered a crash diagnostic within 10 s of the next launch; a
  simulator (iOS 27.2) delivered nothing in 105 s. A 12 s block of the device's main thread brought no hang diagnostic
  in 120 s, and no metric payload has been seen. A frame is a binary's UUID and an offset; a payload
  says which binary a frame is in, not whose it is. MetricKit cuts a deep crashed thread to its 7 innermost and 20
  outermost frames with no marker (seen on iOS 26.5.2), so a stack overflow arrives as 27 frames whose fault address lies
  in the thread's stack guard; an optimized unbounded recursion may arrive as a `cpuExceptionDiagnostic` instead, which
  vigil does not read. TestFlight and the App Store run the same binary.
- **Symbol files and the tools' answers**: R8's `mapping.txt` with its `# pg_map_id` header (ProGuard's mapping has no
  id); a dSYM's DWARF file found by LC_UUID; an unstripped ELF library found by its GNU build id. A name is right when
  R8's retrace, the NDK's llvm-symbolizer, c++filt, atos or swift-demangle gives it; their answers are recorded in the
  testdata by the scripts beside it.
- **The tombstone schema**: the field numbers of Android's `tombstone.proto` (platform/system/core/debuggerd/proto, at
  the tag android-14.0.0_r1) that the Tombstone reader reads, named where it reads them; none of the file is copied.
- **The Swift server ecosystem's APIs**: swift-log's `LogHandler`, which every logger call reaches with its level,
  message, metadata and its call's `file` (`#fileID` form), `function` and `line`; and swift-distributed-tracing's
  `Tracer` and `Instrument` (`InstrumentationSystem.bootstrap`), whose spans Hummingbird's `TracingMiddleware` and other
  libraries on that API start with no code of the server's: a request's span is of kind `server`, begins as `HTTP GET
  route not found` and is named by its route's template without its method once the route has run (`/items/{id}`;
  `NotFound` where none took it; seen with Hummingbird 2.29.0), which the SDK puts the method before (5.4); it carries
  `http.request.method` and `http.response.status_code`, and is set to an error status when the handler throws, not when
  it returns a 5xx answer. It carries the request's query too (`url.query`), and, where the server's request context
  holds it, the caller's address and port (`net.sock.peer.addr`, `net.sock.peer.port`), which the SDK sends none of
  (5.4). Its `Instrument` sees a request's headers, so the incoming `traceparent` and `tracestate` are read there. The
  W3C Trace Context's `traceparent` is a version, a 16-byte trace id, an 8-byte parent span id and flags whose lowest
  bit says sampled; its `tracestate` is a list of `key=value` entries, each vendor's under a key of its own.
- **The reader**: an agent in a Claude Code session, through MCP or the CLI. Every tool's description is in every
  session's context, and every byte of an answer is tokens it reads: a tool and an answer each cost every session that
  meets them.
- **Stores**: nobody knows the moment a store releases a build, and a rollout can be staged or halted.
- **The box**: one Debian 13 machine, systemd with a watchdog, Caddy in front for TLS, one disk under
  /var/lib/vigil. Old app builds stay on phones for months.

## 3. Concepts and names

One name per concept, in code, SQL, CLI and JSON alike.

| Name | Meaning |
|---|---|
| project | one codebase; it has ingest keys, and its apps and servers are its services |
| service | one of a project's programs: an app's, named by its platform (`ios`, `android`), or a server's, by the name the servers' SDK is configured with there, never `ios` or `android`; its kind is `app` or `server`, told by its name |
| release | (service, version, build): what an app's SDK reads from the build and its release step registers; a server's version, the commit its SDK is configured with, with no build |
| registration | CI's or a deploy step's record of a release's commits; a deploy of an app's release that is live already, never of one that is not |
| instance | one running copy of a service: an app's **install** (one copy on one device, a random UUID the SDK keeps; never an account) or a server's process (a random UUID its SDK makes at the process's start) |
| session | one start of an app's instance: a launch with the SDK started in it; a server has none, as what its rates are over is its root operations (exposure) |
| line | one log line an instance wrote: time, severity, message, attributes, and the trace and span it was written in |
| operation | one named piece of work with its outcome (`ok` or `failed`, with a reason), its duration and attributes, in a trace: an app's `Vigil.operation` and a server's span are both one; a **root** operation is one that began in its own process: every operation of an app, and a server's span with no parent or a remote one (its parent in another process, as the wire says of it); a server's span is a root whether or not an app's operation is its parent |
| trace | the operations and lines of one trace id, across an app and the servers its requests reached |
| report | one platform report (an Android exit record or a MetricKit diagnostic, stored as the platform wrote it), or a logged error |
| logged error | a line at or above its service's threshold (`error` unless set), sent as a report of its own with its **site**, where it was logged: Swift's `#fileID`, `#function` and `#line`, the JVM's stack past the SDK, or a server's logger call's `file`, `function` and `line`; its **event** is an app's launch that logged it (sent once a launch with its count) or a server's one occurrence (5.4) |
| error | a report that is a crash, a hang or a logged error; a kill is a report, not an error, and a crashed session when the user could see the process (6.2); a logged error crashes no session |
| problem | what is always sent, whatever the sampling: an error, a kill the user saw, a failed operation, an operation past its time budget |
| sampling | which instances (an app's, by its install id) or traces (a server's, by a number drawn where one begins) send what is not a problem; a record's **weight** is the inverse of the rate it was sampled at, and a problem's is 1; a record is **sampled** when its install or trace was, a problem's too, and only sampled records are an operation's rate rules' population (6.3); a trace's decision is made where it begins and followed, at its rate, by every service it reaches, and the service whose rate made it is the record's **origin** |
| exposure | what a rate is over: an app's sessions, a server's root operations, each estimated by weight |
| group | the errors with one fingerprint in a service |
| unsymbolicated error | an error read while a symbol file its deciding frames need was missing or unreadable, or on a day that reads none, or one whose group would be one more than a day makes (6.3): it joins no group and is counted for its release (6.2) |
| live | an app's release that `liveInstalls` production installs ran, its testers' included |
| deploy | an app's release that is registered and live, from whichever came last on, or a server's release at its first production record or settings call; with its commit range |
| verification | the window after a deploy, over its exposure, ending in a verdict: pass, regressed or inconclusive |
| finding | one thing to do, with its subject, state, evidence and log |
| symbol-less binary | a binary of the app's own that a person declared, by its file name in a project, to have no symbol file and never get one (a vendor's library); its frames are read as a platform's are (6.2) |
| setup gap | a release step's missing part (a registration, a symbol file); computed when read, never stored |
| brief | a finding rendered for an agent: Markdown, bounded, deterministic |
| symbol file | what a release step uploads so frames resolve: an R8 mapping, a dSYM's DWARF file, an unstripped ELF library; found by the debug id inside it |
| credential | an ingest key (a project's: of kind `app`, which every app binary holds, or `server`, which only its servers' environments hold; `SendRecords` and `GetSettings` take the first, `SendServerRecords` and `GetServerSettings` the second) or an API token (scope `ci` or `agent`) |

A finding's subject and state are enums, so a state that cannot occur cannot be written:

```swift
enum FindingSubject: Codable, Hashable {   // what a recurrence must match
  case group(id: GroupID, rule: GroupRule) // GroupRule: newError, errorReturned, errorRate, untracked
  case operation(service: ServiceID, name: String, rule: OperationRule)
                                           // OperationRule: failureRate, duration, volume, untracked
  case crashRate(service: ServiceID)       // an app's sessions
}
enum FindingState: Codable {
  case open
  case fixed(commit: CommitSHA, declaredAt: Timestamp, by: TokenName)
  case verified(byDeploy: DeployID, at: Timestamp)
  case dismissed(reason: String, by: TokenName, at: Timestamp)
}
enum FindingEvidence: Codable {           // what opened it, with the rate it was opened at
  case regression(Regression, deploy: DeployID) // a deploy's look: the case of its rule, with the numbers its readers need
  case untracked(Untracked)                // the daily pass: the subject's week
}
enum FindingLogEntry: Codable {
  case opened(Evidence, found: Regression, deploy: DeployID), openedUntracked(Untracked), note(String),
    moved(FindingState), recurred(Evidence, found: Regression?, deploy: DeployID)
}
```

An agent's transition is one pure function, `next(_ state:, _ event:, now:) throws(Refusal) -> FindingState`. Each refusal
(`fix` of a commit already deployed, `reopen` of a finding not dismissed) is a case of `Refusal`, worded once at the API.
A verdict's two are functions of `DeclaredFix`, which is made of a fixed finding's state alone, so a verdict moves no other.
Every subject is verified by a deploy, so no finding verifies itself.

A count is never a bare `Int` where sampling made it an estimate: what was received and what it stands for are two
types (`Sampled`, the records sampled, which a test's power reads; `Estimated`, their weights' sum, which a rate
reads), so a rule cannot divide the one by the other's exposure. What a rule found (`Regression`) keeps them apart too:
section 7, hazard 16.

## 4. The data

SQLite through OneSQLite, which carries its own SQLite. A row's columns are read by name into the type the place asks
for, an id, a time or a plain enum by its raw value (`SQLiteRow.raw`, which refuses a value the type does not hold) and
any other value of ours by its Codable JSON (`SQLiteRow.json`; written by `OneRPCWire.json`, declared
`JSONTEXT`, so hazard 7's test tells it from text). Times are `Timestamp`, Int64 microseconds, so a nanosecond `Date`
never meets a microsecond column. The schema is version 1, its statements in Schema.swift run in one write with
`PRAGMA user_version = 1`, by `init` alone; every other command refuses a file of another version, 0 being a file vigil
did not make. No database is in use before the switch, so version 1 is edited in place until then. A change of the JSON
that a column holds is a change of the schema, though no statement of it changes: before the switch its commit says, on
one line, `former JSON is not read`, by which RUNBOOK.md's Upgrade finds it, and after the switch the version goes up
with a migration. Every command closes the database before it ends (`Store.close`), which leaves every write in the file
itself and no `-wal` beside it.

A file of the database may be deleted, moved, replaced or emptied while serve has it open, and SQLite then goes on in what
nobody finds again. So each write asks last, by OneSQLite's `lostFiles`, whether the files at the paths are still those that
are open, and stores nothing where one is not (`Store.writeAtAStop`), `/health` by its own write. A batch asks before its
bodies are written too and an upload before its file is, as they would take the room of the disk that the copy below needs, and
a stop before it closes the database (`Store.lookForItsFiles`); nothing asks by a timer. What was written over in its place or cut has the same files: it is found where a read or a write fails of it, and
not before (RUNBOOK.md says what follows). The first loss found is the Store's alone (`lost`) and stands until the process
ends, whatever comes back to the path, as that lacks what was written since. From then on:

- `Store.write` begins none: no batch, registration, upload's row, verb, tool call's count, reading or sweep is stored, and each call
  that would is answered 503 with what was found and what is done (`APIError(of:)`). Reads are answered, while the copy is made too, by
  one reader less.
- The journal has `database: lost` once. The worker and the passes end in silence, and the tick feeds the watchdog alone (6.6).
- serve saves the database in one copy by its own connection (`Service.copyDatabase`), once the writes under way have ended:
  `saved-<time>.db`, beside the database, as the unit lets vigil write nowhere else. It is written as `<that name>.unfinished`,
  has its name once it is whole and flushed, and is never written over. One that fails is made again at SIGUSR1 alone, to a
  new name. Where a read or a write failed as on a file that was written over or cut, serve makes none by itself while it runs, also
  not after a copy that it made before, and says so (`database: not copied`): the connection that writes one first lets go of the
  rows in its memory, which may be the last. It looks for such a failure as it is asked and once more when the writes under way have
  ended, just before the copy. SIGUSR1 has it make one there too, for the maintainer once the rows were read. Of the asks that wait
  the newest alone is answered: one by SIGUSR1 that waited as a read failed is answered by that line, and may be given again. A stop
  has it make the one that was left out, as serve's memory ends with it, once the requests under way are answered, and the lines
  that it writes then say what is done of a vigil that has ended. Of a file whose pages are gone the copy fails, and no rows are read out of what is left. Of one that was written over
  by what is a database too it may succeed and lack rows, and so it may where another file has the database's path, as a program that
  opened that file may have moved the log's rows into it. So the line of the copy says a `doubt` but in one state, that the database's
  file is gone from its path with no other in its place and no read or write failed (`DatabaseLost.doubt`), and the paths are looked
  at once more when the copy is made (`Store.doubtOfTheCopy`): a file that came and went between the two looks nothing tells.
- Such a copy goes back in one state alone, that no doubt is said of it, no serve listened since and no other file whose name
  begins with saved- lies there, as it then has all that was answered 2xx. In any other, but where files were only moved or a failed copy can be made again, vigil's maintainer is asked,
  as no file's date, check or newest batch tells which of several has the rows (RUNBOOK.md, "A log without its database").
- A copy that lies beside the database may be the last to have rows, and these may name files of `BLOB_DIR` that the database's do
  not: each start says so (`database: copy not restored`) and deletes no symbol file, `project delete` is refused, as its id may be
  another project's in the copy, both beside an unfinished copy too, and the refusal of a start where no database is names it, in place of the ways to put files back
  or make a new database. The daily sweep goes on, as the days it deletes are past `keptDays` whichever database names them,
  and an upload deletes the file whose last id it takes, as it has brought another for the same ids. A start that cannot read the folder's names is refused, as such a copy would go unseen.
- Every answer of a tool that read something begins with the words of that 503, in one line that `Routes.call` puts there for
  all of them: no report is taken any more, so an answer with no new error says nothing of a deploy. A refusal, which is JSON,
  has no such line.
- The process goes on, and `Store.close` closes nothing: a close would write the log into a file that was emptied, and delete
  the log at the path, which may be another's.

SQLite is enough because what is written is bounded: by sampling, a service's rows a day grow with its rate and its
problems, not with its traffic, and whatever comes, a project stores `rowsPerProjectDay` rows and `bytesPerProjectDay`
bytes a day at the most (6.3), as an app's key is in every copy of the app. The status's `dayFull` says of a day that did
not store everything who sent the most of it, and what lowers that. The reads of the agents' queries, of a deploy's
look and of the daily pass each seek what grows with a service's days in an index by what they ask (a service, a group,
a name, a trace, a time), so their cost is those rows and never the table's. The store's tests hold it of every statement of
vigil's that runs in them (`refusingWholeReads`, by OneSQLite's `statementsWithPlans`): one whose plan can read all of a table,
or all that one owner has of a table that grows with what is sent, is refused, but for the lines that server/Tests/StoreTests/WholeReads.swift
excuses, each with its reason. The findings, of which a fault has a few and
an event none, are gone through whole where a read asks of many groups or names: once for all the groups of a look, once
for the operations of a verdict that found one of them worse, and once for the operations of each project in the daily
pass and for each operation it is to open. A look then asks for the newest finding of each subject it settles, of which a rule
has few: a group's it seeks in an index, and for an operation's or a crash rate's it goes through them all again.

A foreign key makes SQLite look in the table that holds it for each row deleted of the one it names, and where no index
begins with its column that look reads the whole table, though no row be left to find. So each has one, but for those that
`theRowsAForeignKeyTakesAlongAreFoundThroughAnIndex` lists with the reason. What a batch brought (its lines, reports,
launch and operations, and its own row) is indexed by its arrival too, by which the sweep finds what goes and reads
nothing that stays: not by the first id it keeps, as a row stored while the clock was ahead would then hold back every
one after it. Of a batch of 200 lines and 60 operations, stored beside 300,000 lines, these indexes of `lines` and
`operations` have a write put down 116 pages where it put down 96.

The columns below are those that today's methods fill. The tables of the batches that say their own time, and the columns that
these add to `batches`, `groups`, `releases`, `instances` and `reports`, stand in Schema.swift with their comments, and section 6.7
has the reasons.

- `projects(id, slug UNIQUE)`, `ingest_keys(key, project_id, kind, created_at)` (`kind` `app` or `server`; `key list` names the newest of each),
  `api_tokens(name, hash, scope, created_at)`
- `services(id, project_id, name, kind, settings JSON, last_batch_at NULL, UNIQUE(project_id, name))`: made by the first
  batch, settings call or registration that names it, sampled at 1; `last_batch_at` is when its newest batch arrived,
  which `noSignal` and `staleSignal` are said of (5.3); `settings` is what `service set` wrote (6.3): the sampling rate,
  the log threshold, each operation's time budget, and what an app's SDK is answered with; beside the rate, each rate it
  replaced with when (`replacedRates`), which ingest still takes for `rateHeldFor` after (an install asks for its
  settings once a day, and a batch sealed before may wait a day on its device), so two changes within that time refuse
  no install that asked before both. A replaced rate stays in the row past that time, as a deploy's volume is judged by
  those held when its window began (`leastRate`), however late its look; every reader goes by the time. Nothing drops
  one, so the list grows by one entry at each change of the rate, and the journal's `service: set` line prints it whole.
- `releases(id, service_id, version, build, live_at NULL, registered_at NULL, commits JSON NULL, app_binaries JSON NULL,
  debug_ids, made_day, seen_day)`, `UNIQUE(service_id, version, build)`; a server's release has no build, kept as `''`.
  `made_day` is the day of the call that first named it and `seen_day` the last on which one did (written once a day): any
  copy of an app may name a release, so the calls of a day make `maxNewReleasesPerDay` of an app at the most that nobody
  registered, and one that nobody registers goes once no call named it for the kept days (6.3). `app_binaries` is the binaries a
  production launch of the release listed (`platform.ios.appBinaries`, kept as `batch_launches` keeps them), recorded once: a
  diagnostic of the release is grouped by them whichever build's launch sends it.
- `release_debug_ids(release_id, kind, debug_id, binary NULL)`, primary key (release_id, kind, debug_id): every debug id
  of the app's own a release named: the launch's (the iOS executable's UUID, the R8 map id) and those its reports' frames
  named in the app's own binaries (an embedded framework listed in `platform.ios.appBinaries`, an NDK library inside the
  APK, under `/data/app/`), with the binary's file name (`binaryName`, which a declaration of a symbol-less binary takes)
  when a report's frame said it. System libraries are never the app's: a report names a dozen beside its own, and no
  upload can answer them. Each has a row, as each report may name more, and a list would be written anew for every one. An
  id that has not the form of its kind (`SymbolFileKind.isAnID`: a UUID, or hex digits) is left out, as no build gives one:
  its frame stands as that of a binary without an id. A release holds `maxDebugIDsPerRelease` at the most, of which
  `releases.debug_ids` is the count, so that adding one more reads no other; the journal's `ingest: stored` and
  `worker: symbolicated` count those left out for either reason, and `status` and the setup item name the releases that
  hold as many as one may (5.3). Which of them the project has a file of is asked of `symbol_files` by each key when
  `status` or a setup item is read, and stored nowhere: SQL gives the first `maxGaps` missing of each release and whether it
  lacks more, and reads its ids no further, so an answer says "at least" there. A call reads them of a service's newest
  `maxReleasesRead` releases that are registered or a server's (`releases_registered`) and of as many that nobody registered,
  the live ones first (`releases_unregistered_by_day`), of those that a call named in the kept days, and says how many others it
  did not read, but for a server's that no call named since its newest deploy's day, as one that is deployed often has many. All that is known of such
  a one is that nothing of it came after that day. The cost: its missing registration, which is owed still, and the files that it lacks are told
  nowhere. Any copy of an app may name the most ids of
  each of the most new releases of every day, and keep them all from the sweep (6.3), as every
  call that names one again renews its day. What renews it cannot be its own installs' calls alone: a plain call names any
  release as its own, and an exit record of a build whose last own launch is nearly the kept days ago would leave its crash
  to the next sweep.
- `release_installs(release_id, install)`: an app release's first `liveInstalls` production installs, the rule's whole
  need, the last of which sets its `live_at`, so it holds no more rows a release, which go with the release alone (it has no time to
  sweep by, and those installs added again after a sweep would make the release live anew). `install` is the first 8 bytes of the SHA-256 of the
  release's id and the install's, as an integer (`installDigest`): it tells a new install from one seen before, names
  no install and links none across releases, so it may be kept past `keptDays`, as it must be.
- `deploys(id, release_id, at, previous_id NULL, range JSON, verification JSON)`, where `range` is
  `known([CommitSHA])` or `unknown(reason)` and `verification` a `Verification`. No deploy is ever swept, so what is asked
  each second and at each look is found through an index: those that watch by when they look next, and the deploy after
  one by `previous_id`.
- `batches(project_id, batch_id, received_at)`, primary key (project_id, batch_id): a batch, an app's or a server's, is
  stored once.
- `batch_launches(id, service_id, release_id, received_at, launch JSON)`: what the launch of an app's batch that sent reports
  said of where it ran, stored once for the batch, however many reports it holds: its OS version and device model, its app's
  own binaries on iOS and the rate its install was sampled at (none outside the sample, which a crash's session count
  reads). A caller writes them as long as a batch is, so what is kept of them is bounded (`maxAppBinaries` names, the
  first listed, none longer than `maxBinaryNameBytes`; each text cut to `maxDeviceTextBytes`), and the batch is stored
  all the same: a frame in a binary left out is read as the platform's are, and the journal's `ingest: stored` counts
  what was left out. It is swept with its reports.
- `reports(id, service_id, release_id, instance, received_at, kind, dedupe_key, logged_at NULL, trace_id NULL,
  blob_key NULL, symbolication JSON, next_try_at NULL, is_being_read, unended_readings, group_id NULL, counts, launch_id NULL, UNIQUE(service_id, dedupe_key))`. `logged_at` is a
  logged error's own time, the instance's, which a brief's sample reads its instance's lines back from (5.3); a
  platform's report has none. `counts` is whether its sender was in production, an app's launch or a server's process:
  no other report counts toward sessions, groups and rules (6.1). `launch_id` is the launch that sent it, which
  grouping and the counts read beside the body; where the report is of another release than that launch, the binaries its
  own release recorded stand for the launch's, if it recorded any (`reportLaunch`). A server's report has none. It is
  indexed by id where it waits and, in an index of its own, where `next_try_at` is set, the two that the queue is read by;
  by id where it is being read (`reports_being_read`), one report at the most, by which a reading that begins takes back
  the one before, a stop takes back its own and a start finds the one that did not end; by (group_id, received_at), where a trace made it by (trace_id, service_id), and by service
  where the worker read it, it joined no group and its body is kept, which a setup item's brief alone reads (5.3); those
  same reports by (release_id, received_at), which the keep rule counts (6.3), and once more by service where a frame's
  symbol file was there and could not be read, which `status` alone reads (5.3); and by its launch, for the sweep; by received_at and by release_id. `kind` is
  `androidExit`, `metricKitDiagnostic` or `loggedError`. `dedupe_key` is (install, pid, timestamp)
  for an exit record, the payload's hash for a diagnostic, (instance, batch, its place in the batch) for a
  logged error, an app's or a server's: unique in the report's service, as an install's id and a payload are the
  sender's own words, which two projects' apps may repeat. `symbolication` is `waiting`, `done(Resolved)` (the worker read the report: its outcome, and
  its error's exceptions with their frames, each frame saying what its symbol file named), `raw(Unresolved)` (the body
  is no report the server reads, its file is gone, or its readings ended vigil, 6.2) or `failed(FailedRead)` (a file it needs could not be read: which,
  the attempts, and when it is read again, which `next_try_at` repeats, written with it, so the queue's query reads a
  plain index and parses no JSON); the table is the symbolication queue. `is_being_read` stands while the worker reads the
  report, and `unended_readings` counts the readings that vigil ended before they did (6.2). A server's logged error never waits in it: its
  site needs no symbol file, so ingest reads, groups and counts it in the transaction that stores it. One it could not
  read or group is a fault of vigil's (`ServerErrorNotGrouped`), which no record a server may send meets: the batch is
  answered 500, the journal names the site, and the batch is stored whole once vigil is mended, where its process still
  lives. The cost, stated: that process sends the one unanswered batch until it is stored, so all it records meanwhile
  waits behind it, the oldest of it dropped past `maxRecorderBytes`, and a stop or a deploy of the server loses the batch
  and what waited.
- `groups(id, service_id, fingerprint, title, outcome, first_release_id, first_release_is_swept, made_at, seen_day,
  UNIQUE(service_id, fingerprint))`, `seen_day` the last on which an event of it was counted (written once a day), by which it
  is swept (6.3),
  `first_release_id` the release of its first production report, or where that one was swept, as
  `first_release_is_swept` says, the first of its others: new_error reads both (`isNewIn`); the fingerprint is the
  SHA-256 of the outcome and each exception's type with its innermost `framesPerFingerprint` deciding frames (function names, or the
  binary's file name and offset where none names one; no lines); the title the first exception (a logged error's
  site) and its message's first line; `outcome` its errors' (crash, hang, loggedError), which crash_rate's brief and
  the daily pass's order read.
- `instances(service_id, instance, host, first_seen)`, a server's processes alone, written once an instance and never
  swept (a process may outlive `keptDays`, and its row is one a start): the host name its SDK sent, which `logs` and
  `trace` answer beside the instance, so an agent tells a cluster's machines apart.
- `lines(id, service_id, release_id, instance, counts, at, received_at, severity, message, attributes JSON, trace_id
  NULL, span_id NULL, weight, context_of_report NULL, context_of_operation NULL)`, indexed by (service_id, at),
  (service_id, severity, at) and, where it is set, (trace_id, service_id), by each `context_of_` where it is set, by
  received_at and by release_id:
  `at` is the instance's time, which a window reads; `counts` whether its launch was production's, which `logs` and
  `trace` mark; `received_at` its arrival, which the sweep reads; `weight` 0 for a line sent only as a problem's context
  (the report or operation it came with, whose row takes it when deleted, and the worker with the report's body), which
  counts nothing; a line sent with a server's trace as its problem's context names none, as its trace finds it.
- `operations(id, service_id, release_id, instance, trace_id, span_id, parent_span_id NULL, name, started_at,
  received_at, duration_us, outcome, reason NULL, attributes JSON, count, weight, sampled, origin_service_id, is_root,
  counts, problem, UNIQUE(service_id, trace_id, span_id))`, indexed by received_at, by release_id, by origin_service_id, by (service_id, name), by (trace_id, service_id),
  which reads a trace in one project's services alone and in the order its rows arrived, and, where `problem` and
  `counts` are both set, by (service_id, name, release_id, received_at), which is read for the keep rule's count of an
  hour's problems (6.3) and for the reasons that a brief and the `operations` tool give; `counts` is whether its launch
  was production's and `problem` whether it was one, which a brief's samples and reasons read and `trace` marks: a
  sampled operation, and each problem from outside the sample the keep rule keeps (6.3); on a server, with weight 0, one
  sent only as a held trace's context (stage 25: no app's operation is sent as context).
- Counts, written in the transaction that stores what they count: `exposure_minutes(service, release, minute,
  units_sampled, units_estimated, crashed_sampled, crashed_estimated)`, a unit being an app's session or a server's root
  operation, what was sampled (`Sampled`) beside its weights' sum (`Estimated`); the problem counts, whole
  (`WholeCount`), as every problem is sent and weighs 1 and a logged error's `count` feeds none (5.1):
  `error_minutes(group, release, minute, count)`, `group_releases(group, release, events)`,
  `unsymbolicated_minutes(release, minute, missing JSON, count)` (the unsymbolicated errors, by the sorted symbol files
  each lacked, with the binary's file name that a frame said, by which a file is known to be of a declared symbol-less one
  whether its release had room for its id or not, the first `maxMissingListed` of them and how many they were, as an app's key is enough to send an error that
  lacks any number: what adds them up says how many files were lacked "at least" where a row names fewer than it counts,
  and an earlier release's error that lacked a file past those is not said to have hidden a group; a project's day makes
  `maxMissingListsPerDay` such rows, past which an error is counted in the release's one row of the minute that names none
  of what it lacked), `group_installs(group, hour, release, instance)`, an hour's of a release capped at `installsPerHour`,
  `group_shares(group, dimension, value, count)` over `os_version` and `device_model`, the first `maxShareValues` values of
  each and the rest counted as `(other)`, as any copy of an app sends any text as either, `operation_minutes(service, name,
  minute, release, origin, count, failed, over_budget, durations JSON, problems)`, kept in its key's order (`WITHOUT
  ROWID`), as every read adds up a name's minutes (`count`, `failed`, `over_budget` (of those that ended ok, so one that
  did both counts once) and `durations`, a histogram of fixed buckets, `durationBuckets`, from which a percentile is
  read, over the sampled operations alone, the rate rules' population, one row an origin (6.3); in the histogram every
  sampled one weighs 1/rate, a problem too, as it is one of the sample there; `problems` every failed or over-budget one
  however it came, a server's counted problems included (5.4), which `untracked` and the brief read; a name past the
  service's `maxOperationNames` is counted as `(other)`, 5.1), and `operation_names(service, name)`, the names that hold
  those places, one left without a count by the sweep giving up its own. A row's problems (`count`, `events`, `problems`)
  stay at `maxStoredCount`, so no sum of them passes an Int64, where SQLite's SUM fails; a count, or a rate of one, that
  a row at the most may have cut (`isAtLeast`) is said with a `+` after it in an answer, `7%+`, and as "at least" in a
  brief. `error_minutes` is indexed by (release, minute) too, as `status` reads a day of a service's
  errors and the table's key begins with the group, and `exposure_minutes` and `group_installs` by release and time for the
  sweep, which takes each table's old counts release by release, and `operation_minutes`' name by name.
- `project_days(project_id, day, rows, bytes, problems_alone_since NULL, counts_alone_since NULL, new_groups, missing_lists)`, primary key
  (project_id, day): what the project's batches stored on the day (UTC), its apps' and its servers' together, by which
  each next one is stored, when the day reached each of its bounds, and how many groups, and rows of `unsymbolicated_minutes` that name files, were
  made of what came (6.3). A batch reads and writes the one row by its
  key, in its own transaction; the worker adds what it read of a report, and takes off a body it does not keep.
- `service_days(service_id, day, origin_service_id, rows, sampled_rows, bytes, sampled_bytes)`:
  the same by service, and by the service whose rate sampled it, written with it, once a batch for each such service. A body
  that the worker drops stays in it, as it tells who filled the day.
  The `sampled_` ones count what
  came with an install or a trace in the sample. A report's row and the lines beside it are not among them, nor are a
  process's own lines, which come whatever the rate, nor a problem operation from outside the sample with its context,
  which come only while the keep rule keeps them (6.3). A lower rate leaves out its share of them, but for the few
  problems an hour of each name that the keep rule then keeps from outside. A debug build's are counted as any other's,
  as the Swift SDK samples it at the same rate. A line's row holds no origin and no rate, so both are counted when it is
  stored.
- `findings(id, project_id, subject JSON, state JSON, opened_at, evidence JSON)`, indexed by project_id, as are the open ones alone,
  the fixed ones by id and a group's by the group's id, `evidence` a `FindingEvidence` (the deploy whose look opened it with the regression it found
  and the rate it found, or the untracked subject's week), and `finding_log(id, finding_id, at, author, entry JSON)`,
  indexed by finding_id: one log, so who moved a finding with which words is one read.
- `symbol_files(project_id, debug_id, kind, blob_key, uploaded_at)`, primary key (project_id, kind, debug_id), indexed by
  blob_key: the ids one file answers for name that one file
- `tool_days(day, tool, token, calls, bytes)`: how often each agent tool is called, and the bytes of what it answered.
- `symbolless_binaries(project_id, name, reason, declared_at)`, primary key (project_id, name): the declared
  symbol-less binaries, with why a person declared each

Bodies are files under `BLOB_DIR` (default `blobs/` beside `DATABASE_PATH`): a report's body and a symbol file; lines
and operations are rows. A row names its body by `blob_key`. A report's body is written under a key made for it before the
transaction of its row begins, with those of its batch, as every other batch, `/health`, the verbs and the passes wait
while one holds the writer (`Blobs.write(unnamed:)`): each file is flushed to the disk, and after the last of them their
folder, once. So a row never names a body that is missing or short, and what a kill leaves of a batch is files that no row names:
some of the batch's bodies, the last of them short, where it came before their flush had ended, and all of them where it
came before the commit. They go with their day, and the batch sent again is stored whole beside them. A body that no row
came to name (of a batch refused or stored before, or of a report stored before) is deleted at once. Of a server's logged
errors those are written that the keep rule may keep, `mostKeptTogether` of a group in a batch, and those that it did not
keep are deleted. A symbol file, which comes for longer, is written the same way: under a new key that no row names until it is
whole (`NewSymbolFile`). The file, the folder that holds its name and each folder made for it are flushed before the transaction
of its row commits, which SQLite
flushes too (`synchronous` stands at its default, FULL), so a power loss takes nothing that was answered 2xx, but where a
kill came between the making of a folder and its flush, or that flush failed: the next write finds the folder there and
does not flush it, so until the system writes it by itself a power loss takes it with what it holds. A write that fails
deletes its file (a full disk would stay full of a large upload that no row names), and a dated body's that a kill left goes with
its day. Whether a symbol file stays, the rows alone tell: it stays while one of them names it. The upload that takes a
file's last id from it deletes it once its own transaction is committed, one that no row came to name deletes its own, a project's
deletion deletes the project's once its rows are gone, and
`serve` deletes at its start, but beside a copy of a lost database, each file under `symbols/` that no row names, which is what a kill, or a deletion that
failed, leaves of any of them (`serve: interrupted uploads deleted`); a folder that nothing is left in stays. A file that it cannot delete it names in the journal and goes on,
as neither its database nor a copy of a lost one names the file (`serve: symbol file not deleted`), and so it does with a folder that it cannot read (`serve: symbol
folder not read`). It holds a lock of `BLOB_DIR` until it ends, and a second `serve` there is refused,
as it would delete the first's uploads in flight. What vigil creates is its user's and group's to read and no one else's: every command sets its umask to 027
at the entry (the admin commands run outside the unit and its `UMask=`) and sets the database, its `-wal` and `-shm`
to 0640 when it opens them, so a file made readable by all is private from the next command on. The database holds
the ingest keys, the tokens' hashes and users' lines. A dated body's key is `<dir>/<project>/YYYY/MM/DD/HH/…`, so the
sweep deletes a day as one directory, which also takes a body nothing names.

## 5. The surfaces

### 5.1 The apps' SDKs and their API

The Android SDK sends everything by `SendBatch` (6.7) and keeps the app's lines on the device; the Swift SDK samples, and
sends by `SendRecords` and `GetSettings`, until it does so too (NEXT.md). What is here of the apps' SDKs holds for both but where it
names one.

The SDK's surface: `Vigil.start(url, key)` (Android also takes `context`), first
thing at launch; `Vigil.log(severity, message, attributes)` with four severities: info, warn, error, fatal; `Vigil.installId`; and
`Vigil.operation(name)` (Swift's also takes attributes), which begins an operation and answers it: its `traceparent`, the header the
app puts on each request the operation makes, so the server's side of it is the same trace, and its `end(outcome)`,
which records it with its duration (a second `end` records nothing). Android's outcome is `ok`, `refused` or `failed`, each with a word
that is a constant of the app's (`Vigil.Word`) and that `ok` alone may lack: a word is counted, so a free text cannot be given
where one is wanted. Swift's is `ok` or `failed(reason)`. Android's `Vigil.sendLines()` sends the lines on the device. The gate holds the
two surfaces to each other but for the names that one alone has (`namesOfOneSDK`). What is logged while an
operation runs has its trace and span: the operation begun last and not yet ended, whatever thread or task logs
it, as neither a thread nor a task is the same thing on both platforms. An operation the launch never ended is
recorded at the launch's next start as `failed`, as a process that died inside it is a failure its user met; its duration runs to the last line its launch wrote, or is 0 if it wrote none
after the start. Android's has the word `not_ended` and is under the launch that began it. The Swift SDK's has the reason `not ended`, and is under that launch where that one was
outside the sample or the running launch is sampled at the same rate, else under the running launch (vigil refuses a sampled batch at a rate replaced longer ago than `rateHeldFor`, and the
record with it, and the running launch cannot know which rates vigil still holds). An operation named "" is not recorded, said in a `warn` line,
`vigil.operation status=refused reason=empty_name`, as vigil refuses one; nor one begun while `maxRunningOperations` others run (a guess,
measured on no app), `reason=too_many_running`, as an app that never ends one would grow what the SDK keeps of them
past any bound; nor, on Android, one whose word is "", `reason=empty_word`. A line's message is cut at `maxMessageBytes`, and its logged error's with it. A message, a value, a reason or a description that an SDK cuts, a server's too, ends in how many bytes went, `+N_bytes`, within its bound, as the server's own cut of one (`sdk/testdata/cuts.json` holds all four to it); a name (an operation's, an attribute's key, a process's) is cut with nothing after it. A line or an operation keeps its first `maxAttributes` attributes ordered by key (by its Unicode scalars as sent, unnormalized: Swift's `<` on a String compares them normalized), as a Swift dictionary keeps no order. An operation's `traceparent` is
`00-<trace id>-<span id>-<flags>`, the ids random, the flags `01` on Android, which sends every one, and on iOS `01` for a sampled launch and `00` for any other. An iOS app's
operation also has a `tracestate`: `vigil=s:<service>;r:<rate>` (an app's service is its platform, `ios` or `android`), the rate written as the shortest decimal that reads back as it, in
plain digits with no trailing zero (`1`, `0.5`, `0.0001`), as `sdk/testdata/sampling.json` holds each SDK to, and it
is none for a launch with no settings, whose rate is no rate vigil set. It brings
no dependency that pulls further libraries into an app, since it serves other apps too (a Connect client once brought
okhttp, moshi, coroutines, ktor-http and kotlin-reflect into one); the one allowed is Kotlin's own serialization
(kotlinx-serialization-json, which depends only on the Kotlin standard library, and its compiler plugin at the app's
Kotlin version, 2.2 or later, which that library and the plugin need; the
generated file and each of the SDK's files that names `kotlin.time.Instant` opt into `kotlin.time.ExperimentalTime`
themselves, so an app's build sets nothing). An app takes it at a tag of this repository (`v<major>.<minor>.<patch>`,
one tag for both platforms). `start` never fails the app: a disk failure stops recording for the launch with one line
(Android `System.err`, iOS `os.Logger`), but on iOS for the settings of an install id before a new one, which a launch takes
none of whether or not they could be deleted, said in that line alone; a line logged before `start` is dropped with one line; a failed send is
reported once per failure streak. A null where an app's Java gives one for a text is written as `null`, and one for the attributes is none, as an exception's message is often null in the app's own `catch` block. What the device does never fails the app; a mistake in the app's own code or build
does, at its first run: `installID` before `start`, a release that vigil refuses (below), on Android 11 and later a Context with no ActivityManager, and a second `start` end the app (Android throws IllegalStateException, iOS traps), the last since a second
recorder on the queue would seal the first's lines and count a second session. Only a disk that fails stops recording: one that cannot be written, a file of the SDK's it cannot delete, as one left would be
sent again, a folder it cannot list, as it is no empty queue (what `java.io.File` answers by a false or a null, the Android SDK's Files.kt throws), or an `install_id` that is there and
does not read now (a disk's error, or iOS before the first unlock after a restart, which keeps an app's files closed): that
file stays, as it may hold the id, and a later launch reads it. So does Android's `start` where another process of the
app holds the lock an id is written under past a moment, as it waits on the app's main thread, or that thread is
interrupted as it waits. An `install_id` that was read and is no lowercase UUID
(empty, cut), or a directory in its place, is replaced by a new id on both platforms, said in
a `warn` line, `vigil.install status=unreadable_id action=new_install`, since the server refuses a launch that
names none and stopping would stop every later launch. One process records, the app's own: an Android app's other
processes and an iOS app extension record nothing (below).

**What an Android install sends** is everything: its launch, each operation that ends, each error's site once a launch, and
every exit record that Android gives, whatever its reason. A line under `ERROR` stays on the device, in one file over launches
(`ring.lines`, Ring.kt), the oldest out as the bytes of it pass `RING_BYTES`: sent, the lines would be most of an app's bytes, and are read only
where something went wrong. The file is cut to that bound once it is a quarter past it, so that a line costs its own writing and not the
ring's. A line is with the system as it is written, which outlives the process, and an empty line begins each launch's, by which the last
lines of the launch that ended are told from what the next one logs. The last `LINES_BEFORE` lines come with an error,
a failed operation and an exit record of the process before, whose own they are. A person who writes to support has met what no rule finds, so there
the app calls `sendLines`: the whole ring is sealed as one record, alone in its batch, and goes at once; one that still waits gives its place to it, as the
newer holds what it held. vigil finds them by the install's id, which the app writes into the mail.

An error is held until the next tick, with how often its site came meanwhile. The first batch of a launch is its start and goes
at once, with no record in it.
A batch is a file: its head, then one record a line, and a rename seals it, so a kill leaves a record in one batch and in no two. Each try of it has the same `batchID` and its own `sentAt`,
the device's clock as the call is made, which the file never holds, as vigil sets the times in it right by that. A batch that began longer ago than vigil takes a record of (`OLDEST_TAKEN_MS`) is
deleted unsent. What the SDK throws away is counted in a record `dropped`, by what it was: such a batch, one trimmed as the queue was full or that does not read
(`batches`, with what the counts in it had said), a record or an operation that a kill cut and a call of an error or an operation dropped as too much waited (`records`), and a line of either kind (`lines`).

**What an iOS install sends.** An install is sampled when the first 8 bytes of the SHA-256 of its install id, read as a
fraction, are under its service's rate; the trace ids it makes carry that as their sampled flag, and its rate in
vigil's `tracestate` entry with its service (`vigil=s:<service>;r:<rate>`), so a server follows it (5.4). A sampled install sends everything: its launch (a session), its lines, its operations and its problems. Any other
install sends its problems alone: a diagnostic of MetricKit's, a logged error, a failed operation and one
past its time budget, each with the last `contextLines` lines the device kept before it (a ring of the last lines,
which the SDK keeps on disk whether or not it sends them), and those lines count nothing (`weight` 0): they are there for the agent who reads the
problem; a context that would carry its problem's batch past its limit is left out, as the problem is worth more. The
SDK's own lines (a trim, a refusal) of a launch outside the sample go the same way, as a later problem's context. A site's logged error is sent once a launch, by every install, and an
operation's problem (a failure, or a run past its name's budget) once a launch for each name by an install not
sampled (a sampled one sends every operation), the first with how many times it came in the launch until it was sent, at the SDK's next tick (`tickInterval`; as the process crashes it is made a batch, which the next launch sends; a
launch killed before it sends it at the next launch with the count it had when written): an app's event is the launch that met it, and the `count` is shown in the brief and
feeds no count, as an app that fails in a loop would send thousands and one device's loop would outweigh every other
install's launches. A server counts occurrences instead (5.4), as its process lives for days. The settings come from vigil in every answer (`settings`: the rate, the threshold, each operation's
time budget), kept when the batch answered is the running launch's release (one an older release's launch left would
stamp them with that release, and the next launch would ask again), and `start` asks for them (`GetSettings`) when the last answer is older than the SDK's `maxAge` (a guess, measured on no app), is
in the clock's future, or was given to another release, naming the launch's release, environment and install, which the deploy rule reads (6.1),
so every install, sampled or not, tells vigil once of each release it runs. A launch's sampling is fixed at its
start by the settings kept then: an install that has none yet (a new install id, made for one that could not be
read, takes none of the id before it), or whose last answer is older than vigil holds a rate
(`rateHeldFor`) or in the clock's future, or kept in a file it cannot read, samples by none and sends its
problems alone, at the rate 1 and the threshold `error`, so a large app taking the SDK cannot flood vigil before it
has answered once.

Android's batches go to `POST /v1/SendBatch`, iOS's to `POST /v1/SendRecords`, whose settings come from `POST /v1/GetSettings`, each with the project's `app`
ingest key as `Authorization: Bearer`, answered 200 and the batch's `batchID` (`SendRecords`' with the settings), or a status and the error
shape, where a 400 that reads as the error shape alone tells each of the three SDKs to drop the batch, as each of the server's
own to a batch does (the 400 its HTTP library gives a head that is no HTTP has none, and is no word on a
batch). An answer that does not read is not vigil's, whatever its status: a captive portal's page,
or that of a proxy whose TLS or `Host` is set up wrong, whose 400 taken for vigil's would empty the queue, crashes too. The
batch goes again by its backoff, as behind a 5xx, so while such a proxy stands nothing behind the oldest batch goes
either. None of the SDKs follows a redirect, as what answers at vigil's
address may name any other, which would be sent the device's lines and the project's key: it is an answer that
stored nothing, and the batch goes again. A 429 or a 503 that names a time to wait (`Retry-After`, or `retry_after_seconds` in its error) has the Android SDK try again after
that time and not at a tick, at most after its longest backoff: vigil's own says a second, and a queue that waited half a minute for each would take an hour to go.

**An answer before the body is read.** A server that answers without reading the body, as Caddy does by `respond` and as its proxy does where vigil refuses at once,
closes the connection once some hundred KB of it are left unread, and the write of the rest breaks. On the JVM HttpURLConnection reads the
answer all the same (200 KB and 5 MB); on Android (API 34) it reads that to 200 KB, and that to 5 MB is lost, also when it is asked for after the
broken write or by `Expect: 100-continue`. The SDK takes such a call for a failed send, which waits by the backoff, and asks for the answer by no other call:
a batch is sealed at `SEAL_BYTES` and gzipped, so hardly one is past what such a server reads of it, and all that the answer could tell is the wait that a 429
names. Caddy gives the answer to any caller where it reads the body first: `vars read {http.request.body}` before a `respond`, `request_buffers` with a batch's size in a
`reverse_proxy` (seen with Caddy 2.7.6).

Android sends gzipped (`java.util.zip`); iOS sends plain, as
Foundation has deflate and not the gzip frame. Each
SDK has a limit of the whole queue (`queueLimitBytes`, `QUEUE_LIMIT_BYTES`), several times a batch's, so what is handed
over together (two MetricKit payloads, a launch's exit records) is kept and sent, and one order: every tick, the
start's among them, seals what is pending, deletes the oldest batches past that limit, and then sends. It does so
whether vigil answers, fails or has not answered yet, so neither an app that logs faster than its batches go nor
launches that each end before their first answer fill a device. The batch being sent is never among them, as its answer
alone deletes it, but its bytes count. The apps' SDKs read an answer up to `maxAnswerBytes` (`MAX_ANSWER_BYTES`), as what answers may be no vigil, and each SDK says at most
`maxReasonBytes` of its words. An answer that comes slowly or never ends fails its send, as it would hold up every other of the launch, and so does a
body that the network does not take. Both give a whole call `callTimeout` (`CALL_TIMEOUT_MS`), URLSession's own limit in Swift, and on Android a
`disconnect()` from a thread beside the call, as HttpURLConnection has a limit of each read alone. Each SDK waits a failure's backoff out by a monotonic clock, so a device's date set
back holds no send up, and makes no further call in the turn that took the failure, so a device that slept through the wait sends no later batch first, and awaits vigil's answer beside the queue or the thread that writes, one call at a time: a line,
an operation's begin and end and a platform's report that come while a send is under way are on the disk before its
answer (hazard 17), and a batch sealed meanwhile goes after it without waiting for the next tick. The SDKs' limit of a batch and
ingest's body limit are one number (`batchLimitBytes` in VigilWire), on the body as sent and as inflated; a
body past it is answered 400, since it will never fit, and the SDK drops it. The Swift SDK seals lines at `maxLinesPerBatch`, or sooner
before they pass half the limit, so long lines make more batches instead of one past it; a batch that would still pass
it (one line or one MetricKit payload past the limit) is never written, and a `warn` line of its own says what went.
Android's seals at `MAX_RECORDS_PER_BATCH`, what vigil keeps of one, and past `SEAL_BYTES`, so far under the limit that the largest last
record leaves the batch within it.
Batches are oldest first by a number that only grows, which a launch counts on from the largest in the folder: a device's
clock set right after it was ahead sends none early and has no trim delete the newer. On iOS a launch killed after it wrote a batch and before it
emptied the current files leaves the same records in both, and under another batchID vigil would store them twice. So the Swift SDK keeps
the id of the next batch of lines in `current.batch`, a file of the id alone and no batch itself, and a seal gives its batch that id. A seal writes in this
order: the ring, the batch, the current files emptied, a new id in `current.batch`, and only then is anything
appended. What a killed launch left had been sealed where a batch of the id kept is in the folder, and the next launch empties it; else it seals
it, under that id. A line equal in every field to one just sealed is so another line, and sent. A folder with no
`current.batch`, an older SDK's, is sealed under a new id, and so is one whose file holds no lowercase UUID, said in one line.
A trim on Android deletes the oldest batches, whatever they hold, as no batch is of lines alone but the one for support. One on iOS deletes log batches before starts and crash reports, oldest first within each, and says
what it deleted in one `warn` line:
`vigil.queue status=full dropped_lines=N dropped_payloads=M dropped_starts=K`, a payload being a MetricKit
payload, a logged error or a problem operation. That line is a log line
of the app like any other and goes with the oldest batches too: the trim that takes it counts it as one line, and the
numbers it carried are told no more. So what these lines say together is the least that was lost. The same line says, among its
`dropped_lines`, the calls of the app's (a line, an operation's begin) that either SDK drops as more than `maxWaitingBytes` of them waited for the
disk: an app that logs faster than it writes would else hold its lines in memory until the system ends it. An operation's end is
dropped by no bound, nor is a crash's own line, a MetricKit payload, an exit record or a call of `sendLines`. An iOS launch's `warn` line also says the lines a previous launch left unreadable (a
last line cut by a kill, a launch file it cannot decode), and among them the operations it was running. An iOS executable linked without an LC_UUID ends the app at `start`, as an Info.plist without
a version or a build, or with an empty one or one past `maxReleaseTextBytes`, does: no dSYM could be found for its frames, and vigil refuses a launch
that names such a release with 400, every batch of it, which nobody at the app would be told. An Android app with no `versionName`, or an empty one or one past
`MAX_RELEASE_TEXT_BYTES`, throws at `start` for the same refusal; its build is a number.

- **One source.** The API is a OneRPC schema under sdk/swift/Schema/v1, plain Swift no target compiles: `SendRecords`'
  and `GetSettings`' inputs and outputs, the types their fields hold, and the error shape (`ErrorBody`). checks/'s
  GenerateAPI writes from it, with OneRPC at an exact tag and sdk/swift the root its paths follow from,
  `API.generated.swift` in VigilWire (the types and the client the Swift SDK calls; a target of sdk/swift/Package.swift
  and of the root Package.swift, so the apps' SDK still takes nothing from outside, and the server takes sdk/swift by path for
  it), the server's `API.server.generated.swift` in VigilWireServer (`oneRPCAnswer` and the handler protocols, so a
  method the server does not handle does not compile; a target of sdk/swift/Package.swift alone, which HTTP alone takes,
  as no app needs it), and the Android SDK's `Api.generated.kt` (kotlinx.serialization types and the client, each
  `internal`, so an app that takes the SDK can name none of them). GenerateAPITests, in the gate's tests, fails while a
  generated file differs from what the schema generates. The wire format (JSON names, a missing or null key refused
  unless its field is `T?`, numbers, times) is OneRPC's and is tested in OneRPC on every shape it writes: no test here
  holds it, and no coder of it is written here. The servers' API is a second schema, sdk/swift/Schema/server-v1 (5.4),
  written the same way as VigilServerWire, which the root Package.swift holds too, for the servers' SDK, and no product
  of an app takes, and VigilServerWireServer, a target of sdk/swift/Package.swift alone; each module has an `API` of
  its own, so a file imports one of them alone.
- **The batch.** `batchID` and the launch's `installID` are lowercase UUIDs; `launch` holds `version` and `build`,
  `environment`, `osVersion`, `deviceModel`, `sampled` with the `rate` it was decided at, the `threshold` its logged
  errors were sent at, and `platform`, which is `ios` or `android` with what that platform alone has, and which names
  the service; `records` is the batch's records, each a `line`, an `operation` or a report (an `androidExit`, a
  `metricKitDiagnostic` or a `loggedError`), and a line sent as a problem's context names that problem's place in
  `records` (`contextOf`). An install with no settings yet sends `sampled` false at the rate 1 and the threshold
  `error`. Ingest (`Ingest.plan`) refuses with 400 a batch whose ids are no UUIDs, an empty `version` or `build` (no
  release is named ""), a rate under `SamplingRate.least` or past 1, or a sampled launch's rate its service has not held
  in the last `rateHeldFor` (its settings' `replacedRates`: the app key is in every app binary, and a forged rate would be a forged
  weight; a launch outside the sample sends nothing its rate weighs), an exit record's `traceBase64` that is no base64
  or a number of its past Android's 32 bits, a logged error under the batch's own `threshold` or whose JVM site holds no
  frame, a trace or span id that is not the lowercase hex digits of its length, or a line's trace id without its span id
  or the reverse, a line's `contextOf` that names no report or operation of the batch, or one a sampled launch sends (it
  sends every record of itself), a line or a `launchStart` of a launch outside the sample that is no problem's context
  (it would count where it was never sampled), a count under 1 or a negative duration, a threshold or an outcome or a
  logged error's severity it does not know, each naming its field's path; it skips a line of a severity it does not
  know, counted in the batch's journal line (`unreadable`); an `environment` other than `production` counts nothing; a
  key it does not know is ignored, so a later SDK's new field or list reaches an older server as nothing, never as a
  refusal. A batch without a field the schema does not write `T?`, or of a platform or a record of no known kind, is a
  400 too, OneRPC's, which names the field; the reports past `maxReportsPerBatch` are left out, with the lines sent as
  their context, and counted as `unreadable`; a field with a number that it cannot take, as an integer's with a fraction or a
  number past Int64, is named so too; a body that is wrong as a whole has no field to name, and its answer no `source`.
- **Every text of a caller has a length** (server/Sources/Ingest/TextBounds.swift), an app's as a server's, since whoever
  has a copy of an app has its key, and what is read later by a count of rows (a page of `logs`, a trace, the reports a
  setup brief searches) is only then of a bounded size. Where an SDK bounds a text too, the bound is that SDK's own or above it, which
  the gate holds, so what an SDK cut is not cut again, and ends as a text cut here does. No SDK bounds a name of the source (a file, a function, a class, a
  method, a binary), so an honest app's may be past the bound
  here. A longer text is cut at a scalar and ends in how many bytes went,
  `+N_bytes`, all within its bound, and the attributes past `maxAttributes` of a line or an operation are left out and
  counted in the batch's journal line. But a version, a build and a server's host past `maxReleaseTextBytes` refuse the
  call with a 400, as a cut one would name another release or machine; a report that names such a release of its own is
  left out alone, counted as `unreadable`. What the worker reads of a report is stored in `maxReadReportBytes`:
  the type and the message of every exception, as the last cause is the root, then the innermost frame of each, then the next
  of each, as far as there is room, with how many of each are left out, which `report` and a brief count and say. It
  is grouped by all of its frames; the bodies are as long as their batch, but for a Java
  stack's `maxStackBytes`, and are read one at a time.
- **A run of combining marks is cut, not refused.** Swift compares and hashes a String that is not ASCII by its
  canonical order, which costs the square of the longest run of marks in it, so MarkRuns takes what is past
  `maxMarksInARow` out of each run before a caller's text is a String that anything compares: a crash whose message
  holds such a run is kept. What is text whole is cut as it comes in, before it is stored: the JSON of every route's
  body once inflated, a server's batch, a tool's call and MCP's among them (`decodableJSON(_:_:)` in HTTP, whether a mark
  stands as itself or as an escape); in a batch, the MetricKit payload, whose JSON stands in the batch's as a text, and
  an ANR's text, which stands as base64; a query's value once percent-decoded; an uploaded R8 mapping and a
  registration's lines. A tombstone and a native symbol file are stored with what they hold, and each of their strings
  is cut every time it is read (Tombstone's `WireField.string`, DebugInfo's `string(decoding:budget:)`), as are a
  mapping's JSON headers, the names SwiftDemangle makes of punycode and the names CxxDemangle prints, whose arrays of
  characters are numbers in the mangled name and marks in the demangled one. The cut bounds a run and not a text: a
  text of a symbol file whose length nothing bounds is the key of a table or a set by its bytes (MarkRuns'
  `TextByItsBytes`), as a mapping's names are (Retrace's `Names`), so a look for it costs what the steps drawn for its
  bytes stand for, and two names of other bytes are two. A URL holds none, as NIO's parser refuses
  one that is not ASCII. Of a request's headers vigil reads four, each by its bytes: `Authorization`, before any key is
  known, and once the caller's is, the one that `CALLER_ADDRESS_HEADER` names (6.1), a batch's `Content-Encoding` and a symbol file's `Content-Length`. **One header's run
  is not cut**: after each request Hummingbird compares `Connection` with `close` as a String, at whatever length a header
  may have. vigil relies on the proxy in front of it to drop a client's `Connection`, which is for one hop alone, as Caddy
  does. JSON in UTF-16 or UTF-32, which Foundation's decoder takes and the cut does not read, is refused, and so is a
  gzip stream where JSON is read: a batch's that no `Content-Encoding` names or that was compressed twice, and any tool's
  call or MCP request, whose routes take none. Each is told in words of its own; MCP answers both, and a request
  past its bound on size, as JSON-RPC's parse error (-32700). A tool's call and an MCP request are read by one function,
  which cuts first (`readCallersJSON` in HTTP): the gate refuses `OneRPCWire.read` elsewhere there.
- **OneRPC refuses a run too**, with a 400 for a method's body that holds one in a key, or in the value of a field whose
  values the schema lists (`environment`, a severity, an outcome), by a count of its own (`OneRPCWire.read`); it
  takes one in any other text. The cut comes before it and leaves no run it refuses, which a test holds, so no crash is
  refused for a run. By the same call it refuses a body that would end the process that decodes it (hazard 19), before
  it is decoded: one nested deep, and one with a long number with an exponent. No SDK sends either: a batch's types nest a
  few levels, what an app or a platform wrote stands in it as text, and an encoder writes a number in a few digits.
- **The answer** to a stored batch, now or before, is 200 with its `batchID` and the settings, `SendBatch`'s with the `batchID` alone. An SDK takes nothing
  else for stored: a 200 without the `batchID`, for Android's with another's too, is the answer of something in front of vigil (Caddy gives an empty
  one where no route matches), which stored nothing, and the batch waits as after a 5xx. Deleting it would lose every
  report while one line of the Caddyfile is wrong.
- **A sampled launch is a session.** A sampled install's SDK seals a batch at `start` with `launchStart` true, whatever
  else the launch does; later batches of the launch have it false. The server counts a session, of weight `1/rate`,
  when it first stores a production batch with `launchStart`, so a retry (same `batchID`) counts nothing; an install
  not sampled sends no `launchStart`, and its crash is counted for its group and for no session's rate, as crash_rate
  reads the sampled installs alone, whose sessions and crashes are one population.
  A process Android starts on its own is a launch like one the user starts, and a session: Android starts the top
  activity's process again, with the same intent, when the process died in native code before the activity was
  resumed and its death reached the activity manager before debuggerd's report of the crash did (API 34: `Start proc
  … for top-activity` a few milliseconds after `has died`, with no `Force finishing activity` between), so an app
  that crashes there is at times counted two sessions and two crashes for one tap, which is what its user saw.
- **A logged error** is `at`, `severity`, `message`, `count` (its site's times in the launch) and `site`: `swift`
  (`fileID`, `function`, `line`) or `jvm` (`frames`, innermost first, at most `maxSiteFrames`, each `className`, `method`, `file?`,
  `line?`). Each SDK sends one a launch for each site, the first logged there at `ERROR` or above on Android and at or above the threshold on iOS, where it is a batch of
  its own; the line itself is a line as any other. Swift's `log` takes `#fileID`, `#function` and `#line` as default
  arguments, which a logger of the app's own forwards (DESIGN.md); Kotlin's takes `Throwable().stackTrace` at
  `ERROR` and above alone, past the frames of the SDK's class by its name at run time (R8 may rename it), so a
  logger of the app's own is a frame of the site. The SDK's own lines (the `vigil.*` lines, and the crash handler's
  `fatal` where an exit record or a MetricKit payload reports the crash) send none; on Android before 11, which keeps
  no exit record, the handler's `fatal` is a logged error at the throwable's frames (none for a throwable with none).
- **An operation** is `name`, `traceID`, `spanID`, `parentSpanID?`, `start`, `durationMs`, `outcome`, `reason?`,
  `attributes` and `count`; an app's operation is a root, as no request reaches an app. Its name is the app's own words,
  at most the SDK's `maxNameBytes`, as is an attribute's key; a value at most `maxValueBytes` (both a guess, measured on
  no app). A service has at most `maxOperationNames` (a guess, measured on no app) names, an app's and a server's
  alike: an operation of a name past them is stored and counted as `(other)`, its own name kept as the attribute
  `vigil.operation`, and `status` says so (`tooManyOperationNames`), as a name that holds an id or a raw path would grow
  the counts with traffic.
- `platform.android.r8MapID` is left out for a build R8 did not process.
- A time is OneRPC's, `Date` in Swift and `Instant` in Kotlin, the milliseconds since the epoch on the wire (`at`).
  A time outside the years OneRPC takes is its 400, which names the field in `source` too, so the SDK drops the batch.
  `Timestamp` (Int64 microseconds) holds every time inside them.
- `payloadJSON` keeps MetricKit's bytes exactly as Apple wrote them; the server stores them so but for a long run of
  combining marks, and decodes only the fields it reads. A
  payload names its own app version and build, which are its release, whichever launch sent it.
- `traceBase64` is the exit record's trace stream as Android wrote it; only the server decodes a tombstone, so
  neither SDK carries a protobuf library. A native crash's tombstone carries more than its crash: debuggerd writes in
  the process's logcat tail (`log_buffers`), its open files' paths (`open_fds`), its command line and the memory beside
  each thread's registers (`memory_dump`) or beside the fault (the signal's `fault_adjacent_metadata`), any of which
  may hold a user's data. Ingest keeps of it only the fields of Android 14's `tombstone.proto` that are none of those
  (Reports' `kept`; Tombstone's `KeptFields`): the signal, the causes, the threads' stacks and registers, the mappings
  and the abort message. A field a later Android writes is left out until it is read and named there, and a signal,
  thread or threads entry that is no message is left out whole, so a tombstone the worker reads is never kept with any
  of them. A native crash's trace that is no tombstone is not stored at all, the record saying why
  (`trace_left_out`), since it may hold the same. An ANR's text dump, every thread's stack, is kept but for its long runs of combining marks.
- Once the API is frozen (stage 27), a released method takes no field more, a `T?` neither, and none is renamed or
  retyped (`generate` refuses each): a new kind of record is a case of its enum, and any other change a method of
  another name, as a release sends what it was built with for years.

The SDKs differ where the platforms do. Android reads `getHistoricalProcessExitReasons` at `start` on its own thread
and sends each record it has not sent, at once (once what passes the queue's limit is trimmed), since an app
crashing at start never reaches the tick; that of the process before goes under that process's launch, whose crash it is, any other under the one that reads it; it plants `vigil\n<version>\n<build>` as the process state summary; it
reads the R8 map id from a frame of its own code; its uncaught-exception handler keeps the `printStackTrace` text,
and the launch that reads the record of that pid puts it in, waiting a day for the record, since Android writes it a
moment after the process dies. A crash whose text cannot be made (an exception that throws from its own message, no memory or
stack left) is kept and said by the classes of its chain and their frames, and each step of the handler runs whatever
the one before it threw. Only an Android app's main process records, the one its manifest's `<application>` names (the package's name where it names none): another of its processes
(a `:remote` service, WorkManager's or LeakCanary's, whose `Application.onCreate` calls `start` too) plants its release
and keeps an uncaught exception's stack in the main process's directory under its pid, which the main process's next
launch joins to Android's record of it, and drops its lines with one line; two processes on one queue would delete
each other's files and count two sessions a launch. Only an iOS app records, for the same reason: in an app extension
(a `.appex`, whose container is not the app's) `start` records nothing, said in one line, and its lines are dropped, said
once. iOS subscribes to MetricKit and sends each diagnostic payload; its environment is `debug` where the app's
build compiles the package with `DEBUG` set (the doc comment of `Vigil` says which builds do), else `production`;
it sends its executable's LC_UUID and the bundle's binaries (`platform.ios.appBinaries`), since a payload names a
frame's binary but not whose it is. Android's debuggable build is `debug`, any other `production`.

What the Android SDK reads from the device or the app is read up to a bound, so no batch it seals passes its limit and
no read holds the app: a line's message, its stack included, is cut at `MAX_MESSAGE_BYTES`, the stack by the rule of a kept
one below, so that a crash's own line and its error, all there is of it before Android 11, have its root (`withStack`); a record's trace is read up to
`MAX_TRACE_BYTES` and left out past it (a cut tombstone reads as nothing); a kept Java stack is cut to
`MAX_STACK_BYTES` with its root, the last that is printed, in it: each exception keeps its own line and its first frames, a chain of more
than `MAX_CAUSES` causes its first ones and the root, and a line says how many frames or causes went in its place
(`boundedStack`; a report's reader counts them, `sdk/testdata/cut-stack.txt`); which frames are kept turns on the frames alone and on no message, as a
group does; a record's description and process name at `MAX_VALUE_BYTES`, the launch's device
model and OS version at `MAX_FIELD_CHARS`; a summary past Android's 128 bytes is not planted,
and its records name no release; vigil's error answer is read up to `MAX_ANSWER_BYTES`; a record's trace is read only for
a record not already queued, as Android returns its whole history at every launch, and only once the record before it is
on the disk, as the traces of a history would fill a heap together; a record is known by its pid and
time, not by the newest time queued, which a clock once wrong ahead would leave hiding every later record. A send HttpURLConnection refuses by throwing (a header with a line
break, a permission) is a failed send, said once a streak, and a batch refused with 400 is deleted, said in a
`vigil.send status=refused` line once a launch for each reason (a launch vigil refuses would otherwise send that line,
refused in turn, at every tick), and a URL that is none or not http's or https's fails no
`start`: every send waits; whatever else is thrown on the SDK's thread that writes or on the one that sends (Android's
exceptions across IPC, an Error as the heap has no room left), stops recording for the launch with one line, as a disk failure does. A sealed batch file the SDK cannot decode is deleted unsent, on iOS said in
a `vigil.send status=refused` line, as a settings call refused with 400 is in a `vigil.settings status=refused` line
(asked again at the next launch); an iOS launch or line file it cannot decode is read as nothing, counted in the next
launch's line. OneRPC decodes a file as it does a body, so one that lacks a field not written `T?` (an older SDK's) is
such a file. The Android SDK reads each of its files by `oneRPCRead`, which refuses one nested past 64 levels before it
is decoded and throws one kind of error for whatever does not read, and says on `System.err` where and why it does not,
with none of its text.


### 5.2 CI and deploy steps

- `POST /api/v1/symbols?project=` with the symbol file as the body (at most `symbolFileLimitBytes`: a length
  declared past it is refused before a byte is read, and a body is cut where it passes it) and a `ci` token. The server
  reads the id from the file (the R8 mapping's `# pg_map_id`, each Mach-O slice's LC_UUID in lower case, an ELF's
  whole GNU build id in lower-case hex, as a tombstone's frame names it), so a release step needs bash and curl and no
  vigil command, and answers the ids it read. A mapping without `pg_map_id` is refused: nothing in the app would
  name it; so is a stripped binary, which names no line. So is a mapping with a broken line, the answer saying the line's
  number, what is wrong there and the line itself, cut: a class's member before any class, or a line that is neither a class, a
  member, a comment nor blank (`BrokenLine`, server/Sources/Retrace/MappingLines.swift). A comment or a JSON header of a form
  that vigil does not know is passed over, as R8's doc/retrace.md has a tool do. The look reads each line as a report does and
  keeps none, so a report finds no broken line in a mapping that was taken; reading it may still take more than its budget
  (hazard 10), as the look decodes no header and makes no table. What it cannot see is a mapping that was cut in the midst of a line
  whose rest is whole by its form (`    1:1:void m():7:7 -> ab` cut to `-> a`), or cut between two lines: it is stored, and
  the crashes of the classes past the cut keep their obfuscated names. The body goes to its file on the disk as it comes, stands there
  once, under `symbols/<project>/<upload>`, and each id's row names it. An upload of the same kind and id takes that id for
  its own file, and the other ids of the earlier one are read from there as before (section 4 has when a file is deleted).
  An upload whose rows are refused replaces nothing; one whose project was deleted meanwhile leaves no file and is
  answered 404.
  At most `mostUploads` are under way at once (`Uploads`): their bodies come side by side, and one at a time has its ids read, as
  that holds the whole file in memory. The others, whole on the disk, wait for that in the order they came whole. No body waits
  unread, as its connection would be idle and closed after `idleTimeout`, and nobody would learn that its caller went away.
  One past them is answered 429 (`BUSY`, `Retry-After`) unread, and so is one that still waits to be read at a stop; the words tell who
  runs the release step to run it again, as its curl ends with the answer printed. An upload that stalls, that is not whole
  within `wholeUploadTime` or whose caller goes away in its midst, loses its place, the first by the least rate of every body
  (6.1), so no body holds a place for longer than that time. The reading of its ids comes after it, and its caller may
  take a place again.
  A proxy in front of vigil may take less than vigil does and answer a large file with a 413 of its own: no answer of
  vigil's to an upload is a 413, its own refusal of a file past the limit being a 400, so nothing in the journal tells
  of it. `project create` says so beside the call it prints, and RUNBOOK.md's Install step 4 gives the way past the
  proxy.
- `POST /api/v1/releases?project=&service=&version=&build=` (a server's without `build`) with the commits, newest first,
  as the body, one whole SHA (40 or 64 hex digits) a line as `gitLogOfARelease` (server/Sources/Domain/Ingest.swift) prints them (LF or
  CRLF), a line of anything else refused: a registration. The step needs no previous release's name: a range starts after the
  previous deploy's newest commit, of the same service, which must be among them. An app's release step sends it last,
  so a release whose symbol files were refused is not registered; a server's deploy step sends it before the new release
  starts, so the deploy its first production record or settings call makes has its range. It makes a deploy of an app's
  release that is live already (6.1), and of no other, and CI never waits for a verdict.
  A version or a build past `maxReleaseTextBytes` is refused, as each call that names such a release is.
  `service=` is `ios` or `android`, or a server's own name (`isName`), which takes no `build=`: one sent with it is
  refused, as it is an app's registration under a mistyped name.
- `project create` prints the curl calls, the apps' SDKs' start call and the servers' SDK's configuration, which reads its
  key from the server's environment: a server key is in no code. A key or a token is in no program's words either, which
  every user of the machine can read while it runs: the calls are bash's and give curl the header in a file, and
  `key revoke` reads its key from the input (`theCallsProjectCreatePrintsAreAnswered`, `aKeyIsRevokedByItsInput`, and
  the repository's checks).

### 5.3 The agents

An agent gets vigil's answers, never its database: no SQL, no free text. Report text is client input, and whatever
an agent can run, a crafted message can ask it to run; so client text in any answer is fenced and marked untrusted.
What an agent needs and the brief lacks goes into the brief.

Of deploys an agent is told each service's newest by `status`, and of an older one what the briefs of its findings say.
An older deploy's verdict, the commits of a deploy that opened no finding, and a service's sessions or root operations
by hour are answered by no tool; RUNBOOK.md's queries read them on the server. An agent works from each service's newest
deploy and from the findings, whose briefs name their deploy and its commits, and every tool more costs its description
in each session.

Every answer is read as tokens by a session that pays for each one, so each is the least that lets the agent act and
says how to get more: a summary first, the detail by a query that names it, every answer bounded by rows and bytes and
saying what it cut. An answer is lines of text, one record a line with its fields in a fixed order, under one line that
names the fields, never a JSON object a record: the keys repeated on every record are most of such an answer's bytes.
The `AgentAnswers` decision target writes them (`Answer`): a head line of the tool and what it was asked as
`name=value`, with what the answer says of itself after it (no data, a partial window, what was cut), then a table for
each kind of record, `<table>: <field> <field> …` over its records. One space parts two fields, and `-` is a field with
no value. An answer past its bound (`maxAnswerBytes`, a guess, measured on no app) leaves out the last rows of its last
tables, and its head line says how many were shown and how the rest are read; a text past its column's bound says after
its closing quote how many bytes it left out.

One rule holds for a client's or an agent's text on every surface (the brief, a tool's answer): no character a terminal or an editor acts on rather than shows reaches it, each a question mark
in its place, by Unicode category (`isActingCharacter`: a control but tab and line feed, a format character such as a
bidirectional override or a zero-width one, a line or a paragraph separator), since an ingest key is in every app
binary and such a character reorders, hides or erases the words beside it. One function replaces them,
`withoutActingCharacters`, at each surface's one exit rather than field by field, so a new field cannot miss it: the
brief's fence, and the writer of every tool's answer. In a line of an answer a client's or an agent's text is a quoted
string with its quote, backslash and line feed escaped, so it can end no field and begin no line; the line that names
the fields marks which of them are a client's (`untrusted`), as the head line does with a `name(untrusted)=`. One
declaration both marks a client's text and quotes it (`Column.untrusted`, `Asked.untrusted`), so none stands marked and
bare; a word of the server's own that could not stand bare is quoted too, unmarked. A service's name, an instance's id
and a trace's id stand bare though a client sent them, as ingest checked each to a closed form that holds no space and
no quote.

- **One tool table** (the `Tools` target), read by both the CLI (`vigil <tool> --<parameter> <value>`, with `VIGIL_URL`
  and `VIGIL_TOKEN`) and MCP (`POST /mcp`, an agent token), and the one function that answers a call serves both. MCP
  reads each number through Decimal, which keeps the digits it was written in, up to 38. An argument is taken as it was given
  and never trimmed, as a name, an attribute and a line's text may begin or end in a space. The CLI prints the answer's
  body, and exits 2 for a refusal the call caused (a 4xx), 1 for the server's or the network's. Each tool's description
  is one or two sentences, as every session holds them all; how an answer is read (`readingAnswers`) is said once, in
  what MCP's initialize answers and in the CLI's help.
- **`status`**, the first call of a session: for each project and service, its newest deploy against the time before it
  (the verdict with why it is what it is and how many of what it found was left with no finding then, the exposure, the crash
  rate of an app, the error and failure rates, and the `maxMovedOperations` operations whose failures or p95 moved most, a guess, measured on no app), the open findings by
  rule, and the server's own status. The two sides are the last of the deploy's window and as many minutes just before
  the deploy, `comparedWindow` of each at most (`comparedMinutes`; a guess, measured on no app): an app's whole window
  is weeks of every operation's minutes, read at each session's start. The verdict is of the whole window, and the head
  line says so. Two sides are written `before>after`, `none` for one that held nothing to count, and errors of a side
  where no session or root was sampled, which have no rate, as their count. A `+` after a value, as in `none>7%+`, says
  that it is at least that, as the head line does (`atLeastLegend`), and is no `>`, at which a reader parts the sides.
  A deploy is shown whatever its age, but its counts go after `keptDays`: once a minute of the time before it is older,
  nothing is compared, `not_kept` stands in place of the sides and the head line says why. Where the time before holds
  the service's previous deploy too, the row says when that was, as that side is of no one steady release. An
  operation's move is weighed by the square root of its runs (`movedMost`), so one failure of a rare one is no larger than a tenth of a busy one's, and a p95 moved where a
  rule would call it slower (`isSlower`), either way. One call reads the operations of services while their names are
  within `maxComparedNames`; of the others the row says `unread`, and the head line of how many: every service's would
  run past `queryTimeLimit`, which answers nothing. The server's own status is what no finding holds, so no agent has it
  as work, decided from values by `standingStatus` (the `Findings` target) and each worded once: `reportsWaiting`
  (reports waiting longer than `backlogStaleAfter`), `reportsFailed` (reports whose read failed), `unsymbolicated` (a
  service's unsymbolicated errors of the last `untrackedWeek`, with how many files they lacked and the first
  `maxNamedFiles` of them, those still missing first (`isMissingFile`: the project has no file of the id, and its binary is
  not declared symbol-less, asked of the file itself, as a release that is full has no gap of it), both numbers "at least" where an error lacked more than its row names
  (`isAtLeast`), of which nobody knows whether they are missing; it names the setup item's brief while one is missing, the
  newest kept report that a file which was there and could not be read left unread, where there is one, as until that is
  mended the file may leave its release's later crashes unread too, and `report` says of it why, and once none is
  missing says that these errors stay unread and when the line goes, 6.5), `noSignal` (nothing ever arrived
  for a service, or for a project that has none), `staleSignal` (nothing for `signalStaleAfter`), `noDeploy` (a service
  sends, and no release of it became a deploy), `unregistered` (an app's live releases that were never registered, so no
  deploy, with the release step's call that registers the last met, and that only one the agent made is registered, as
  anyone who has the app can send a made-up version; one that was live before the newest deploy
  was made is left out, as registered now it would be the newest, and as a version that made-up calls named leaves the line
  so at the app's next deploy; 6.1 says which release this leaves unnamed), `unsettledFix` (a fix no deploy settled, 6.5), `setupGap` (how many
  gaps the release steps left, at least so many where a release lacks more than are read of it, by the setup item's id), `tooManyOperationNames` (a service past `maxOperationNames`, with its newest
  names counted as `(other)`) and `dayFull` (a project's day that did
  not store all that came, 6.3: since when it stored problems alone, and nothing; what is counted all the same; the
  service that sent the most rows where the rows reached the bound, and the one that sent the most bytes where the bytes
  did, those of dropped bodies too; how much of that a lower rate lowers, and the
  origin whose rate sampled the most of it, none where nothing of it was sampled, as a server's rows from an app's traces are
  lowered by the app's rate, not its own; and what to do where a service should send less). It works out no rate that would hold such a day: that hangs on
  how the day would have gone on, which nothing measures. The newer of today and yesterday is told, whatever was mended
  since, as what it did not store is missing all the same; a day that bodies filled which the worker has dropped since says
  so, as it holds less than its bound. An app's key is never to be revoked for it, which stops every installed build.
  `tooManyNewGroups` is a project whose day, today or else yesterday, made `maxNewGroupsPerDay` groups: an error whose
  group would be one more is in none (6.3).
  `tooManyNewReleases` is an app on which
  the calls of today or yesterday named `maxNewReleasesPerDay` new releases that nobody registered, the newer of the two
  days, said beside `noSignal` too, as its first batch may be the refused one: until the day is over each call whose own
  release is one more is refused, and the install's later batches wait behind it (6.1). `tooManyDebugIDs` names the last met of a service's releases
  that hold `maxDebugIDsPerRelease` debug ids and that a call named in the last `untrackedWeek`: any other id was left out,
  so a file that only such an id is of is in no gap, and a release step uploads its files whether a gap names them or not.
  The head line says of how many releases no gap was read (section 4).
  At most `maxStatusBytes` (a guess, measured on no app): the projects with the most to
  say are one line each until the rest fit, naming `status --project <slug>`, which answers that project whole, under
  the bound of every query's answer. Of more projects than have a line each the head line says how many are not shown,
  and that no call lists them.
- **Work**: `findings [--all] [--cursor <id>]` begins with one line saying how many status lines stand, read with
  `status` and never repeated here, as a session calls both, and lists what an agent can start now: open findings, and
  each project's setup item while it has a gap or a line `tooManyDebugIDs` of `status` stands of it, both of one reading, so
  that the two answers agree; one line a finding (id, project, service, rule, opened, its rate, its
  state with `--all`, subject's title); the rate is its evidence's, of the deploy's look it stands for (6.5): what the
  time before predicted and what the look found, of what the rule counts over, or of a duration and a volume the two
  values, and of the daily pass's week, before it opened the finding, the one it found; the head line says so of the
  rules on the page (`rateLegend`). A page holds `maxWorkRows` findings by id; its last line names the cursor of the
  next (the findings after that id), and the setup items come on the page that ends the findings. A page read after a
  cursor names it, and one with nothing after it says that no finding after that id is open and names the call that
  reads from the first, never that none is open. `brief --id`, `fix --id --commit` (refused for a commit a deployed
  release registered; the commit is required, a whole SHA, as MCP runs no git and a short one matches no registered
  commit; which one, the tool's help, a refusal and a brief say in the words of `fixCommit`, server/Sources/Domain/Values.swift), `note --id --text`, `dismiss --id --reason`, `reopen --id --reason`. An id is a finding's number or
  `setup-<slug>`. A note's text and a verb's reason hold at most `maxVerbTextBytes` (the tool table's, so the CLI and
  MCP refuse a longer one in the same words): a finding's brief shows its log. A verb is a POST whose arguments are its
  body, one JSON object as MCP's tools/call takes (the CLI sends it so; a query's arguments are the URL's query), since
  the HTTP parser answers a URL past its length with no words; it is counted in its own transaction; a refused one is
  counted after it.
- **The setup item** is `setup-<project slug>`. A gap is a production release's (one a production instance sent, and that
  a call named in the kept days, as every install of an older one is silent; a
  batch of another environment names no debug id, as a debug build's binaries are not the release step's): an app's
  live release with no registration, no deploy made since it was live, a server's deploy with none, or
  a debug id of the app's own with no symbol file. Its brief lists each gap with the step that fills it, the project's name in the step's URL,
  and the releases that `tooManyDebugIDs` counts, whose other files it cannot name: while there is one, the item stands
  with no gap too, and says that a file may be missing. An
  app's gap may be of a version that someone who has the app made up, a missing symbol file after one install that says
  so, and registered it would be the newest deploy: the brief says so, and that the gaps to fill are those of releases the
  agent made. The registration such a one lacks is no
  gap from the app's next deploy on; a symbol file that it lacks stays one. The commits a step registers are those of
  the build, never of a later `HEAD`, whose fixes the build does not hold. A missing
  symbol file has two ways out, and the gap's step says both: the release step uploads the file, or, for a binary
  no symbol file exists for (a vendor's library shipped stripped), a person declares it symbol-less with the admin
  command the step writes out, the project's and the binary's names filled in (`declareCommand`; only for a native
  binary whose name a frame said and `isBinaryName` takes, so a name a client crafted writes no word of the step).
  A declared binary's ids are no gap, in every release, those that named them before the declaration too, as a gap
  is computed when read. An R8 mapping has no such way: the app's own mapping is always the release step's to
  upload. `fix`, `note`, `dismiss` and `reopen` refuse the setup item, saying it leaves the list when
  the missing file is uploaded, its binary declared or the registration arrives, an app's also at the app's next deploy,
  or once no call has named its release for `keptDays` days, until one does, that only a release the agent made is registered, and that a full release keeps the item until no call has named it for a
  week. Until then, the errors that need
  the file are unsymbolicated (6.2): they open no finding, and their release's deploy neither passes nor verifies a fix (6.4),
  which `status` says with their count and the files.
- **The brief** is a `Brief` value (the `Brief` decision target) built from values and rendered to Markdown, at most
  `maxBriefBytes` (a guess, measured on no app: a session reads several in one sitting), the same bytes for the same
  data (no time relative to now, no locale). Its sections:
  - Verdict: the look's or the daily pass's numbers, estimated, with those sampled beside them. Of a finding the daily
    pass opened, also the newest look of a deploy that has found its subject risen since.
  - Suspect commits: the range of the deploy whose look the verdict shows. A finding the daily pass opened, which no
    look has found risen since, has none: of the looks that saw its subject again and found no rise (one event of a
    crash in the window that judges its fix, or after a baseline) this section says the newest, with its deploy's
    release, and how many other deploys' did.
  - Subject: a group's title, first release and events by release; an operation's count, failure rate and p50 and p95 by
    release, and its most frequent failure reasons.
  - Earlier findings, of its subject, one a deploy verified with that deploy's release as Notes gives it.
  - Crashes by group, for crash_rate: the deployed release's crash and hang groups, as an app that logs many errors
    would push its crashes out of the list.
  - What its events ran on, for a group. A section of another kind of subject is left out, never said to be empty.
  - Samples: the subject's first read report or operation and its newest, each with its trace's operations, each under
    the one it began in, and the lines beside it. An app's are its instance's last `sampleLines` in the
    `sampleLinesWindow` before it, by the instance's clock, which wrote its lines too, as an error logged offline
    arrives long after; a platform's report, which a later launch sends and only an exit record of which has a time of
    the client's, by the same time before it arrived. A server's made in a trace are the trace's lines in every service,
    those of warn and above kept first: its process works for many requests at once, so its last lines are mostly
    another's.
  - Missing: the release step's gaps of the releases the brief names, and each thing the brief leaves out, with how many
    of how many are shown and, where another answer has the rest, the call or, where Next or the sample gives its
    arguments, its tool.
  - Notes: the log, a deploy's look, and the deploy that verified a fix, with that deploy's release where the Verdict
    shows another's. A note is answered here alone, so it is whole while the brief has room, and says how many bytes
    were cut where it has not.
  - Next: what the finding's state asks for and, of an open one, the queries that read further, each with the arguments
    that name this finding's and what its answer has of it: its group's (of a crash rate, the group with most crashes)
    or its operation's since what opened it, and its newest sample's `report` (which says whether the sample's body is
    still kept), `trace` and `logs`. A finding that is fixed waits for a deploy, and names those that held the commit
    and settled nothing, with their releases while the brief has room, the newest first to stay, and says there how many
    it gives or that it gives none, and where the Verdict shows one of those deploys, that it leaves its release to that.
    A verified or dismissed one waits for nothing. None of them names a query.

  The brief tool answers it as the body (`text/markdown`), which MCP hands the model and the CLI prints; its refusals
  keep the one error shape. Every text a client or an agent wrote (titles, messages, frames, versions, devices, debug
  ids, lines, attributes, notes, reasons) is cut by bytes, says how many were cut, and stands only inside a fence marked
  `untrusted`, its backticks made apostrophes and every acting character a question mark (above), so it can close no
  fence and write no heading or instruction of the brief's. A fence holds a list, or one note or reason; in a list a
  text is a quoted string, by the function that quotes one in an answer's line, so it ends no field and begins no row.
  An operation's name, which a query takes, stands in Subject alone, and Next points at it, or says that it cannot be
  asked for where Subject cannot show it as it is stored.

  A list shows `maxBriefListRows` at most (a guess, measured on no app), of releases the newest. To fit, the rendering
  keeps fewer samples (the newest last), frames, operations (the sample's own first), lines, notes, gaps and releases
  of the deploys Next names in steps down to a floor every list and text of which is cut by count and bytes; the step before it still shows the newest
  sample. Of a longer chain than `maxExceptions` the last, the root, is shown beside the first ones, and the causes between them are counted where
  they stood. An exception's frames are cut to the innermost, where it happened, whoever's it is, then to those known as the
  app's own, then to the innermost of the others, each run of those left out counted where it stood: a platform's stack
  holds a dozen frames of the system between the app's two ends. Known as the app's is a frame of its source, one a
  symbol file named or was tried on (an app uploads those of its own binaries alone), one of a binary its iOS app
  listed, as its grouping read them, and one inside its APK; a Java frame of a release that names no R8 mapping is the
  one not told apart. A native frame names its binary by its file's name, and `report` by the whole path. A symbol file
  that named no frame is numbered at its report's end, as many frames of a report lack the same one, with why in
  `report`'s words (`LackedFile.State`): it is missing, or it was uploaded and does not parse, holds no slice of its id,
  is past its budget (uploading it again changes nothing: it is right where the build wrote it, and the journal says
  which bound it passed) or names nothing at the frame. `brief --id setup-<slug>` lists the setup item's gaps with their steps (the words `Setup`'s `Gap.step` holds for `status` too)
  and, under a missing symbol file, the ids of the newest `maxLackingReports` reports with a kept body one of whose
  frames lacked it, each read with `report --id`: an unsymbolicated error is in no group, so no query lists it, and the
  brief is where whoever fills the gap finds the bodies 6.3 keeps. Each rule's golden file is
  server/testdata/brief/<rule>.md, rewritten by `RECORD_BRIEFS=1` on BriefTests.
- **Five queries** with typed, closed parameters, each needing what it reads (a project and a service, or an id), so
  none answers a whole table. A query exists only where the brief cannot know the window.
  - `groups`: a service's groups with their `outcome`, events and installs, of an app, or processes, of a server, in
    the window and by its newest releases, those with most events first; with `--group`, the group, its newest reports
    (each one's id, whether its body is kept, its instance and its trace) and its events by hour.
  - `operations`: a service's operations by name and release: count, failure rate, over-budget rate, p50 and p95, and
    its problems, those with most problems first; with `--name`, by release and by hour, and its kept problems'
    reasons, each with the newest one's trace.
  - `trace`: one trace id's operations as a tree, its errors and its lines, across the app and the servers of the
    project, each kind by time within its place. The times of a row are its own instance's clock's, so a server's may
    stand before the call that made it: the tree says which began in which, by the parents the clients named, and no
    time is moved. An operation whose parent is not stored is at the top, its parent `?`. Where operations name each
    other as parents in a ring, the first of them by time is at the top, its parent `ring`, and each is shown once. Past
    its rows a trace shows its problems with what they ran in, and its lines of warn and above, before the rest, and
    leaves out lines before operations, as `logs` has those, over the time the head line names unless the instances'
    clocks stand further apart than a window of `logs`; what it left out of the problems and of those lines it counts. A
    client chooses a trace's id, so one read takes `maxTraceRows` of a kind in a service.
  - `logs`: a service's lines, oldest first, in a window of at most `maxLogsWindow` by their instances' clocks, which
    may end before the kept days, as those bound a line's arrival by the server's: the head line then says that a line
    of that time is there only where its instance's clock was behind; filtered by a minimum severity, an
    instance, an attribute's whole value (`--attr key=value`, split at the first equals sign) or a text the message
    holds, letter case told apart. A page is `defaultLogsPage` lines unless `--limit` asks for up to
    `maxLogsPage` (the window, the page and its bound are each a guess, measured on no app); the next starts at the time
    of the first line left out, past how many at that time were read. A long message is cut in a page, and shown to
    `maxLoneLineBytes` alone.
  - `report --id`: a report's exceptions, of a longer chain than it shows the first and the last, each by its number in the chain, and
    their frames, the innermost of each, then the next of each, so what is cut at the end is no cause's place of failure; with the symbol files that left a frame unnamed, those of the frames
    shown first and then those of every other frame of the report, of which the ones that could not be read stand before
    the rest, as `status` sends its reader here for them, and which give way to the frames where the answer has no
    room; then the body its client sent, in parts at its lines' ends: the first few beside the frames, which were read
    from it, and the rest by `--skip`. What is cut of a report's exceptions and frames its body has, those too
    that are past what is read of an exception or a chain, or past `maxReadReportBytes`, and so not kept beside it, which the head
    line counts; once the body is no
    longer kept no call answers it, and the head line says so.

  Of the lists of groups, a group's reports, operations, lines and a body's parts, one a page holds part of ends in a
  `next:` line, the call that reads on: its `--skip` is how many rows, or parts, were read, as a page's rows have an
  order of their own and no one id to go on from, and its window the one this page read, so a later page is of the same
  rows. A report read late still counts at the minute it arrived in, and may move a group between two pages: a page is
  of what is stored as it is read, and a session that must have every group reads the pages again. A page holds one row
  at least, whatever the texts beside it, so that call always goes on. Of every other list the head line says what was
  cut and what has the rest: an earlier `--to` has older hours and releases, `logs` a trace's lines, the body a report's
  exceptions and frames; a report's further symbol files, a trace's further operations that ended ok, and an operation's
  rarer reasons, no call lists.
  What the rows of a table share (a release, an instance, a trace) is a small table before them, named by its number, so
  no row repeats a commit's or a trace's whole id. Counts are by whole minutes (installs by whole hours), each estimate
  with those sampled beside it as `estimate/sampled`, the problems whole. Every answer's head line says `no data` for
  empty (zeros read as a quiet hour), `logs` and `trace` with the project's day of that time that was full, where there was
  one, where a partial window starts, and what cut it; a window that ends before the kept
  days is a refusal, but of `logs`, whose times are not the server's. A window is `from`/`to`, the last
  `defaultWindowHours` when left out, echoed in the head line; that of the counts then ends with the last whole minute,
  as the one still filling would order a list anew between its pages, so a `from` in the filling minute is refused, and
  the refusal says where the window ends. A time is written and taken in one form, ISO 8601 in UTC with milliseconds
  where it has any (`shown`, `time(shown:)`), so one an answer printed is the next call's argument as it stands. An
  argument given twice, at the CLI or in the API's URL, is refused, as one of the two would be left out in silence; in a
  JSON object, a verb's body or MCP's arguments, the reader of JSON has left one out before vigil sees it. One given
  empty is refused too, as an answer to the call without it would be of more than was asked, and so is a note's text or
  a verb's reason of spaces alone (`Parameter.Kind.prose`), which tells its reader nothing. A refusal says what the
  argument takes, an empty one's too. The CLI refuses what is no argument itself, in the words it says back quoted and
  cut the same way, and names an address that did not answer, or answered with a redirect, without its query, which
  holds a call's arguments.
- **One error shape** everywhere, App Store Connect's: `errors[]` of status, `code`, title, detail, `source.parameter`,
  and `meta.retry_after_seconds` in the body (and in `Retry-After`), since MCP hands a model the body alone. A tool's
  refusal, and every other route's, says a caller's text back as an answer does a client's, quoted and cut
  (`shownArgument`), an argument's name in `source.parameter` too where the tool takes none of that name: an agent passes
  on what it read, and a call holds up to its route's bound of it. What a query searches for (`Parameter.Kind.searched`), which an
  agent takes from what a user said, is in no line of the journal, though a refusal says it back: the `tool` line of a refused call has the
  refusal's words without it, of one that the database had no time for what it asked too, and the names of the searched arguments left out
  (`ToolCalled`). `code` is an enum, `ErrorCode` in server/Sources/HTTP/Errors.swift, which lists them: `QUERY_TIMEOUT` is
  never retried unchanged, `BUSY` is retried after its time. Its privacy thresholds and noise are not taken: they would
  hide what debugging needs.
- Agent reads run on the pool's read-only connections, each interrupted past `queryTimeLimit` and answered
  `QUERY_TIMEOUT` (504; the CLI exits 1, as the call was no mistake), which names the arguments that would have read
  less: the last quarter of the window it asked (of a window of counts from the first day kept, and of one that ends
  later than now up to now), one operation, one project, lines of warn and above. Of a service that stores
  `rowsPerProjectDay` rows a day no call passes it, measured on a database of `keptDays` such days whose service ran each
  of `maxOperationNames` names in every minute, for itself and for a service that calls it, beside 1.5 million reports
  in 200 groups, 5,000 findings and traces of 12,000 operations: the longest, a list of operations over all of them,
  adds up each minute's durations of each operation it lists, which it reads side by side as `operation_minutes` is kept
  in its key's order (4). A reader in WAL mode never waits on the writer, so a read answers `BUSY` (503, with when to
  ask again) only when other reads held every reader for that whole time and it never ran (the lever's `crowded`). The
  interrupt is held on a Store of the test's own, and the answer through the entry points by `DATABASE_FAILS_WHILE`'s
  `late` (5.5), since a read that really runs that long is no test.
- **Every tool call is counted**, refused ones too: a journal line (tool, token, duration, outcome, the answer's
  bytes) and a `tool_days` count, in the call's own transaction for a verb that writes, and in one of its own after a
  query, whose read runs on the read-only pool. `vigil-admin tool-calls` prints each tool's calls and bytes over
  the days it keeps, so a query nobody calls is found and removed, its answer moved into the brief if a brief needs it.
- **No page.** The server serves no HTML, signs no one in and keeps no session (`GET /` is a 404 of the one error
  shape); configuration is the CLI and the environment. A `HEAD` of any path is answered as its `GET` without the
  body, so an uptime probe that sends one reads the status a GET would and writes no `api: refused` line.
- **MCP** answers a request whose body it refuses in JSON-RPC, as a client may show its model no other answer, and writes
  the same `api: refused` line for it as another route does.

### 5.4 The servers' SDK

A server takes `VigilServer` (sdk/swift-server) by this repository's git URL, at the same tag as the apps' SDKs, with
the package trait `Server` (DESIGN.md has the lines). SwiftPM reads the root's `Package.swift` alone of a package taken
by its git URL, so that one manifest holds both SDKs, and it must cost an app nothing: each product of a package that
`VigilServer` takes stands under the trait, which is off by default, and SwiftPM then resolves none of those packages,
so an app's Package.resolved pins vigil alone (`anAppThatTakesThisRepositoryPinsItAlone`). A server that forgot the
trait would be told `no such module 'Logging'`, which names no trait. So `VigilServer` there depends on a target of one
`#error`, `VigilServerTrait`, which SwiftPM compiles before it and which gives the line to write
(`aServerThatForgotTheTraitIsToldTheLineToWrite`). The SDK's sources are built by two manifests, the root's and
sdk/swift-server/Package.swift, as its tests run on Linux too, which builds no `VigilSDK`; the gate holds their packages
equal. The second holds `VigilServerTrait` too, as `VigilServer`'s sources import it, and has its own trait `Server` on
by default, as its packages are always taken. vigil's own server takes the second by its path, `TracedServer` with it:
SwiftPM refuses two targets of one name in a graph, and the root's and sdk/swift's are named alike.

It is a swift-log `LogHandler` and a swift-distributed-tracing `Tracer` and `Instrument`, bootstrapped at the server's
entry beside whatever handler the server already logs to (`MultiplexLogHandler`), inside `Vigil.run`, which is given the
whole of the server's life, sends while it runs and once more when it has ended, a stop by a cancelled task included,
and throws what it threw (DESIGN.md, A server's setup); so every logger call and every span
Hummingbird's `TracingMiddleware` and other libraries on that API make reach it with no other change to the server's
code. It is configured with the vigil URL, the project's `server` ingest key, its service's name, its version (the
commit) and its environment, and makes an instance id at each start; its host is the system's name for the machine
unless the server gives another. It takes the packages and products of `serverSDKPackages`
(checks/Sources/GateChecks/RepositoryChecks.swift) alone, which the gate's dependency check holds: AsyncHTTPClient
sends, as URLSession on Linux is FoundationNetworking, a separate implementation over libcurl. Each is asked for by a
floor (`from:`), as a library that pins one version refuses every server that has another; the floor is the version
server/Package.swift pins, on which the acceptance tests run the SDK, and its own tests and the root's build run on the
server's versions too: the gate holds sdk/swift-server/Package.resolved to them, and builds the root on a copy of it.
The root's own is not committed (.gitignore says why).
swift-nio is what AsyncHTTPClient is built on, so in every build that has it, and is named because a request's method
and body are its types, whose members a file may read only of a module its target names (`MemberImportVisibility`).

It speaks an API of its own, sdk/swift/Schema/server-v1, apart from the apps', as a released method freezes every type
it holds and no app needs a server's: `GetServerSettings` at its start and whenever vigil's last answer, a batch's too, is
a day old (`settingsMaxAge`), naming its release (its version, no
build), environment, instance and host, and `SendServerRecords` batches of one process, each with a `batchID`, so a
batch sent again is stored once. Both answer its settings and, of every service of the project, the rates it holds with
those it replaced in the last `rateHeldFor` (the carried rates it follows), so a rate set an hour ago is followed from
its next batch. A batch holds four kinds of record: a part of a trace, its spans and lines of this process under the one
sampling decided for them; a line written in no span, sampled by itself at the service's own rate, with the lines before
it when it is a logged error; a count of problems past the cap; and a line of the SDK's own, sent whatever the sampling
and weighing 1. What is outside the sample names no rate, so a process with no settings yet claims none. A logged error
is a line with its site, and a span says itself whether it ran past the budget its process held, since `service set` may
have changed vigil's. `Ingest.plan` refuses a batch with 400 (`IngestRefusal` lists why), a service that is no name
(`isName`) or is an app's among the reasons, as a server's batch would write into that app's service; a line of a
severity it does not know is skipped and counted, but a logged error of one refuses the batch, as a problem is never
left out in silence; the logged errors past `maxErrorsPerServerBatch`, more than the SDK can put into one batch, are left
out and counted there too. The 400 drops every request the batch holds, so the SDK sends nothing that earns it: its set-up
refuses a service, a version or a host the plan would, before the server serves (and a version or a host of more
than `maxSetUpBytes`, as both go with every batch, and a full one would then be past ingest's limit; and a text in the
key's place that vigil makes no key of (`isKey`), as the key's bytes are replaced wherever an answer repeats them, and a
short text's would be found in a good answer; and a URL that holds a user or a password;
nothing the SDK says holds the key or a URL's user or password), a span a library named "" goes as
`unnamed`, and a duration is read off a clock that never steps back. A rate or an origin vigil does not hold is no such reason, as a process cut off
from vigil cannot know its rate was changed: what was sampled by it is stored as outside the sample, its problems
counted whole and the rest as their context, its origin the server itself where the project has no service of the name.
What is outside the sample with no problem is not stored, whoever said it was; the batch's journal line counts both
(`rate_not_held`, `left_out`). The SDK takes settings older than `rateHeldFor` as none, as the apps' do. Its settings
(the rate, the threshold, each operation's time budget) are vigil's, set by `service set` as an app's are, so a server's
are changed without a deploy; until it has them it sends its problems alone. Its queue is in memory, sent each
`sendInterval` and at a graceful stop, for `stopTimeout` at most: a process that dies loses the records of its last
seconds, as a server's own crash is not vigil's to see (9). A batch vigil did not answer as stored, its whole answer
within `requestTimeout`, is sent again as it was, under its own id, after a wait that doubles to `maxBackoff`; one it refused, by a 400 with its error shape and by no other answer
(5.1), is dropped, and a call for the settings it refused so is made again a day later. The queue and
the traces held (below) have at most `maxRecorderBytes` together (a guess, measured on no server), the batch on its way
among them, each record counted at no less than the bytes it is sent as. Past it the larger of the two gives way. Where
that is the held traces, those held longest are released (below), one after another, until the two are under the limit or
the held ones are no larger than the queue. One of the sample only moves to the queue by it, which makes no room, so one
record past the limit may release up to half of the limit in traces, and then drop the queue's oldest. Where it is the
queue, its oldest records go, and a `warn` line of its own at the head of the next batch says what went in the apps' words,
`vigil.queue status=full dropped_lines=N dropped_payloads=M dropped_starts=0`, so one query reads every SDK's trims.
No trim takes that line, as it is in no queue, but it goes with its batch where vigil refuses that or a stop loses it, so
here too the numbers are the least that was lost. A
refused batch, and a refused call for the settings, is such a line too, in the apps' words; a batch's with how many were
refused since the start, and only at each doubling of that count, as its reason names a record's place and value and may
be a new one each time. What vigil cannot be told, as
it does not answer (a send that fails, once a streak, and what a stop lost), is a line on the process's standard error. So
is a bootstrap the server forgot, as vigil sees such a server ask for its settings and send nothing: its status says that
no batch ever arrived (`noSignal`), as of one with no traffic, and no setup gap names it. Where neither a line nor a span was recorded, the line gives the missing
calls to write, `bootstrapWait` after the start and as `Vigil.run` ends, but where the body threw, as it may have ended
before them. A quiet server that is set up is known by having asked its `Vigil` for the handler and the tracer, and is
told nothing. A round of sends ends with the batch that took all that
waited, and what is recorded meanwhile waits for the next, so a server that records without a pause sends each
`sendInterval` all the same. A logger call and a span's
end hand their record over and return: neither waits on the queue, the network or a lock held across a send, and neither
throws, as both run on the server's request path. The SDK's own sends make no record: its AsyncHTTPClient is one of its
own, handed no Logger and no Tracer (left alone it takes the one the process has set up when it is made), so a send can
never be traced, sent and traced again. An `app` key is refused for a server batch, and a `server` key for an
app's, as any app binary holds an app key and one forged record would make a service or deploy a release.

- **A line** is each logger call at its handler's level or above: its time, its level read into the four severities
  (`trace`, `debug`, `info` and `notice` info, `warning` warn, `error` error, `critical` fatal; swift-log's `notice` is
  a normal event worth noting, not a warning), its message, its metadata as attributes (the logger's label is none), and
  the trace and span the call was made in. The metadata is the server's own words and is sent as it is, but for two keys
  of Hummingbird's `LogRequestsMiddleware`: `hb.request.path`, under which it writes each request's whole URI, and which
  is cut as a span's `url.path` is; and `hb.request.headers`, under which it writes the request's headers, those that
  the server has it write, a dictionary that `authorization`, `cookie` and `set-cookie` are taken out of, their names in
  any case, and that is sent with every other header as it is. A value there that is no dictionary has no names to go by
  and is left out whole. A dictionary among the metadata, those headers' too, is written with its pairs in the order of
  their names, as swift-log's own words for it have them in another order in each process. A call at or above the threshold is also a logged error, its site the call's `file`, `function`
  and `line`; a server's event is one occurrence, so `error_rate` reads occurrences over roots.
- **A span** is an operation: its name, its outcome (failed when its status is an error or its
  `http.response.status_code` is 500 or more, as a handler that returns a 5xx answer sets no error status; else ok), the
  reason of a failed one (its status's message; else the words of the error recorded in it, as `withSpan` records what
  its body threw and sets a status of no message; else that status code), its duration, attributes, trace, span and
  parent. Its attributes leave without a request's query string and its caller's address and port, which are a user's
  data, whoever put them on the span and whatever the server's set-up says; of an attribute known to hold a URL or a
  path the value is cut after its path, so without its query and its fragment, where a sign-in's token may stand, and
  loses the user and the password before its host; the connection string of a database or a broker, which may hold a
  password and is often no one URL, an answer's headers that hold a URL among other things, so that no cut finds its
  query, and the headers `authorization`, `cookie` and `set-cookie` of a request and of an answer, each of which
  may hold what signs a user in, are left out whole; and what is left out takes none of the places of `maxAttributes`.
  They are known by name, by one table (sdk/swift-server/Sources/VigilServer/Request.swift): OpenTelemetry's names,
  present and older; the headers in which a proxy or a content network writes the caller, those too of which no writer's
  document was found but whose name says it or is a variant of one here (`x-forwarded`); the three that may hold what
  signs a user in; and the headers whose value is a URL, `referer` and `location` among them, or holds one. An
  attribute of any other name is sent as it is. Hummingbird writes older names, and one it changes is met by
  `nothingStoredHoldsARequestsQueryOrItsCallersAddress` and `nothingStoredHoldsAHeaderThatSignsAUserIn`, which read the
  values. The other end of a call the server makes is no caller, nor is the broker a consumer's span has there, and its
  address is sent. A span with no parent, or whose parent came from another process in a request's `traceparent`, is a
  root, its parent marked on the wire as of this process or of another, and the roots are the server's exposure: a
  request an app's operation made is a root of the server it reached, so exposure does not shrink as an app wraps more
  of its requests, and it is decided where the span is made, as the app's side of the trace may come later or never. Its
  name is the one it had at its end, and a request's (a span of kind `server` with a method) says its method first, `GET
  /orders` and `POST /orders`, as a route's pattern alone would give the two one budget, one failure rate and one count;
  a name that says its method already stays as it is. The SDK makes the name once, at the span's end, before the budget
  is read, so the budgets of `service set`, the cap, the counts and what is stored go by the one name, held to its limit
  with the method in it. What a caller makes up is in no name of a framework's that names by the route: a path that no
  route takes is `GET NotFound`, whatever it is, and a method that IANA does not register for HTTP, which HTTP/2 lets
  through, is `HTTP` there, as OpenTelemetry has it.
- **Sampling** is decided once, where a trace begins, and followed at the rate it was made at by every service the trace
  reaches: nothing samples twice. A trace an app began comes with the app's decision, the `traceparent`'s sampled flag
  and vigil's own `tracestate` entry, `vigil=s:<service>;r:<rate>` (the app's service and its rate as a decimal
  fraction, which an app's SDK writes), so a sampled install's request is sampled on every server it reaches, at the
  app's rate and with the app's service as its origin, and a flag of 0 sends its problems alone there too. The entry is
  followed only when its rate is one that service of the project held in the last `rateHeldFor`, as vigil's last answer
  said: any caller can send headers, and a forged rate would be a forged weight. A true rate is no proof of who wrote it,
  which is known and not prevented: whoever knows one, as each third party that a server calls reads it in `tracestate`,
  chooses by the flag whether its requests are in the sample. A trace with no such entry, or one not
  followed (a flag set by another vendor's tracer, a rate no service has), is decided by the server itself, its trace id
  kept: by one number drawn for the request from the system's generator, sampled where it is under the server's rate, with
  the server as its origin. The trace id decides nothing, as the caller chooses it: one that could put its requests into
  the sample would have each stand for the inverse of the rate, so that many which succeed hide a regression and many
  which fail make one. A trace of which a request runs in the process already is not drawn for again: another of its
  requests that carries no entry to follow goes by the running one's sampling, so a caller that makes two at once, or a
  service that calls back and keeps no `tracestate`, leaves no trace with a part missing. The process holds a trace's
  sampling for that no longer than its requests run, and follows it for `maxHeldTrace` at most, as
  long as a trace is held whole: a client may name one trace for all it asks, whose requests never cease to overlap. What
  is lost, and known: where a foreign trace reaches two servers with no server of the project before them, or two
  processes of one, as each process keeps its own running traces, each draws for itself, and one may keep its part where
  the other does not. So may two requests of one trace in one process, where nothing of it ran there in between, or where
  the first has been open for longer than `maxHeldTrace` and the trace comes back without its entry. The requests of one trace that overlap are in the sample or out of it together, so
  they are fewer samples than their number; and those which follow a request begun before the settings came are in no
  estimate, for `maxHeldTrace` at most. The trace's outgoing `tracestate` carries the
  server's entry on, first, and the other vendors' entries in their order, within `maxEntries`, the most entries the
  recommendation allows, and `maxTracestateBytes`, the bytes it has every participant pass on at least, as a caller's
  header may be of any length: where some must go, whole ones do, those over
  `largeEntryBytes` first and then the last ones. A request passed on in no span of this server's has its `tracestate` go
  on as it came where it is within the two bounds, and else cut the same way, as its `traceparent` does. The caller's
  header is read once, as the request comes, before the server knows who sent it, and no more of it is kept than what is
  written on. One over `maxReadTracestateBytes`, which is more than a server takes of a header, or with a byte in an
  entry that the recommendation allows in none (all but printable ASCII; around an entry it has spaces and tabs), is as
  one that did not come, and an entry of vigil's whose service is no name (`isName`) is no entry. So what is compared
  with the rates held, while every logger call waits, is at most a name long. A server's own rate so bounds only the traces that
  begin there: its rows from an app's requests are lowered by the app's rate (`dayFull` names it). Each part of a
  trace goes with the rate it was sampled at, or none, and its origin, from which ingest sets its records' weights (6.1).
- **A held trace.** The SDK holds a local root's spans and the lines written in them until that root ends, then sends
  all of them when they hold a problem (a failed span, one past its budget, a line at or above the threshold) and else
  by the sampling; two requests of one trace are two local roots, each held and sent by itself. So a problem's request comes whole and a sampled one too; the lines and spans sent only as a
  problem's context have weight 0. A trace outside the sample is sent whole while any one of its problems, a site's logged
  error or an operation's failure, is of a site or an operation under `problemTracesPerMinute` (a guess, measured on no
  server) whole traces in the minute, and is one more of each it holds a problem of; where each is past it, the SDK sends, at the minute's end, one count record of the site, or of
  the operation name and its origin, with how many more came, which ingest adds to the counts of the minute it takes the
  batch in, as it counts every record (`error_minutes`, `group_releases`, `operation_minutes`' `problems`) and stores no
  row for (a site's first message goes with its count, which titles a group that no error sent whole has made): a
  server's loop would otherwise send every request whole, and its counts stay whole. A minute tells the first `maxProblemOperations`
  operations it meets apart, each once for each origin it has (a guess, measured on no server): a framework that names a span by its path has as
  many operations as a caller makes up, and each would be sent whole and then be a record that pushes real ones out of the
  queue. The operations past them are one together for each origin, `(other)`, under the same cap, and counted by that
  name, which is vigil's own for those past `maxOperationNames`, so no deploy judges them; one of the server's own that first fails in a minute whose
  places a caller took is among them, and known by name again in each
  later minute whose places are not taken before it fails, as a caller may take them again. A site is a place of
  the program's source and a severity, which no caller makes up, so the code bounds how many there are. An error logged in no span and
  outside the sample is under the same cap of its site, and past it counted the same; a sampled one is sent whatever the
  cap, as a sampled trace is. A sampled trace is sent whole whatever the cap, as
  `failure_rate`'s population is the sampled traces and a cap on them would bias it. A trace held past `maxHeldTrace`,
  or of `maxHeldRecords` records or `maxHeldBytes` bytes (guesses, measured on no server), is released: sent
  or left on what it holds, as those held longest are where all that is held and waits is past `maxRecorderBytes`
  (above); what follows keeps its sampling, and a later part that holds a problem is sent all the same. A line written in no span is sent when it is a
  problem, with the last `contextLines` lines of the process before it (a ring in memory, of which the oldest past
  `maxContextBytes` are left out; each keeps the span it was
  written in; one sent as sampled is left out, as it is stored of itself, and one sent as another problem's context is
  sent again, as it may be deleted with that one, so a line of a trace sent later may be stored twice, once of weight
  0), and else by the rate on a number drawn for it, as it has no trace whose sampling it could go by, and it stands for itself.
- A server's deploy step registers its release (5.2) with `service=` and `version=` its commit; no build.

### 5.5 Server admin

`vigil-admin` runs the `vigil` binary with the service's settings and user: `init` (makes the database and
the blob directory, once, at install, and refuses a `DATABASE_PATH` that holds a file; no other command makes either,
so a path written wrong is refused and never served as an empty database), `serve`, `project create|delete
<slug>` (delete takes the bodies of its reports, then its keys and rows, its own last, so one that a folder stopped or a kill cut midway
leaves the project and is ended by the same command run again, and then its symbol files, of which a start deletes what is
left, section 4; a project's and a token's name is a lower-case letter, then lower-case
letters, digits and hyphens, at most `maxNameLength`, `isName`, since it stands bare in a URL's query, in `setup-<slug>` and in the
commands the brief and `project create` print; no token is named `vigil`, the author of what vigil itself writes in a
finding's log), `key create [--kind app|server]|list|revoke` (`app` unless named; `list` prints how to send with the
newest key of each kind: an app's start calls with theirs, and a server's beside the `Vigil.Configuration` that reads it from the environment), `token create <name> [--scope ci|agent]|list|revoke` (a token is shown once), `binary declare <project> <name> --reason
<text>|list <project>|undeclare <project> <name>` (a symbol-less binary, 6.2: the name is the binary's file name as
the setup gap shows it, `isBinaryName`: ASCII letters, digits and `._+-`; the reason holds `maxVerbTextBytes`; no
tool and no token declares, as it changes what every later crash of the project is grouped by; the table's row holds
the reason and the time, and `serve`, which sees the table change within a tick, journals `binary: declared` and
`binary: undeclared`, since an admin command is another process whose output no journal keeps; a change made while
serve is stopped is journaled by systemd-run's own line alone), `service list <project>|set <project> <service>
[--rate <fraction>] [--threshold <severity>] [--budget <operation>=<ms>] [--no-budget <operation>]` (the settings an app's SDK is answered with
and ingest samples by, 6.3: no tool sets them, as they change what every later record of the service is judged on;
`serve` journals `service: set` with the old and the new values), `tool-calls`, `version` (the commit the binary was built from, `-dirty` after it when the checkout had changes; the
manifest hands the build's `VIGIL_VERSION` to the one C target, `CVersion`, as a macro, and any other build says `dev`), `help`.
Built with swift-argument-parser; a mistake is answered in the command's own words with exit 2, and an unknown project
is named. A setting a command cannot work with is refused before it does anything, in words that name the
setting, its value and the fix, never a library's error alone: a `DATABASE_PATH` whose directory does not exist or
cannot be written, that is a directory (as one that ends in `/` is), a device, a pipe or a socket, a link that leads to
nothing or round in a circle, a path through something that is no directory or through a directory the user may not
enter, a file the user cannot write, no database or no file at all (but for `init`, which refuses a file that is there,
emptied or not); a `-wal` or a `-journal` that is more than an empty file beside a path where nothing stands, before
`init` makes anything, or such a `-wal` beside the missing target of a link there (one beside the link itself is not
spoken of, as the database may be whole on a disk that is not mounted), and by the other commands such a `-wal` beside
an emptied file too, as they may hold a database's last writes: OneSQLite refuses the log and leaves it, SQLite would
delete the journal with a new database, and `leftByADatabase` alone says of both what they are and how they are put back
or away, and names RUNBOOK.md's "A log without its database"; a log that went while the command opened the database, with what
became of its writes (`logLostInTheOpen`), as the next open finds nothing amiss; a file that was moved, deleted or replaced so
(`fileLostInTheOpen`), which the package tells by a value (`filesChangedDuringTheOpen`) that is asked before the error's code, and with it
whatever else SQLite could not open it for, as an open does not see each such change, but a lock that another program holds and a want
of memory or of threads, which end by themselves (`StoreError.NextOpen`); where a path has no
database file, an empty one or a log alone, or the open was refused in one of these two ways, the command ends with `noDatabaseExitStatus`, and with 2 for every other setting: the unit
names it in `RestartPreventExitStatus=`, so systemd makes no start after it, which could open what is there by then, or without
what was in the log, as if nothing was lost; where a vigil saved a copy there, it says that in place of the ways back
or away; a `BLOB_DIR` that does not exist
(but for `init`, which makes it with a new database) or takes no file (every command writes and deletes one file there,
so a batch never meets it first as a 500), or that `serve` cannot lock or another `serve` holds; a `LISTEN_ADDR` that is
not `<host>:<port>` split at its last colon (an IPv6 host stands in brackets), whose port is past 65535, where another
process listens or whose host is none of the machine's (HTTP hands the entry a `ListenFailure`, so NIO's errors stay in
HTTP); a `CALLER_ADDRESS_HEADER` that is no header's name, or is `X-Forwarded-For` (6.1); a `PUBLIC_URL` or a `VIGIL_URL` that is no http or https URL with a host. What stands at a path is named before
who may write it, as a chown is the wrong fix for a device. It reads `DATABASE_PATH`, `BLOB_DIR`, `CLOCK_FILE` (the
acceptance tests' lever on time, a path: every vigil process's clock stands at the instant the file holds, in
microseconds since the epoch, until the test writes another, so a restart is a later hour or day and nothing a test
counts on in one second, minute or hour depends on the machine's speed; a file that holds none is refused; never set on
the box), `WORKER_OFF` (`1` runs serve without its symbolication worker, so what it stores waits for the next start
whatever the machine's speed; never set on the box), `DATABASE_FAILS_WHILE` (an absolute path: while a file is there
every write of a process's database fails, and every read too unless the file's text is `writes`; with the text `late`
nothing fails, and a read with a time limit is answered as one that ran past it; with `crowded` the same, as one no
reader was free for; with `copy held` nothing fails, and the copy of a lost database (4) waits; with `held <n>` nothing
fails, and each write after the process's first n waits until its pass is
stopped, but for what the stop itself stores (6.2); so a test sees a running server's database fail, time out, wait and answer again; never set on the box),
`READING_HELD_WHILE` (an absolute path: while a file is there each reading of a report waits once it is stored that it
began, so a test ends or stops serve in the middle of one; never set on the box),
`LISTEN_ADDR` (its default is `defaultListenAddress`; port 0 takes a free one, which the journal's `serve: listening`
line names), `CALLER_ADDRESS_HEADER` (the header in which the proxy in front writes a caller's address, 6.1; without it calls are
counted by project alone, and each start says so, `serve: calls counted by project alone`), `PUBLIC_URL` (which `project create` prints the SDKs' and CI's calls with, and `key list` the SDKs') and
`NOTIFY_SOCKET` (systemd's: `READY=1` once serve listens, `WATCHDOG=1` after each step of the daily pass and each tick's passes, which
`WatchdogSec` waits for; while a lost database is copied, or its copy is left for the stop, `EXTEND_TIMEOUT_USEC=` with it each second, which
`TimeoutStopSec` waits for too, so a stop waits for the copy). `/health` answers `ok` with the backlog (reports waiting, and failed reads), and
503 with the reason in the journal when the database does not answer, or in its own words when it was lost (4): it reads the
backlog in a write transaction that writes nothing, since a reader's snapshot answers beside a writer that fails, and ingest
needs the writer; so it waits while a long write holds the writer. Anyone may call it, so the writer is
asked once a second at most: its answer, or its failure, stands for the calls of the second from when it was asked, and a call
that comes while it is asked waits for that answer, `mostWaitingForHealth` of them at the most, as each holds a connection:
one more is answered 429 (`BUSY`) at once, which says that vigil answers and its database is busy.
Each refusal and decision is one JSON journal line (`ingest: refused` with the `project` once its key named
one, `ingest: old format refused`, `api: refused` with the `token`'s name once it was read and the `project` the request
named, `verdict`, `untracked`, `sweep`; `serve: caught up` once the start's passes ran), so a run can be explained from
the journal. What calls from outside have written goes one way (`CallersLines` in server/Sources/HTTP/CallersLines.swift), which bounds the
lines a second of each kind, as journald drops every line of the unit, verdicts too, past its rate, and deletes the oldest lines
of every program of the machine for the newest:
- What a caller with no key or token that vigil knows, or with a project's key of the other kind, is refused has one line a
  second of each kind, and so has a body not read whole. The kind of a refusal is the `msg`, the `status`, the path where it is
  one of vigil's own routes and the project where the key is one's, so a refusal of another route, and a 403 of another project,
  are never hidden. So has `api: unexpected` of a call that failed before its key or token was found to be one, as where the
  database fails that look: its kind is the path. A 401 names nobody: on one route a stranger's may stand for a release step's or another app's. The kind of
  a body not read whole is its `msg` alone, and the share where the room was full.
- What a caller with a key or a token that vigil knows has written has `linesOfAKindPerSecond` of each kind, as an app's key is
  in every copy of the app. Up to it each call has a line of its own. The kind is the `msg` and the project of what was stored or
  answered; of a refusal and of `api: unexpected`, the path, the project of the key or the token, and the `status`; and of a
  tool's call the tool, the token and the `outcome`.
- Past its bound a kind's calls are counted, and one line stands for them (`calls`): it adds up what the line counts and
  has else the newest's words. It is written with the next call of the kind, or once their second has passed, or as vigil
  stops; a kill loses it.
- No other line goes that way, so none of the server's own (a verdict, a pass, a failed read, a lost database) is held back by a
  flood. What a report's reading writes is one of these: the worker reads one report after another, and `rowsPerProjectDay`
  bounds the reports of a day. The unit has journald's last bound (`LogRateLimitBurst=` in deploy/vigil.service), well above
  what the calls' lines come to: past it journald drops whichever lines come.

A caller's version, build, path or project is cut in any line (`CallersText` in Journal), as its calls have lines written each
second. A line past `longLineBytes` has each of its texts cut where it is written, and one that is past what
journald takes as one entry even so (`maxLineBytes`) keeps its `time`, `level` and `msg`. No line holds a
character that a terminal acts on: it is written through what an answer is (`shownJSON`). Every line on stdout is JSON with `time` (UTC to the millisecond, `2026-12-11T07:27:18.123Z`, so the lines
of one second keep their order), `level` and `msg`; a line the journal does not take (a full disk, a reader gone) is
dropped, and serve ignores SIGPIPE, so no write of a line ends the server; one line is written at a time, so none is cut
by another task's. An event that `OneRPCWire.json` refuses is lost but for its `msg`, which an `error` line of the journal's own
form says (`journal: line not encoded`): with the field at fault, of a number that is none, which is a fault of vigil's
code; with none, of a library's metadata that has a key of more than 30 combining marks in a row or more than 64 levels. The server's own lines are typed events
written by `journal(_:)`, each a `JournalEvent` whose type says its level, so none is written without one: `error` for a
failure of the server's or of what it depends on (a 500, a pass the database stopped, a read that failed), `warning` for
what a person should look at (`serve: test levers set` at a start with a test's lever set, a pass running long),
`notice` for a refusal a client or a person caused (a 4xx), `info` for what was stored or decided; a stop cancels the
passes and writes no failure. The libraries' (Hummingbird's, NIO's) swift-log records go through Journal's LogHandler,
bootstrapped at the entry, as JSON lines with their label and metadata, at `LOG_LEVEL` and above (swift-log's levels,
trace to critical; default `notice`, which keeps request-by-request records out; another word is refused at the entry;
the server's own lines are written at every level; AsyncHTTPClient logs nothing unless handed a Logger, and is handed
none).

## 6. Rules

### 6.1 Ingest

- An app's batch is one write transaction: its `batches` row, its session, its release and installs, its lines and
  operations, its reports, whose bodies are on the disk before it begins (section 4), those of the apps' keys on one queue
  and those of the servers' on another (`Blobs.writing(by:)`), as any number of small batches may come by an app's key, and a
  server's behind their flushes would be past the time its SDK gives a request. What was answered 2xx survives a crash. A batch already stored is answered
  200 and changes nothing. One that comes once the database was lost (4) is answered 503, for which every SDK keeps its batch
  and sends it again. A server's batch is the same, its records of one process; its origins are looked up by name
  and never made, as a server's batch would else make an app's service.
- A call of an app that names a release which its service does not hold makes it, but past `maxNewReleasesPerDay` (a guess,
  measured on no app) of a day (UTC) that nobody registered. A batch or a settings call whose own release is one more is then
  answered 429 (`BUSY`, `Retry-After` the time until the day is over) and leaves nothing. The app SDKs send an install's oldest
  batch first and stop at one that is to be sent later, so the install's later batches wait behind it, its crashes too, until
  the day is over or the release is registered, which lets them in. A report of a batch that is taken which names one more (an
  exit record or a diagnostic of the build before) is left out with the lines sent as its context, and counted as
  `unreadable`: were the batch refused for it, a stranger who spends each day's most would hold back a registered release's
  batches without end. The rate limit does not do this: a batch may name a release with each of its reports, so a second of
  calls within it could make thousands. A release that is held is taken whatever the day made, and so is one that is
  registered, before its first call or after a refusal: the release step alone keeps a real one free of what a stranger
  named. A server's release is not counted, as an app's key names none.
- 429 (`BUSY`) past `callsPerProjectPerSecond` requests a second per project and kind of key (a flood with the key any
  app binary holds shuts out no server), from an actor `serve` owns; the first refusal of a second past each bound is logged: the project's,
  an address's part, and the part of the callers whose address is not known (below). A call's second is read before its key is looked
  up, so one of the second before that comes after one of the next counts in the next's window; any other second begins anew.
  - Of an app's key's calls one address takes `callsPerAddressPerSecond` of these at the most, so one machine with a key taken out
    of an app does not use up the calls of the project's phones. A call past the part is answered 429 as one past the bound is, in
    words that say which it was, and takes nothing of the bound. A server's key has no such part.
  - The address is the one that the proxy in front writes in the header which `CALLER_ADDRESS_HEADER` names (5.5), in place of
    whatever the caller sent under that name. The header is read on a connection from this machine alone (127.0.0.0/8, ::1); on
    any other the address is the connection's own, as that caller could write the header. That one is read as the connection is
    accepted and kept with it, so a caller that closes it meanwhile is counted by it too; a connection that was reset before it was accepted has
    none, and is closed with no call answered. Calls whose header is missing, there more
    than once or not one address and nothing else share one part, are told so in words of their own, and the journal says what was wrong without the value (`ingest: caller's address not
    named`). `X-Forwarded-For` is not read, and is refused as the setting: behind a content network its last address is that network's,
    which many callers share, and the ones before it may be the caller's own words.
  - An IPv6 address counts by its /64, which is what one line is given, and an IPv4 one written as IPv6 is that IPv4 address.
  - An address is held in memory alone, by `IngestLimiter`, for the second of its calls (and a connection's own with the connection). Only an admitted call has its address held, so
    they are no more than the project's calls a second. It is in no row, no line of the journal, no answer and no error's words, and its
    type (`CallersAddress`) gives no text of it.
  - What is left to a stranger with many addresses (many machines, or many /64s): each has a part of its own, so as many parts as make
    up `callsPerProjectPerSecond` use up the project's calls as before. A stranger behind an address that phones share uses up those phones' part.
- One type reads every request's body (`Bodies` in server/Sources/HTTP/Bodies.swift), up to the bound of its route, whose
  words name it, and ends it in one of six ways: its bytes, past the bound (400), cut off, too slow, it gave way to another, or no
  room for it.
  - The bytes held at once are bounded in three shares: `appBytesHeld` for the apps' keys, `keyedBytesHeld` for the calls
    with a server's key or a token, and `oldFormatBytesHeld` for `/v1/batches`, which asks for no key. The apps
    of one project hold `appBytesHeldOfAProject` at the most. vigil bounds its bodies itself, and asks nothing of the proxy for it.
  - Where a bound is met, a share's or a project's part of the apps', a body that is still being read gives way to the one that asks,
    as many as it takes: the slowest of those that count to that bound (`BodyRoom`, which has the one count of each share's room and of the
    paces; `givesWay`, which says who is the slowest). So no body ends for one of another share, nor for one of a project at its
    part but that project's own. A pace is what a body brought in the `paceSpan` that runs and the one before it, and the slowest is
    looked for among those that brought next to nothing and the new ones where these hold half of the room, else among all: new ones give way to each other while they are the greater half, and a batch at its limit that comes evenly within
    `wholeBodyTime` outlasts, once it has gone on for a span, calls that bring nothing, that bring little and that are sent anew as they end. What a body that gave way
    held counts until its reader has let go of it: each that asks for room which only such bodies hold still, the one that they gave
    way to and any that comes after, has it once all are gone that had given way by then. A body that is whole gives way to none, as its call may be at a write.
    A gzipped one that is whole and asks for what it says that it inflates to, which costs its caller nothing to say, ends only those
    that brought next to nothing lately and the new ones; where these do not make room enough it finds none, and ends nobody. So a
    batch at its limit that comes evenly outlasts such calls too.
  - A body takes its room as it comes and never by the length it declares, which costs its caller nothing to say:
    `leastBytesHeld` before it is read, and as much again each time it has brought more than it holds. A gzipped one takes
    what it says that it inflates to before a byte of that is made, which the stream says at its end alone. A body gives
    its room back once its answer is made. One that finds none, as bodies that give way to none hold it, is answered 429 (`BUSY`, `Retry-After` as
    the rate limit's), in its midst too. The body of `/v1/batches` is dropped part by part and takes `leastBytesHeld` alone; that route answers
    400 however its body ends, so a build which sends there drops the batch where the answer reaches it. Where vigil closes the
    connection while the build still writes, as behind a body that stalls, that gave way or that a stop meets, that build takes it for a
    send that failed, and sends the batch again. A symbol file takes no room of any
    share, as one may be larger than all and goes to the disk as it comes: `symbolFileLimitBytes` bounds one, and `mostUploads` how many come at once (5.2).
  - A body brings `leastBodyBytesPerSecond` over each `bodyStretch` at the least, and is whole within `wholeBodyTime`, a symbol
    file, which may be large, within `wholeUploadTime`: it takes no room of a share, but holds one of the `mostUploads` places
    that every project's release steps share. A body of `/v1/batches` alone has no such time, as its build would
    send it for ever, and it takes no room from whoever has a key. What `wholeBodyTime` loses: the Swift SDK sends its JSON plain, up to a
    batch's limit, the oldest batch first, and goes on to no other while that one fails. So a phone whose network never brings
    the oldest within the time sends none of those behind it either, and past the queue's limit the SDK deletes some of them.
    Both times are guesses, and the comment of each has the rate that it asks of a batch, or of a symbol file, at its limit. One that fails either, one that gave way, and one the caller
    ends before its end, is answered 408 (`INCOMPLETE_BODY`), and the connection of the first two is closed. A stop
    leaves a body one stretch more, a symbol file too, so it ends within the unit's `TimeoutStopSec`; what still comes of a
    body whose request is answered has as long.
  - What a stranger can still do: hold room by bodies that are whole, gzipped ones that inflate to much among them, for as long as their
    answers take to make, so that a body which asks for more in that moment is answered 429; use up `callsPerProjectPerSecond` of a project whose app's key they have: from many addresses, or from one where `CALLER_ADDRESS_HEADER` is not set; send, on many connections, bodies
    that come faster than others' and so outlast them; and with no key, by `mostWaitingForHealth` calls of `/health` while a write runs,
    have the box's own check answered 429 (RUNBOOK.md, of `/health`, says how that is told from a writer that is stuck). What the bounds
    save is the server's memory, its other callers and what is stored. What one address sends past its part of the calls with an app's key vigil refuses (above); one that sends too much of anything else is the proxy's to refuse.
  - An SDK drops a batch on 400 alone, so it keeps one answered 429 or 408 and sends it again by its backoff, but at a
    server's own stop: its SDK then sends what is left once more, within `Vigil.stopTimeout`, gives up what does not go, and says on
    standard error how much that was. A CI step's
    curl ends with the answer printed and does not send again: the step is run again. An agent reads the words and when to
    ask again in the error shape, over MCP as an HTTP status too, as none of it is an answer to a request of JSON-RPC's.
  - Each of the last four ends is a notice of its own (`body: cut off`, `body: too slow`, `body: gave way`, `body: no room`), never an
    `api: unexpected`: it is the caller's or the network's doing.
- At most `maxConnections` connections are open at once, more than all shares' bodies, the uploads (`mostUploads`) and the calls of
  `/health` that wait hold. Past them vigil accepts none, and the journal says `serve: connections full`: a caller waits in the system's queue until
  one closes, which has the next accepted at once. `placesKept` places are kept free, so that a call mostly waits for none: while
  fewer are, connections give way, as many as it takes (`OpenConnections`, whose `giveWay` says which; `serve: connection gave way`).
  - First is one that is silent for `stillFor`, no request on it, or each answered and every byte of the answers taken by the system, the longest
    silent first; then one of whose answer the system took nothing for as long; then the slowest of the answers that have gone on for
    a `paceSpan`, by the pace that a body gives way by; and last one that was answered and is silent for less than `stillFor`, the
    longest silent first. One whose request is being read or answered gives way to none, as a body has its own rule and a call may be at
    a write; but where its caller sent that request before it had taken the answer before, what it takes of that one counts. So a call finds a place within a few seconds, `/health`'s too, whatever the others do with their answers and however
    often they ask. Between the look and the close one that was chosen as slow is spared by no byte that it takes, by no request
    that comes and by no answer that begins behind the one it takes, but only by its caller having taken all that was left; any other
    by each of these (`AnswersUnderWay.doesStill`). Where one ends by itself meanwhile, one fewer is closed.
  - They are looked over every `roundEvery` at the most, whose comment says what a round costs and how many callers have a place in a
    second by it: whoever opens connection after connection has the others wait behind theirs in the system's queue, and has not the
    server at that alone. A caller that the queue has no place for (Hummingbird's `backlog`) is heard as its system tries again, after
    1 second, 3 and 7.
  - While places are free none gives way, and a connection is closed once nothing came on it for `idleTimeout`, longer than Caddy
    keeps one open to vigil between two requests: one with no request on it, with a head that does not end, or whose answer is made. A
    request is over for Hummingbird once its answer is written, though the system has yet to take it: so a caller that takes its answer
    slowly is given what it takes within that time. Where places
    are wanted, a silent one that Caddy keeps may be closed as Caddy sends on it, which answers that call 502, and an SDK sends its batch again.
  - What the system took of an answer is what counts, as vigil sees no further: the sockets' buffers and the proxy's hold an answer of
    a few hundred KB before its caller took any of it, and its connection is then a silent one.
  - What a connection does is its own event loop's (`AnswerWatch`), which `OpenConnections` asks; the listening socket keeps a count of its own
    (`ConnectionsTaken`), as it cannot wait for an answer.
- A report's release is the one it names (an exit record's planted release, a diagnostic's own version and build),
  and the launch's when it names none (a version or a build left out or empty).
- A production batch or settings call adds its install to `release_installs`; the `liveInstalls`th distinct install
  makes the app's release live, whether those installs are sampled or not: every
  install names each release it runs once, in `GetSettings` (5.1), which writes nothing past that install. More than
  one, because the developer's own device and the first testers run a build before it is out; how many is a guess,
  measured on no app.
- An app's release is a deploy once it is both registered and live (`isReadyToDeploy`): at that install, or at a
  registration that comes after it. An app's key is in every copy of the app, so anyone sends any number of made-up
  installs of any version; a registration takes a `ci` token, which no app holds. So no stranger makes a deploy of a
  release that never was, which the next real one would be compared with, nor begins the window of one before its release
  step ran. The cost, stated: from its registration on, made-up installs may begin a release's window before its users
  have it, as its testers may, and make one that was registered and never shipped a deploy; a registration made again for an
  old release that is live and was none makes it the newest deploy, and the answer names it; and a release whose step
  never registered it is judged by nothing, which `status` says (`unregistered`). Made-up sessions of a registered release
  may bring its verdict before its users have it: a pass verifies the fixes it holds, and no look judges them again. One
  that never shipped, made a deploy so, is the one that the next one's range starts from, so the commits it registered are
  no suspects of the next, which is the first to bring them to users. And a release that testers made live before a later
  deploy, and that ships after that deploy with no registration, is named by nothing: `live_at` tells it from no release
  that is out of use, and the sessions each has now would bring an old release back to the list after each deploy until its
  users moved on, and keep a made-up one there for as long as someone sends its sessions. Its release step's own failure is
  what says so.
- A server's release is a deploy at its first production record or its first production
  `GetServerSettings` naming it, whichever comes first, sent with the `server` key no app holds: a deploy step replaces
  the release on every instance within minutes, and no tester runs it first. An unregistered one is a deploy too, with
  no commits: who holds that key can write the server's every record, so a registration would keep nobody out.
- Only `production` counts toward deploys, sessions and rules. A record of any other environment, `debug` or a word
  this server does not know, is stored and judged by nothing.
- A record's weight is set once, at ingest, from what the record says of itself, so no weight is sent that could
  disagree with its rate: `1/rate` for a sampled record that is no problem, at the rate it was sampled at (its origin's,
  5.4); 1 for a problem, which on an app is every operation an install outside the sample sends, as it sends problems
  alone, judged by the budget it held, and on a server a failed span or one its process says passed the budget it held;
  1 for a line of the servers' SDK's own (5.4); 0 for a line, or a server's operation, sent only as a problem's context.
  Each count adds the weight to its `Estimated` and 1 to its `Sampled`, so a later change of rate changes no stored
  count. Beside its weight a record keeps whether its install or trace was sampled (`sampled`), a problem's too: an
  operation's rate rules count the sampled records alone, so the problems that an install or a trace outside the sample
  sent, which have no sampled peers beside them, never raise a failure rate or a p95.
- A tester's launch is `production`: TestFlight and the App Store run the same binary, as Play's testing tracks and
  production do, and no launch says which of them its install came from (a MetricKit crash does, in its payload's
  `isTestFlightApp`, which the server does not read). So more than two testers make a release a deploy before it is in
  the store, and its window starts then. A verdict given before the store has the build is about its testers alone; one
  given after is about its testers and its users together, as are the release's sessions, installs, crashes and rates.
  The same build reaching the store begins no second deploy, so after the verdict no look judges the release again: a
  rate that rises then opens nothing, and a crash its users first meet then is found by the daily pass (`untracked`,
  6.5), within a day of its first report where fewer than `untrackedPerProject` findings of that pass are open.

### 6.2 Symbolication and grouping

- A server's logged error is grouped as it is stored, by the worker's own function, as its site needs no symbol file.
  Every other report waits: one worker task drains `reports` whose symbolication is `waiting`, in id order, and is woken
  by ingest. A start first counts the reading that the vigil before it did not end (below); its first pass is then the
  ordinary one, which finds what waits in the rows, and ingest never answers 503 for a full queue. A report whose body or symbol file cannot be read is `failed` (`worker: failed`), its body kept,
  and the pass goes on, so one such report holds no other (one whose symbol file an upload replaced meanwhile is read with the new one at its next
  attempt); it is due again a minute later, the wait doubling with each
  attempt up to a day, and the tick wakes the worker each second, so a due one is read without a batch. A body whose
  file is gone is `raw`, and so is one whose reading costs more than its budget (`tooMuchWork`, hazard 10). A failure of
  the database ends the pass (`worker: stopped`), and the report stays due.
- **A report whose reading ends vigil is not read for ever.** A reading that takes more memory than the machine has, or
  meets a fault that stops the process, stores nothing, so the next start would read the same report first again, for
  good. So that a reading begins is stored before it does (`is_being_read`), and is cleared by what the reading stores.
  A start that finds it standing counts one more of `unended_readings` before its worker reads any
  (`worker: reading did not end`; where the database takes no write, at the next tick that it does), and a report
  that has `maxUnendedReadings` of them is not read again: it is `raw(neverEnded)`, its body dropped as every raw
  report's is, and the queue goes on. One end alone gives up no report, as it may be another's doing; the count is never reset. A stop
  in order (SIGTERM: `systemctl stop`, an upgrade) is none, but in three cases: where the database takes no write then
  (`worker: reading not taken back`), where it was lost, as its copy holds the reading that was on, and where a write under
  way outlasts `TimeoutStopSec`, as systemd kills vigil before the
  reading is taken back. Else serve takes it back at the signal, before the requests under way and the worker have ended,
  since a request takes as long as its sender does, the worker reads on to the report's end, and systemd kills a stop past
  `TimeoutStopSec`. A reading that never ends while
  vigil runs would hold the queue all the same, with no time limit to end it; none is known, as every reader's work has
  a bound (hazard 10).
- A MetricKit payload's first crash diagnostic is read: no payload holding two, or a hang diagnostic, has been seen. Its
  release is that crash's own (`DiagnosticRelease`), and the launch's where the crash names none, whatever another diagnostic
  names, as the crash would else be another release's; only a payload with no crash is of the first release that one of its other
  diagnostics names, each read by itself. Where the crash's could not be read, or the payload could not, or it has no crash and
  names no release where one could not be read, nobody knows whose it is: it is stored under the release that sent it, the
  journal's `ingest: stored` counts it (`releases_unread`), and the worker leaves it `raw(notAMetricKitPayload)`, so it is no
  crash of that release. What the decoder holds of a payload is drawn (`bytesPerJSONByteDecoded`), and its budget
  (`WorkBudget(decodingJSON:)`) has it for the longest that a batch may bring. The worker holds that for one report at a time,
  before it reads a symbol file; ingest decodes a payload too, to read its release, and again to count it on a day that
  stores counts alone (6.3), each time one of all that its calls bring (`PayloadDecoder`), as all that `appBytesHeld` has room for would take a gigabyte together. Those seen are of 20 and 30 KB.
- What serve holds at its most fits the memory that RUNBOOK.md asks of the box, held by
  `whatServeMayHoldFitsTheMemoryThatTheRunbookAsks`, which has the sum: the files of the report being read (`maxBytes`), the
  report and its lookups (`baseBytes`) beside them, one upload (`maxBytes`), one payload that ingest decodes, the bodies of every share, and
  a reserve, a guess, for the rest: the process itself, SQLite's caches, the connections' buffers, the calls' and the daily pass's rows.
- A logged error is read as one exception: its type is its severity, its message the instance's, its frames its site,
  a Swift site (an app's or a server's) one frame that needs no symbol file and a JVM site's frames retraced as a
  Java stack's (a missing mapping leaves it unsymbolicated, as a crash's).
- A symbol file is parsed once for a report, with no cache between reports: the mapping that was measured, synthesized
  as R8 writes one and no real app's (its size stands beside `bytesPerByteRead`, server/Sources/Budget/WorkBudget.swift), takes under
  a second in release. An obfuscated JVM
  stack is retraced by the map id its frames carry as their file name; an address in a Mach-O or ELF symbol file is
  named by DebugInfo; Swift and C++ names are demangled by SwiftDemangle and CxxDemangle; a tombstone is read by the
  Tombstone target's own reader of protobuf's wire format, which reads the fields it uses (the tid, the signal, the
  abort message, the threads, the mappings' build ids and load biases) and steps over the others unread, as a field of
  another wire type than `tombstone.proto` gives it; a string it reads that is no UTF-8 and a group (proto3 has none,
  and debuggerd writes none) are no tombstone. `keptTombstone` copies what it keeps as it came, and the worker
  reads the crashing thread's first `maxFramesPerException` frames and counts the others. Innermost frame first everywhere. A Java stack or an ANR
  dump is read up to `maxFramesPerException` frames an exception (the JVM's MaxJavaStackTraceDepth), and a chain up to its first causes and
  its last, `maxCauses` together. What is past either, and a line that begins as a frame's and does not read as one, is counted where it stood (`framesLeftOut`, `causesLeftOut`), stored with
  the exception, and both answers say it. The last is the root: of a stack past its bound the app's SDK leaves out frames of each
  exception, or causes before the root, and writes a line in their place, which counts there too (5.1). Only a cause's
  first `... N more` copies frames, those of one trace `copiedBytesPerByte` times the bytes of its frame lines read so
  far at the most, so what a report allocates grows with its bytes and no faster. `... N more` stands for the outermost
  frames of the exception before it, so a cause copies only from one whose frames are all here; one that a bound or the SDK cut, one
  whose own `... N more` could not be followed, and one with a line that begins as a frame's and does not read as one, lacks its outermost or is not known to have them, and so does the cause after it that would copy them
  from it, which is shown and grouped with its own lines alone. A line of the cause's own that does not read keeps it from none of the frames that it shares; `maxFramesPerException` and `copiedBytesPerByte` still bound how many it gets. The messages count for nothing in it,
  as a crash's frames, and so its group, would then turn on the length of what its message says. A build that gives the
  frames names of another length may still move where the copies stop, in a trace past the bound.
- **A Java frame that may be either of several methods is one frame that says so.** R8 gives one name to several methods of a
  class, and a frame with no line, or whose line no entry of the mapping holds, may be any of them; one entry may stand for many
  lines of a method. Retrace answers as R8's `retrace` does (`Remapped`, server/Sources/Retrace/Retrace.swift), whose `<OR>` lines are the measure and
  whose order is kept: the calls that the frame was, each inlined into the next, and of each call the methods, or the lines
  of one, of which it is one. Where the choices are themselves inlined calls there is a choice at each place of the chain,
  and where one chain is shorter the call says that there may have been none. Of these two retrace marks each call of the longer chain as
  one choice of a single frame, which would lose who called whom, so vigil answers otherwise there
  (server/testdata/retrace/cases/choices-of-chains). The stored frame (`JavaChoice`, server/Sources/Domain/Report.swift) holds
  the first `maxMethodsPerCall` methods, the first `maxLinesPerMethod` lines of each and the number of the rest, so however many
  they are they push no true caller out of the report. Its words are made there alone, for `report`, a brief and a group's title.
  Of several methods they begin with `one of <n> methods:`, and of a call that there may not have been with
  `possibly also called here:`, so that a text cut at its end still says it. Where the lines alone differ they begin with the
  method's own name, and the number of the lines stands after the file (`a.A.b (A.java at one of 3 lines: 1, 2 or 3)`): a text
  cut before it names the method and no line.
- **A Java frame with no line may be told as certain and be another.** Where the methods of its name have the same argument and
  return types and each has lines of its own (`1:1:void foo():1:1 -> a`, then `2:2:void other():9:9 -> a`), a frame that says no
  line may be either, and R8's `retrace` answers the first alone. So does vigil, as R8's answer is the measure
  (`Entries.choices`, server/Sources/Retrace/Remap.swift).
- The worker reads the symbol files of the app's own binaries alone (a Java frame's mapping; a native frame's
  binary the app ships, as grouping tells it): a file uploaded under the id of a platform's binary names no frame, so
  a platform's frame is its binary and offset, or the unwinder's name, in every report.
- **A symbol-less binary's frame is read as a platform's.** A vendor's library shipped stripped never gets a symbol
  file, and as an unsymbolicated error its every crash would hold each deploy's window for good. So a person declares
  it (`binary declare`), per project and by the binary's file name, which is what stays true across releases: the
  library ships in every release under one name with a new build id, so a declaration by id or by release would be
  made again at each release. From then on the worker reads no symbol file for it (one uploaded under its id names no
  frame, so its frames are the same in every report), its frames are among the app's own that decide a group, each
  told by the binary's name and its offset, or the unwinder's name, and lack no file: its crashes make groups,
  open findings (`new_error` in the release that first has them, `untracked` on the daily pass) and hold no window
  back, and its ids are no setup gap. An offset is stable within one build of the binary: a new build of the
  vendor's library makes new groups, which is honest, as it is new code. The worker reads the declarations for
  each report, as another process makes them. A declaration is not retroactive, as a late symbol file is not:
  stored reports are not regrouped, and the unsymbolicated errors a window counted before it stay counted, so a
  deploy still watching then stays unable to pass or to verify a fix, and the next deploy is clean. Taking a
  declaration back (`binary undeclare`) is not retroactive either: the groups made meanwhile stay, and the errors
  read after it lack their file again. A frame of a declared binary beside one of a binary that lacks its file
  leaves the error unsymbolicated, for that other file.
- A report is symbolicated once. A symbol file that arrives later does not touch stored reports: re-symbolicating would
  regroup a report after its counts were taken, and the first batch of the release already named the missing file.
  Errors that arrive after it are named and grouped as usual.
  A version of vigil that names a frame otherwise does not touch them either: a stored report keeps its frames and its group, and the next error
  of the kind may open a group of its own, as after one that tells a frame of several methods as one and not as calls of one another.
- **An unsymbolicated error makes no group.** A fingerprint is its frames' names, and a frame's name changes when its
  symbol file arrives (a library's offset becomes a function, an obfuscated class its original): grouped before the
  file and after it, one crash would be two groups, and a fix of the first would be verified while the second went on.
  So an error one of whose deciding frames lacked its file when it was read joins no group and opens no finding:
  the file was missing, or was there and could not be read, which depends on the report's other files (hazard 10's
  shared budget); for a Java stack a mapping any of its frames names, since that mapping names the exception's class
  too. It is counted for its release with the files it lacked (`unsymbolicated_minutes`), still ends its session
  crashed, so crash_rate holds, keeps its body by the keep rule (6.3), and the setup gap names the missing file. What
  the fingerprint does not read holds nothing back: a frame past those that decide, a platform's frame, and a frame
  its file names nothing at (`unnamed`, its binary and offset in every report while that file stands). A hang follows
  the same rule, having the same fingerprint.
- The report keeps the platform's body, frames symbolicated in place; there is no crash shape shared by both
  platforms, since the two share neither fields nor what one report is.
- Grouping: an iOS crash by its app's own frames (frames in the binaries its own release's launches listed, so a
  crash the next build's launch sends, whose list may differ, joins the group of those its own build sent; the
  sending launch's `platform.ios.appBinaries` for a release no launch of which was seen); an Android crash by the Java stack or
  the tombstone's crashing thread (its frames in the app's own libraries, under `/data/app/`, when it has any); an ANR
  by its dump's main thread; a logged error by its site alone: a Swift site, an app's or a server's, by `fileID` and `function` (no
  line, so an edit above it keeps the group), a JVM site by its frames as a crash's are, past the Kotlin SDK's own (a retrace names
  `vigil.sdk` first where R8 inlined the SDK's `log` into its caller). A frame that may be either of several methods is
  one of the frames that decide, told by all its methods, sorted, each once, and by the number of those that are not kept; at
  one of several lines of one method it is that method's; and it is the SDK's own where every choice is. A logged error's message is in its title,
  `<site>: <message's first line>`, never in its fingerprint: it carries ids, addresses and the device's language,
  which would make one bug many groups. A group's `outcome` (crash, hang, loggedError) is its errors'; it is in the
  fingerprint, so a crash and a logged error at one site are two groups. A kill opens no group. A report of a launch
  that does not count (any environment but `production`) is
  symbolicated, and its row says what it was; it joins no group, is counted nowhere, and its body is deleted.
- The worker's transaction for one report sets its symbolication, its group, the counts, the debug ids of the app's
  own its frames named (a gap where no symbol file answers one), and whether its body is kept. The counts' minute and
  hour are the report's arrival, never the worker's clock, as a restart's pass runs late.
- A sampled install's session is crashed in the minute its report arrives, adding 1 to what was sampled and the session's
  weight, not the report's 1, to the estimate, so crashed over sessions is one rate either way (an install not sampled
  sends no session to crash, 5.1), of the release the report names (an exit record's planted
  release, a diagnostic's own version and build; a diagnostic's times name no time zone): on Android an exit record that
  is a crash, an ANR, or a kill for memory or resources of a process the user could see (`importance`); on iOS a crash
  diagnostic. A crash is reported by the next launch, so the crashed count trails the sessions by a launch. A logged
  error crashes no session, and is not in crash_rate.

### 6.3 Sampling and keeping

What is written grows with a service's rate, and what is kept with problems, releases and days, never with users or
requests: a judgement needs enough records, not all of them. What counts a session, a crash or an operation, or
deploys a release, is a count row, never capped, swept with the rest after `keptDays`; a release keeps its first `liveInstalls`
installs.

- **The rate** is a service's, set by `service set` (5.5): 1 for a new service, every install or trace sampled, until
  its project's day is full (below), when `status` says so with how much of it a lower rate lowers. Nothing lowers it by itself: a rate
  that moves on its own would make the window before and the window after differ in what was sampled, and a test's power with
  it. An app's settings reach an install within a day (5.1), a server's process within a day too (5.4); vigil
  never samples again at ingest, so a record's weight is the one it was sent with.
- **A service's time budgets are bounded**, as every answer to an app's or a server's batch or settings call carries them
  all: `maxOperationNames` of them, as no more names of a service are kept, whose JSON takes `maxBudgetsJSONBytes` at the
  most, each character counted as an answer has it, an escape too. So an answer stays under 32 KB, which Caddy and the
  sockets hold between them, and one that its caller does not read holds no connection of vigil's. `service set` refuses a
  set that would leave a service more than either, whole, with the numbers of both, and `--no-budget` takes the budget of
  an operation away, before the same command sets any. A service that a database holds with more is read as it is, and its
  next set has to bring it within both. What a server's answer has beside them, the rates of each service of its project,
  grows with those services alone. A service is made by the first batch, settings call or registration that names it, so by whoever
  holds a server's key of the project or a token of CI's, and nothing bounds how many. Each takes its name and some 30 bytes: the
  8 KiB that the budgets leave hold some 90 whose names are as long as a name may be (`maxNameLength`), and more of shorter ones. Past
  that an answer may hold a connection whose caller does not read it, until it gives way to another (6.1).
- **A judgement reads estimates and is tested on what was sampled.** Each rule names the population of its count and of
  its exposure. A group's events are problems, sent by every install and trace, so its count is whole and its exposure
  the estimated sessions or roots (`error_rate`, a logged error's fix): sampling adds the noise of an estimate to the
  exposure alone, and a rate changed between the windows biases neither. `crash_rate` reads the sampled installs'
  sessions and their crashes (an Android crash weighed by the sampling of the launch it ended, but across a change of
  rate; an iOS crash by the launch that sends it, the next one, as a MetricKit payload names no launch it came from: so
  an iOS install's first launch, which has no settings yet and counts no session, and around a change of rate an install
  whose sample changed between the two, counts one crash where its session was not counted, or not where it was, a cost
  stated), and `failure_rate`, `duration` and `volume` the sampled operations (a failure an install or a trace outside
  the sample sent is in its name's `problems`, never in theirs, 6.1), each origin's a population of its own: whether an
  install is sampled is a hash of its id, and a trace that a server begins a number drawn as it begins, and nothing about
  its outcome moves either, so within one origin the
  sampled operations' failure share and durations are the whole's, at any rate and across a rate changed between the
  windows. A server's operations mix origins (its own traces and each app's), whose shares of the sample move with their
  rates, so a rule reads each origin apart and sums: `rose` (6.4) takes the failures sampled against the sum of each
  origin's expectation, scaled to that origin's sampled count in the window after, `fell` a server's runs of a day
  against those of the day before, each origin's at the lower of its rates in the two on both sides (`dayCompared`: a
  record sampled at a hundredth shows one run, not a hundred), and `duration` reads its p95 from the histograms by
  weight. A lower rate makes a test slower to see a change, never a false one, and a rate changed between the windows
  changes the power of the test, never its expectation; an app has one origin, itself. One rule departs from this, on a
  server alone: `failure_rate` draws each origin's share before toward the operation's by how few of its runs were
  sampled, so it finds a rise where only the rate of an origin that always failed more was raised (6.4 says when, and
  why the rule is kept). The cost, stated: a change that leaves no problem (an operation slower but within its budget, a
  feature used less) shows only in sampled records, so at a low rate it is seen later or not at all.
- **A problem is kept with its context.** A problem's report or operation is kept by the rule below, and with it the
  lines that led to it (an app's ring of `contextLines` lines, a guess, measured on no app; on a server its whole trace); past the
  rule it is counted, and its body, its context and its rows are not stored.
- **A project's day has room for so much.** An app's key is in every copy of the app, and a loop in a service logs without
  end, while the disk is every project's: so a project, its apps and its servers together, stores at most
  `rowsPerProjectDay` rows and `bytesPerProjectDay` bytes a day (UTC), whose comments (server/Sources/Domain/ProjectDay.swift)
  say what a row and a byte are. Once `shareForEverything` of either is used, the rest is set aside for problems: an app's
  reports and problem operations with the lines in their trace or sent as their context, and a server's part or line that
  holds a problem, whole. An install in the sample sends no line as a crash's context, as it sends every line by itself: so
  its crash comes without the lines before it, which `dayFull` and the crash's sample in a brief say. Past either, nothing of a batch is stored but its id, by which one sent again is told, and its
  counts. A bound that was reached stays so till the day is over. A line's message that no operation or error holds is
  counted nowhere, and is gone.
  - Everything is counted as on any day: sessions, installs, deploys, crashes, errors, groups with their releases, and
    operations' minutes. So a verdict of a full day is as one of any other. The batch is answered as any other, and the
    journal's `ingest: stored` says how much of it was not stored (`past_day`).
  - An app's report is counted by what its batch tells: it is read as it arrives, with no symbol file, as its body would
    else wait on the disk for the worker, which reads one at a time, and any number with it. One whose deciding frames need
    no file is counted in its group; any other as an unsymbolicated error of its release is (6.2), with the files it
    lacked and its session crashed, whether those files were uploaded or not. So no crash's count is lost, no wrong group is
    made. One that cannot be read is counted nowhere, as the worker counts none either, and its batch's line of the journal
    has the reason (`past_day_unread`). The cost: a verdict of a full day misses what a symbol file would have named. Such a crash opens no finding,
    and its deploy does not pass, nor does a look verify a fix by it, as of any unsymbolicated error. So `dayFull` says it,
    each text that says an error lacked a file says that it may have come on such a day, and the brief of a group whose own
    events came on no such day counts those of its service that came on the newest, as any of them may be of the group.
  - An app's reports are taken by the day as it was before their bodies were written, which is before the writer is held,
    and the batch that reaches a bound is stored whole: what a day stores past the number is that batch and the reports'
    bodies then under way, `appBytesHeldOfAProject` of them at the most.
  - A group is made by what is counted, on a full day too, and any copy of an app can make one with every crash it sends:
    so a project's day makes `maxNewGroupsPerDay` at the most, counted in the day's row. An error whose group would be one
    more is stored as any other and counted as an unsymbolicated one is, for its release with no file that it lacked: it
    opens no finding and its deploy does not pass, and one that comes again the next day makes its group then. `status` says
    so (`tooManyNewGroups`). The cost: who has an app's key can use the groups of a day up, and until the day is over a new
    crash of the app or its server is in none, and the first release to send it on a later day has it as new, whose brief
    counts the errors of the releases before that may be it (6.2).
  - So the day bounds what is stored, and what is counted has a row a minute at the most: one for each group in each release
    (`error_minutes`), for each name in each release by each origin (`operation_minutes`) and for each release
    (`exposure_minutes`), of `maxNewGroupsPerDay` groups, `maxOperationNames` names and `maxNewReleasesPerDay` releases of an
    app. The lists of files that errors lacked are as many as whoever sends them makes up, so a day names
    `maxMissingListsPerDay` of them. The cost: each list takes a place in each minute of a release that lacks it, as each is a
    row of the disk, so four releases that each lack one file and crash in each minute take every place before 21:00 UTC, and
    then no file that another app of the project lacks is named until the day is over. On a day that stores counts alone,
    files that were uploaded count as lacked too. The setup item lists what the release steps left out all the same. The ids of batches alone have no such number: a row of `batches` takes 126 bytes, 2.2 GB in a day of 200 calls a second, which is
    what `callsPerProjectPerSecond` lets one kind of key send.
  - The cost of the day itself: an app's key is in every copy of the app, and whoever has it can send what fills the share
    for everything within a minute, and the quarter set aside for problems too. Until midnight UTC the project then has no
    sample more, of its servers either, and no finding of a crash that needs a symbol file.
  - A report counted on a full day that comes again in another batch, that day or later,
    is counted again, as the first left no row that holds its dedupe key.
- Every report that is stored has a row, and every report is counted. Its body is kept for a group's first `keepFirstPerRelease` events in each
  release (new_error and the brief's first sample read them; those a server only counted are among them) and
  `keepPerHour` an hour, the first ones counted among them (the brief's newest sample); past those it is deleted after
  its transaction. A problem operation from outside the sample, an app's or a server's, keeps its row by the same rule,
  counted over its name's problem rows kept of its release (swept with the other rows, so a release keeps
  `keepFirstPerRelease` more after each sweep), and past it neither it nor its context is stored; one in the sample keeps its row whatever its
  outcome, as a rate rule counts it. Names past the cap are one name here too, `(other)`. Each part of a server's trace
  from outside the sample, as its batch held it, is stored whole while the rule keeps one of its problems, and else its
  problems are counted, and its logged errors' rows stored, alone. A debug sender's errors join no group and keep no
  body, and its other records are stored whatever the sample, as no count could keep them by a rule. A report that is no
  error keeps no body; an unsymbolicated error, which has no group, keeps its by the same rule counted over its
  release's unsymbolicated errors (the first `keepFirstPerRelease` of the days its counts are kept, which are swept with
  the other minutes, and `keepPerHour` an hour), for whoever fills the gap to read. The keep rule is a pure function of
  the counts.
- Rules and counts read only the aggregates, never report, line or operation rows, so a sweep cannot make a group look
  resolved: a row of `group_releases` goes with its release or with its whole group alone, or a swept count would read as
  new and open a false new_error.
- Distinct installs are an exact set of up to `installsPerHour` per group, release and hour, said as at least that many
  past it (section 4): no rule needs more than a small exact count, so no HyperLogLog.
- Reports, their launches, bodies, lines, operations, batches and their counts (the count minutes, the installs' hours, `project_days`,
  `service_days`, `tool_days`) are kept `keptDays`; rows from the start of that day, by their arrival, so the sweep deletes their rows,
  `rowsAPage` at a time, then each older day's directory of bodies (`<kind>/<project>/YYYY/MM/DD`, walked as the directories that exist). The sweep never deletes a minute an undecided verification still reads
  (`earliestMinuteRead`, the window before of a look at its window's end): that bound holds it, whether the sweep runs
  before a look or after it. Symbol files are never swept: an old build stays on phones for months.
- After the counts go the groups that no event was counted of since the bound of both began (`sweepGroups`), with their
  shares and their rows of `group_releases`, in any release, a registered one too: an app's key makes any number of groups, and
  nothing else would bound them. Its reports and its events' counts are gone by the same `keptDays`, so no window has any of
  it, and one that is met again is a new one: a verdict may call it a new error. One that a finding names stays, whatever the
  finding's state, as a brief reads it and a later look tells by it that the error returned. A brief of a crash rate, and the
  events of a release added up, so say those of the groups that are kept.
- After the groups go the releases of apps that nobody registered and no call named since the bound of both began
  (`sweepReleases`): of a longer keeping there is no need, as their events and counts are gone by then too. With
  each go its installs, its debug ids and its rows of `group_releases`. A group that was first met in one is of the first of its
  other releases from then on, and holds that it was met before it (`first_release_is_swept`): it is new to no look and to no
  daily pass, as else a crash of a tester's build would be a new error of the release after it, that one's commits its
  suspects, and a brief says that its first release is no longer kept. One that was met in no other had no event since either, and went before them. A release that a finding's group
  was met in stays, as the brief names it, and so do a registered one and a server's, which are deploys that later ones are
  compared with. What a page reads beside what it deletes is the findings, and the entries of `releases_unregistered` of the
  releases that they keep.
- A page of the sweep is a transaction, so between two of them a batch that waits has the writer, a stop is heard and the
  watchdog is fed, and what a stop or a kill leaves is the next pass's. No reader meets half of a thing between two: a page
  takes the rows of every table that arrived before one time, so what is left is what a whole sweep to that time leaves,
  no batch in part; the counts go after them, each row with all that was counted in its minute, and what reads minutes
  one by one (a look, `status`, an agent's window) asks for none before the bound, while a brief adds up those there are.
  The bodies' directories go last, each found by its own name, and the month's and the year's that is over and empty, also
  where a kill came between it and the last that it held.
- `project delete` goes in pages of as many rows, each table before those its rows refer to (`tablesOfAProject`): the bodies
  of its reports, then its keys, so no batch that asks after them is let in, its findings, which a list of every project's reads
  with the group or the service each is of, its other rows, then its own row, with what came meanwhile, a batch that
  was let in before the keys went too, and last, once no row names them, its symbol files (section 4). A folder of the project's files that is a
  link ends the deletion before anything is deleted, and so does a link that is found in one later, as vigil deletes nothing through a link: what it
  leads to may be another project's, and a disk that is not mounted looks empty there. The user deletes the project's files
  there, and the link. An empty folder that cannot be deleted ends no deletion, and the command names it. An app's key makes any number of groups and of releases, so a page reads as few of
  them as it may delete, and what refers to those goes with them; every project's deploys it goes through whole, as those
  are few. It is a
  process of its own beside `serve`, so it leaves the writer free between two pages (`pauseBetweenPages`). Until it has
  ended, `status` lists the project and answers from what is left: `noDeploy` for a service that had some, `noSignal` once
  its services are gone, `unregistered` and gaps for releases whose later deploys are gone, reports with no body. Every such
  line of it is the deletion's, and calls for nothing.

### 6.4 Deploys and verification

- A deploy's commit range is the registered commits newer than the previous deploy's commit, of the same service; a
  service's first deploy has none (`unknown(.baseline)`). It is unknown when that
  commit is not among them (a shallow checkout) or either release, a server's, was never registered; a late registration
  fills it in, and a fix declared meanwhile is then brought by that deploy, which judges it at its verdict if it still watches
  (a verdict already given judged no fix, and `status` says it as an `unsettledFix`). A release a later deploy
  replaced adds nothing.
- **A service's first deploy is a baseline.** Its verdict is `inconclusive(reason: .baseline)` and it opens nothing: on an
  empty database every existing error would read as new, with the first release's commits as suspects. Its errors
  are found by the daily pass instead (`untracked`, 6.5), which its watching holds back from no subject. A fix it
  brings is judged at its verdict as at any other deploy's (6.5): judging one reads only the window after the deploy,
  which a baseline has.
- An app's verification first looks an hour after its deploy (at the deploy its release may have no more than `liveInstalls` installs),
  then hourly, and decides when the release has `sessionsToDecide` sampled sessions and every production report of its
  window after is read (a waiting or failed report's crash is not yet counted, and a verdict without it would pass a
  release that crashed; a debug launch's report counts toward no rule, so it holds nothing back), or at
  `adoptionDeadline`, since an app reaches users over days of review and staged rollout. Every look's evidence holds how
  many production reports of its window were still to be read (`pendingReports`), as a verdict at that end, and a
  baseline's, is on what was read: the verdict's journal line and a brief say the number. A deploy that watches keeps what
  its last look compared (`lastLook`), so `status` says what it waits for, with the time of that look, as the row's other
  numbers are of now: the units sampled it had of those it needs, and the reports unread. A look that fails keeps them and
  puts the next one off, so a next look more than `lookEvery` past the last that worked says that the looks since failed. `sessionsToDecide` is the
  sessions in which a doubled crash rate would show `roseMinCount` crashes, held between `minSessions` and
  `maxSessionsToDecide`, counted as sampled, not by weight: the test's power is in what was sampled, so a low rate makes
  a deploy decide later; waiting dilutes the early bias, since a crash ends a session at once and a healthy one ends
  when the user leaves. The window before is as long as the window after, over the service's other releases. A halted
  rollout ends inconclusive at the deadline unless a rule found a regression. No data is `inconclusive`, never `pass`.
- **A look opens a bounded number of findings.** An app's key is in every copy of the app, so anyone makes groups, in a
  release of their choosing, and operations up to `maxOperationNames`; and an honest release with hundreds of new errors
  has one or two causes. So a look opens findings of a rule's subjects while fewer than `maxNamedOfARule` of those the rule
  found have one, those it counted most first (`Settling`). A rule of groups has half of its places for crashes and hangs
  and half for logged errors (`FaultKind`), so in a look an app that logs many new errors
  keeps no crash waiting. In the daily pass it may: that orders one day's candidates by the same kinds, crashes and hangs
  first, but its findings that are open, those of logged errors too, hold the project's `untrackedPerProject` places, and
  a crash that comes once so many are open waits until one is fixed or dismissed. A finding that is dismissed frees a
  place there, and none in a look. A subject that a finding names already meets it whatever its count,
  and takes one of its kind's places, so the deploy's next look opens none of those left out: it counts them, as `status`
  says. A group left out, and an operation whose failures were, is the daily pass's, which opens a few at a time, and takes
  the release's new groups of that kind from then on though the deploy still watches (6.5). The cost, stated: such a
  finding names no suspect commit until a look of the deploy sees its subject again; and whoever has the app's key can
  fill the crashes' half, and the daily pass's places, with made-up crashes that have more events than a real one. That one
  then has no finding while such are left, as the next of them takes the place of each that is dismissed: `status` counts
  it among those left out. Nothing opens a finding of a
  slower operation that was left out, or of one reached less: the verdict counts it, and `status` names the call that
  lists the operations over the time the look compared, while all of that is kept. Once its first counts are gone, `status`
  says that the call lists what was met since. A slower one is then told by its p95 over that of the releases before it,
  where the call lists one, as an app's run on after the deploy; one used less is told by nothing, as its runs are compared
  over whole times.
  `crash_rate` has one subject a service, and `error_returned` those alone whose fix a deploy verified, so neither leaves
  one out.
- What a look compared is stored with each finding it opens and each it logs a recurrence on, beside the one regression of
  that finding's subject (`FindingLogEntry`). The list of all that a verdict found is stored once, with the deploy, up to
  `maxListedRegressions` of them (`Found`), of the new errors without a finding only those the look read, with how many
  each rule found and how many it left out. The symbol files that
  the window's unsymbolicated errors lacked are named up to `maxMissingListed`, and counted. So a look writes a few pages,
  however many groups it saw.
- **A look reads its windows beside the writer, and keeps few rows of them.** Its counts are read on a snapshot, and the
  findings and fixes that it moves are read again in the write that moves them; a next deploy made in between has the
  windows read again there. The query ranks the new groups without a finding, and answers the few of each kind there are
  places for and how many more there are (`windowGroups`); it answers each group that a finding names, whatever its count,
  as a fix is judged by it, and of the other older ones those with `roseMinCount` events, as no fewer have risen. Three
  things still follow what a stranger sends: the older groups of so many events, a row of numbers each, in memory while
  the look lasts; the time of the read, as SQLite passes each group with an event in the window, and each file that an
  unsymbolicated error of the window lacked, which it parts and sorts to name the first and count them all
  (`unsymbolicated`); and a part of the write, which judges and ranks the older groups that were read (`concludeLook`).
- A server's window after ends at `serverWindow`, one day's cycle of its traffic, or at the service's next deploy,
  whichever comes first, and it decides there and not before, however many root operations it has: its night and its day
  differ, and the next release replaces it on every instance within minutes. Its looks before that open the findings of
  the new errors they see, as an app's do, and the next deploy has it looked at at once. Its exposure is its sampled
  root operations, with `minRoots` of them on each side for a pass. No report of a server's waits to be read: a logged
  error's site needs no symbol file, so ingest groups it in the transaction that stores it, and no verdict waits
  past its window's end. `volume` is judged on a whole window alone (below), so not of a release the next deploy
  replaced sooner, which the look's evidence says (`JudgedService`).
- A fix is judged at its deploy's verdict alone, and the sessions that show a doubled rate may be far fewer than those
  that show a fall to a fifth (6.5). So a look that could decide and finds no regression waits on for a fix it holds,
  while the window lacks what the fix is judged on, shows no recurrence and at its pace so far holds enough by the
  deadline (`isWorthWaitingFor`); a recurrence that ends the wait is held to `roseP`, as `aboveP` asked at each of
  hundreds of looks would reopen many a fix that worked. The deploy's verification names the fixes it waits for
  (`waitsFor`). Only a clean verdict is ever held back: a regression decides at the first look that may. The cost,
  stated: the rates are then tested once a look, not once, so a wait finds by chance a little more often than `roseP`
  says, and verifies a fix that changed nothing a little more often than `fallenP` does.
- A look counts whole minutes: the window after runs from the deploy's minute to the look's and never past the window's
  end (an app's `adoptionDeadline`, a server's `serverWindow` or its next deploy), so a look a stopped vigil made late
  reads no further back than one at that end; the window before is as many minutes just before the deploy's. At the
  decision, regressions make it `regressed`; else no exposure of the release is `inconclusive(noData)`, enough exposure
  a `pass` when the window before had its minimum (else `inconclusive(tooFewBefore)`: its rates were compared with
  nothing, and no data is never a pass), and less `inconclusive(deadline)` (a server's: its window ended with fewer than
  `minRoots`).
- A window with unsymbolicated errors never passes (an error in a declared symbol-less binary is none from its
  declaration on, 6.2): what they are is unknown, so where every other rule would say
  pass the verdict is `inconclusive(unsymbolicated)`. Every verdict's evidence holds their count and the files they
  lacked, as they were when the errors were read, since a file may have arrived by the verdict. The regressions the
  window does show still make it `regressed` and open their findings: a named new error, and a crash_rate rise,
  which counts them as crashed sessions. A verdict inconclusive for another reason (too little exposure, or too
  little before) keeps that reason, and `status` says the window's unsymbolicated errors beside it from the evidence.
- new_error and error_returned hold at a group's first event, so any look that sees one opens its finding at once (a
  quiet release would otherwise wait out its deadline with a known regression), and the release still waits for its
  verdict, which judges the rates and the fixes it brought on the whole window.
- error_returned is a group whose newest finding no look of this deploy opened was verified by an earlier deploy, and
  was neither error_rate's nor a logged error's: a fix judged by its rate leaves a rate, whose next event is no return,
  and which error_rate judges. So a return is the deploy's where it came back: an older deploy still watching, its
  window holding the group's first crash, opens nothing, and the return's own finding does not turn the group into
  error_rate's at the verdict. The deploy's release must also have registered the verified fix's commit: an old build
  deployed after the fix never held it, and its crashes are the error the fix removed, not a return.
- A deploy whose look fails is journaled (`verify: failed`), looked at again an hour later, still waiting for the fixes
  the look before named (`waitsFor`), and the pass goes on to the next. A failure of the database ends the pass
  (`verify: stopped`), and the next second's looks again; so does a failed look whose next one cannot be written, in
  that one line, whose error is a `LookNotPutOff`: the deploy, the look's error and the write's.
- A deploy's range is computed when it is made, and again when its release or the previous deploy's release is
  registered; a release never deployed has no range.
- `rose(count, expected)`: count ≥ `roseMinCount`, count ≥ `roseRatio` × expected, and the Poisson tail P(X ≥ count |
  expected) < `roseP`. `fell(count, expected)`: expected ≥ `fellMinExpected`, count ≤ expected / 2, and P(X ≤ count
  | expected) < 0.001 (the least and the half are guesses, measured on no app). `count` and `expected` are of one population, the
  rule's (6.3). A look asks such chances inside its write, those of a fix's fall sixty times over: a tail is summed term
  by term up to `maxSummedVariance`, and past it is the normal chance, asked at once, so no count holds the database.
- The rules, each opening a finding at a look, never at ingest: new_error and error_returned at the first look that
  sees them (above), the rates at the verdict (a rate opened on its first event would carry a count of 1, and a fix is
  judged against the window's counts). A group's rules read a logged error's group as a crash's: it is new, rises and is
  untracked by the same counts. Its fix is judged by its rate (6.5), so it returns by `error_rate` alone, and
  crash_rate, of crashed sessions, never sees it:
  - `new_error`: a group whose first production report is in this release. A group's first report is its first
    grouped one, so the first release after a symbol file arrives reads as new for a crash older than it: the rule
    still opens the finding (a new crash must not be hidden), and the brief says what is known. Where releases
    before the group's first still count unsymbolicated errors that lacked a file of the group's frames
    (`mayHaveHidden` in Store/Brief.swift: a file that names them now or one their symbol-less binary was declared without, by its id,
    so the first release after a declaration is not blamed for the vendor's old crash; or any R8 mapping where a
    mapping names them, each build's having an id of its own), Subject lists those releases with their counts and files, and so it does those
    that count errors whose day had no room for their group (6.3), any of which may be of this one. Of the latter
    only errors of the minutes before the group was made (`groups.made_at`) are counted, as a later one would have joined it,
    while one read without a file joins no group whenever it comes. Only the briefs of `new_error` and `untracked` say so,
    as the group of the other two rules is known to be older. The commits of a deploy whose look opened a `new_error`
    stay the suspects, unless the error is one of those counted, which Suspect commits says; those of one that found an
    `untracked` risen since are, whenever the error began. An error whose row names none of the files it lacked, as its
    day had named so many (6.3), is not among them: anyone with the app's key can bring such rows about, and they would
    blame every later group on an earlier release. It is read from `unsymbolicated_minutes` when the brief is, so it goes with those
    minutes' sweep. A group that no finding names is forgotten `keptDays` days after its last event (6.3), so an error that comes
    back after that reads as new in the release that has it then, whose commits the brief names as suspects.
  - `error_returned`: a group with a verified finding that has reports in this release, which holds the fix.
  - `error_rate`: a group's count `rose` over what its count in the window before predicts, `(before + 1) /
    exposure_before × exposure_after` (+1 smoothed, so a group absent before is not infinitely surprising).
  - `crash_rate`, an app's alone: crashed sessions `rose` over `(crashed_before + 1) / sessions_before ×
    sessions_after` (+1 smoothed, so a window with no crash still shows a doubling), with at least `minSessions` on
    each side.
  - `failure_rate`: an operation's failures `rose` over the sum, over its origins, of what the origin's failed share
    before predicts of its runs after, its sampled operations on each side, with one failure more among the operation's
    runs before (+1 smoothed, once for the operation and not once an origin). An origin's share before is not its own
    alone: `runsDrawnFromTheWhole` runs that failed as often as the whole operation's are counted beside its own
    (`smoothedExpectedFailures`), as in the judging of the finding's fix and dismissal (`expectedFailures`), so one with
    few runs before says little of its own and one with none has the operation's: a client's first day, or the deploy
    that begins to follow the apps' `vigil=` entries and so moves their runs to other origins, hides no rise. The costs,
    stated, each a finding opened though the server did not change. A new client that fails more than the others did
    opens one at the deploy it came with, as it has no run before and is held to the operation's share. And so does an
    origin that always failed more than the operation, where fewer of its runs before were sampled than
    `runsDrawnFromTheWhole` and many after, as its rate was raised or it ran more: with hardly a run before, twice as
    often as the operation is enough; with five it is four times, with nine twenty times. Its own share, where that is
    the larger, would open none for that origin, but the fix is judged by the same prediction, and one failure of two
    runs before would then verify a fix that changed nothing. An operation past
    its budget is a failure of this rule too, so a budget lowered between the windows reads as a rise (a cost stated: the
    dismissal that says so holds at the new level). An operation with no run before opens nothing here: its failures are
    the daily pass's.
  - `duration`: an operation's p95, from its `durations` histogram, is past `slowerRatio` times its p95 before,
    with at least `minOperationsForAP95` sampled operations on each side (both a guess, measured on no app): fewer
    read a percentile from a handful.
  - `volume`: an operation's sampled count `fell` from what the window before predicts: per sampled session for an app,
    with at least `minSessions` on each side; for a server, over a whole `serverWindow` against the day before alone
    (`dayCompared`), so each window holds each hour of a day once. Each origin's runs of both days are taken at the
    lower of its two rates, that of the day after being the least its settings held for it (`leastRate`, one replaced up
    to `rateHeldFor` before among them, as processes take a new rate over a day), so a rate changed alone is no fall; an
    origin counts for no more than it ran the day before, as one that grew, or a new app's requests, would hide those
    another lost. It is found only where a day back at the level before, or a little under it, would show the return
    (`isToldBack`): 40 runs a day of the origins that fell where they stopped, and some 66 where they halved; as no
    later day holds more, no verdict could be counted on to settle the fix of a smaller one, and its fall is told by
    nothing (a cost stated). A window the next deploy ended judges no volume, as a server's night and its day differ by
    more than half, nor does one of which the service's other releases answered more than `mostServedByOthers` of the
    roots (`servedTheDay`): a release rolled back, or standing beside an older one, ran a part of each operation, and an
    old release coming back makes no deploy. The costs, stated: a day is held against the day before and not the week
    before, so a service used on weekdays alone reads a Saturday as a fall; runs that move from one origin to another (a
    deploy that begins to follow the apps' `vigil=` entries moves them all) read as a fall of the first; and so does an
    operation of a process the deploy step left on the old release, which the new one never ran. A feature that stopped
    being reached is as broken as one that fails, and leaves no problem to send.
  - Each of an operation's rules counts its runs as independent, as the crash rate does its sessions: one install that
    retries a failing operation thirty times can open `failure_rate`, and a heavy user who leaves, `volume` (a cost
    stated: the counts by minute hold no install).
  - `(other)` (5.1) is judged by none of the three: which names it holds changes with what arrives. Only the daily pass
    reads it.
- The operations are read at a look that may decide, alone (`mayDecide`): the windows of a busy service at its deadline
  hold a row a minute a name, about 2 s of reading for 50 names at 14 days. A fix waiting for its verdict reads its own
  operation's at each look.
- Evidence is a Codable value, with the rate a finding was opened at (its count over its exposure); its sentences are
  rendered when read. A finding opened at its group's first event takes its deploy's whole window so far at each later
  look: a rate read off one event of a few sessions is many times the true one, and would verify a fix that changed
  nothing. The log's `opened` entry keeps what the first look saw, which the brief shows.

### 6.5 Findings

- `open` → `fixed` → `verified`, plus `dismissed`; `reopen` undoes a dismissal that was wrong. No state is a dead end.
  An agent saying "fixed" moves a finding to `fixed`, no further.
- A fix is verified by a deploy of its subject's service whose build holds the commit, followed by a verification with
  no recurrence; a recurrence in that window reopens it. A project's services register the same commits, and one
  service's sessions say nothing of another's errors. A fixed finding is judged at each decided verification of a
  deploy of its subject's service whose release's own registered commits hold its commit (an old build deployed after a newer one holds none of the newer
  one's commits, whatever the ranges say; an unregistered release judges no fix), on that deploy's window after:
  - A crash or hang group's event at all is a recurrence, and `minSessions` sessions sampled without one verify it,
    a group's fix as a crash rate's: the test's power is in what was sampled, so a low rate verifies later, never falsely.
  - A rate-like subject (a logged error's group, `error_rate`, `crash_rate`, `failure_rate`) is verified when its rate
    falls under a fifth of the rate the finding was opened at, or under the rate before the regression where that is the
    higher (a rise from a level the service always had is fixed when it is back at that level; the rate before is the
    count before itself, without the 1 the rules add to it), over at least `minSessions` sampled of what the rate is
    over and enough to show a fall: of a rate that never changed, as few of the events on both sides would be in this
    window less often than `fallenP` (`exposureThatShowsAFall`). So with none left, ten events are judged on six tenths
    of the exposure they were counted over, and one on ninety-nine times it: a rare error opens only where it happens to
    be seen, at a rate many times its true one, and a share of that rate alone would verify a fix that changed nothing.
    The costs, stated: a finding opened at one or two events is settled by a much larger release or by a person, and
    `status` says so (`unsettledFix`); and where the true rate is under one event in all the exposure asked, none seen
    is what a fix that changed nothing leaves too. Simulated of findings opened at 300 sessions, whose fix changed
    nothing, with the hourly looks of 6.4: 5 % are verified of an error met once in 3,000 sessions; of one met once in
    30,000, 37 % by a window of 30,000 sessions and 50 % by one of 60,000, as no such window can tell. A count above the
    bound by more than chance (its Poisson tail there is under `aboveP`, as a rate back at its level is above that level
    half the time) is a recurrence, as the rate did not fall; one above it by no more than chance tells neither, and the
    next deploy judges it. A count over what was sampled itself is a recurrence however short the window; over an
    estimate only with `minSessions` sampled, as one read off a few may be many times off. The rate an `untracked`
    logged error was opened at is its week's events over its service's sessions of that week. A logged error opened over
    no sampled session, by a deploy's look or by the daily pass, has no known rate, and any event is a recurrence. An
    operation's rate is over its runs, not the sessions: a `failure_rate`'s over those sampled, each origin's runs held
    to the rate that origin was opened at and had before, as the origins' shares of the runs move between windows and a
    window that holds few of the one that fails would read as a fix (a share is drawn toward the operation's by
    `runsDrawnFromTheWhole`, as none of five failed says little of an origin, and one the finding was not opened on is
    held to the operation's), an untracked one's problems, whole, over the estimated runs of its week; where that week's
    runs were all from outside the sample its rate is not known, and any problem is a recurrence. `duration` and
    `volume` are recurrences when their own rule finds them against the window before the regression, on that rule's own
    minimum. Being under the rule's edge alone is no fix, as a regression just past it is under it half the time,
    changed or not. So `duration` is verified when its p95 is also nearer, as a ratio, the one before than the one
    opened at, over `minOperationsToTellAP95` runs sampled where the one opened at is under `clearlySlowerRatio` times
    the one before (a p95 brought half the way back settles nothing, at any size), and `volume` when its count shows a
    rise from the one opened at, by `fallenP`'s test, over sessions of which half would still be `fellMinExpected`; a
    verdict waits for it until a return would show though it ran a little under (`predictedRunsThatShowAReturn`). A
    server's `volume` is judged on a whole day its release served, by `dayCompared` against the day before the
    regression, over the origins alone that had fallen to half or less of what each is estimated to have run
    (`fallenOrigins`), as the runs of one that never
    fell are no return of another's, and its rise against what the level it was opened at leaves there. A server's
    `failure_rate` opened at five or six failures of a whole day's runs is verified by no day of the same traffic, as a
    fall from so few shows only over more of it: it stays fixed, and `status` says why. The cost, stated: one that fell
    by less than the half the rule looks for is verified unchanged up to 6 times in a hundred (simulated).
  - A deploy that held the fix and whose verdict finds the fault again, in a window that cannot judge the fix by its
    own rule, reopens it; so does one whose own look found what the fix was for, its release registered only later.
  - Any of these in a window with unsymbolicated errors, or with reports still to be read at the verdict
    (`pendingReports`, 6.4), verifies no fix: any of those may be the error the fix was for, though a recurrence the
    window shows still reopens one. One read after the verdict is counted in its group and reopens nothing, even of the
    very error the fix was for: the next deploy judges it. Too little exposure, or such a window, leaves it fixed for
    the next deploy, and `status` says one no deploy settles as an `unsettledFix`: past `fixStaleAfter` with no deploy
    holding its commit still watching, whether none holds it, one decided on too little exposure or on a window with
    unsymbolicated errors or reports still to be read, or one was registered after its verdict, which judged no fix. Its
    words say which: each decided deploy whose release registered the commit is an `UnsettledFix` (the deploy, and
    `unsymbolicated`, `pendingReports`, `tooFewUnits`, `tooFewOperations`, `noWholeDay`, `tooFewRunsInItsDay`,
    `tooCloseToTell` or `decidedBefore`), computed by `unsettledFix` from what `judgeFix` read and worded once by
    `unsettledFixWords`, which `status` and the brief's Next both show, naming the setup item's brief where a missing
    symbol file is the cause; whether the commit was merged and released is asked only where no deploy's release holds
    it.
- A verdict judges its fixes before it settles its regressions, so one of a fault whose fix it verifies (gone to a fifth
  of the rate it was opened at, and still over the other releases') is a finding of its own, not a line in the log of
  one that is done.
- A verdict's regression meets the newest finding of its subject (of a group, whatever its rule, so a group has one
  finding to work on at a time: a new_error of one live release and an error_rate of another, or an untracked finding
  and a deploy's rise, are one finding; of an operation by its fault, as its failures, its slowness and its being
  reached less each have a cause and a fix of their own, and one finding of two would close on the first fix with the
  other unsaid: `failure_rate` and `untracked` are one, `duration` and `volume` each their own, `ofTheSameFault`): an
  open or fixed one logs `recurred`, a verified one is followed by a finding of its own, a dismissed one is as the
  dismissal rule says. A deploy settles with a finding once: a watching deploy's every look sees its new and returned
  errors again, and its verdict once more, so a finding the deploy opened or whose recurrence it logged logs nothing
  more at its later looks (a finding it opened takes the window's counts so far, 6.4), and its fix judged at the verdict
  logs no second `recurred`.
- A dismissal holds for the same subject: a group's recurrence logs `recurred` on it (a typed entry, not words); a group
  dismissed for its errors (`new_error`, `error_returned`, `untracked`) reopens when a verdict finds its rate risen
  (`error_rate`'s test), as the dismissal accepted the level the group had then and a rise is news, and nearly every
  group has such a finding once the daily pass has run; a dismissed rate (`error_rate`, `failure_rate`) reopens only
  when its count `rose` over the dismissed rate scaled by exposure, a `failure_rate`'s by each origin's runs at that
  origin's share (the same test as every rate: at least twice it and unlikely by chance, not merely above it), a
  dismissed `duration` or `volume` when it moves past the dismissed level by its own rule, an origin of a server's
  volume with no run in either day of the look having run none of its level, which predicts what it would show at the lower
  of its rate then and its least one in that day; a crash rate's opens anew.
  One pure function, `settlement`, decides what a regression does with the newest finding of its subject.
- A dismissed finding a rate reopens stands for the rate it reopened at, a rate finding of its subject from then
  on (its evidence and subject both), which a later dismissal holds and a fix is judged by; its brief shows the
  reopening deploy with that deploy's look. The log's `opened` entry still names the deploy that opened it, whose
  later looks so log no recurrence of it.
- `untracked`: once a day, a group that no finding ever named, with an event in the last `untrackedWeek`, and an
  operation that no finding of its failures ever named with a failure in it, each with no event in a release whose
  deploy, no baseline, has yet to judge (that verdict judges it, with the deploy's commits as suspects, and would open a
  second finding of the subject; a baseline's verdict opens nothing, so its watching holds nothing back; nor does a
  deploy that waits for a fix alone, `waitsFor`, as it has had sessions enough and found nothing, and may wait past
  `untrackedWeek`; a group new in a watching deploy's release is left to its next look whatever it waits for, but where
  its last look left one of its kind out, as then none of its looks opens another, 6.4); only what came from the
  deploy's minute on is left to it, as what its installs met before is in none of its windows. No age, install or event count is
  waited for: an existing crash is an agent's work as much as a new one, and an agent that finds one install's bad day
  dismisses it. A project has at most `untrackedPerProject` open, crash and hang groups first, then logged errors', then
  operations' (an app that logs many errors would otherwise hold its crashes back), then the most events of the week
  first: a backlog opens a few, and the next wait until those are fixed or dismissed. Deploy rules compare a release
  with the one before, so a problem older than both, a baseline's, or one a release's users first meet after its verdict
  is invisible to them; this rule is why. The pass reads them beside the writer, in the order it opens them and no more
  than there is room for, each with its events, installs and exposure (`untracked`), as an app's key is enough to make any
  number of groups, releases and minutes. The transaction that opens them asks for the room and of each whether it still
  waits for the pass, and adds up no count of a week. Of a release that is still watched it reads minutes, from the deploy on: of a
  group up to its first (`isGroupLeftQuery`), of an operation up to its first with a problem (`isOperationLeftQuery`). One that fell out there, as a finding or a deploy came between, leaves
  its place to the next day's pass.
- An unsymbolicated error has no group, so `untracked` never sees it, and no agent can produce a file the release step
  lacks: a service's unsymbolicated errors of the last `untrackedWeek` are a status line from the first (`unsymbolicated`),
  naming the files they lacked and the setup item's brief. It is computed when read, as the setup gaps are, and leaves
  once that time holds none; it opens no finding.
- A fix no deploy has settled by `fixStaleAfter` was likely merged under another commit or never
  merged, or its deploy could not judge it.

### 6.6 Periodic work

`serve` runs one TaskGroup: the HTTP server, the symbolication worker (woken by ingest and by the tick), and one tick a
second that runs, in order, the daily pass (untracked, then the sweep; at start and every 24 h, and an hour after one the database or the disk
stopped, `daily: stopped`), the verifications whose
`nextLookAt` passed, the longest due first and `looksPerPass` at the most, as the next tick takes the rest, wakes the
worker for a failed read come due, and feeds the systemd watchdog, as each step of the daily pass does (a project's
findings, a page of the sweep, a day's directory), so a long sweep goes on and a stuck pass stops the feeding; a pass still
running after `passRunsLongAfter` is journaled by a task of its own (`serve: pass running long`, its name and
start), so the line before systemd's `Watchdog timeout` names the pass that did not return. The order is
fixed, so every run does the same work in the same order; no pass relies on another having run first in its tick
(the sweep's bound keeps the count minutes a look reads either way). Once the database was lost (4) a tick feeds the watchdog and
runs nothing: a watchdog's kill would end the last that has it. What is due is read from the domain rows;
there is no schedule table, so no lost or stale schedule row exists to rebuild, and a tick that finds nothing due
writes nothing. Each pass is idempotent, so running one again at a restart harms nothing. The daily pass and the
verifications tell their caller of each thing they did once it is committed (`DailyDeed`, `VerifyOutcome`), which
journals it then: where a later step throws or a stop ends the pass, no other pass does those again, and so none would
write their lines.

### 6.7 A batch that says its own time

`SendBatch`, an app's, and `SendServerBatch`, a server's, send everything: no rate, no weight, no settings and no estimate stands
between what happened and what is counted. The Android SDK sends by the first (5.1). They go beside today's two methods until every SDK sends them (NEXT.md), and what they
bring goes into tables of its own (`runs`, `run_names`, `run_ends`, `run_hours`, `group_hours`, `launch_hours`, `sender_days`) and into
`groups`, `reports`, `batch_launches`, `instances` and `releases`. It is in no count of today's: a rule that added a counted run to an
estimated one would be of neither. Nothing is asked of the new tables yet; the tests ask them by SQL. Three of today's answers show a report that it brought,
with when it happened beside when it arrived, and with what its row holds as its body where it has no file: `report` by its id,
`groups --group` among the group's and `trace` among the trace's, at its own time. The events that these say of the group are
those of today's methods alone, so a group that the two methods alone met has none.

- **The door** is today's (6.1), with its bounds on a body and on a second's calls. Each method takes its own kind of key, by the
  schema's folder it stands in: an app's key is in every copy of the app, and must never write a server's run or a flow's rule.
- **Every time is by the server's clock.** The sender says its clock as it sends (`sentAt`), and what that clock is wrong by is
  added to each time of the batch: a phone an hour ahead, or a year behind, counts in the hour in which the thing happened. The
  way a batch took is in that difference too, which is seconds. Nothing is after its arrival. A count is by the hour of the thing and
  not of its arrival, as a phone sends what it has when it next has a network, and an hour of arrivals would show a fault then.
  So a batch may count in an hour of up to `oldestRecordTaken` ago. What is older is left out and said (`too_old`), as the id of its
  batch, kept `timedBatchDays`, would not tell a second copy; that a process ended is taken however late, as it is counted nowhere.
- **A bad record is left out alone**, and the batch is stored: an SDK drops a batch that is refused, and one bad name would take a
  day of a phone's other records with it. Refused is only a batch whose id, clock, launch or process cannot be read, as nothing in it could be placed.
- **Rows and counts are one transaction with the batch's id.** So a batch that comes twice, or twice at the same time, counts once,
  and no reader meets a run that is not counted. The counts are never added up from the rows, of which a day may store few. An error that a symbol file has to name is the
  one thing counted later: the worker counts it with the write that settles it, by the hour in which it happened.
- **Counted is production alone.** A debug build's rows are kept, to be looked at while one writes the app, and counted in nothing, and its rule for a flow is
  not taken: a test's setting would else judge what people do. A name and an end that debug builds alone ran are marked so (`counts`). They
  take none of the places that production has and have as many to themselves, or a word that a developer tries would be one
  that production cannot have. The first run in production makes one production's, where production has a place.
- **A count is by the end of a run**: its name, its part, its outcome and its word, each once in `run_ends`, so a run's row holds one number
  for the four. A name, a part or a word that holds an id would grow the tables with the traffic, so each has a bound of its own
  (`maxRunNames` of a service, `maxPartsPerName` and `maxWordsPerName` of a name), and what is past it is `otherRuns` in that place
  alone: a flow whose parts are too many still says how it ended. The first come keep their places, and one that nothing is
  counted of any more gives its place back in the sweep. The kind of `otherRuns` is the sender's, an app's or a server's work, and no
  run's: as a flow it would keep each `ok` run of all that is past the bound for `keptDays`. A rule makes no row of it. What a
  service and a name have is read once a batch, and each new one is decided from that, as a batch may bring thousands while the
  writer is held. Two texts are one where their bytes are, as SQLite has them. An hour's row holds how long the runs took by the buckets of `durationBuckets`,
  with the time in the database and outside for each: it is by bucket, as what is asked is why the slow ones are slow. An operation's
  time in the database and outside is held to its duration, as the three parts are to make the whole.
- **A sender's day.** The apps of a project and its servers have a day each (`rowsPerSenderDay`, `bytesPerSenderDay`), half of what the two
  together have today. So a project can take twice the disk of today's methods while both stand, and as much as before once the
  former are gone, but for the rows of its counts, which have a bound of their own (below). An app's key cannot spend what the servers'
  rows need. The new groups of a day (`maxNewGroupsPerDay`) are each sender's own by the same reason. Once `shareForEverything` is used,
  the rest is for problems: a run that is not `ok`, an error, an exit, a diagnostic. Past the day everything is still counted and nothing
  stored. An app's error is then read as it arrives, with no symbol file. Where one is needed to name it, it
  is counted in no group, as a wrong one would be worse, and its launch has crashed all the same.
- **A sender's day makes so many new rows of counts** (`maxNewCountsPerDay`), of `run_hours`, `group_hours` and `launch_hours` together, on a
  full day as on any other. The key of such a row is an end or a group, a release and an hour, and the sender chooses each: by the
  bounds of the names and the releases alone, any copy of an app could make some 70 GB of them a day. No count is lost
  to it, and what is counted in a row that is there is counted there whatever the day made. Of what would want a new one:
  - a run, once the runs' part of them is made (`maxNewRunCountsPerDay`), is counted under `otherRuns` by its outcome, in its release and hour.
    That row is made whatever the day made;
  - an error, once all of them are made, is counted in no group (`in_no_group`), and a new group is not made. The rest after the runs' part
    is the errors', which an id in a word would else take from them. A row of all groups together would say of none that
    it rose. The error is still a row of `reports` where the day has room, and its launch has crashed;
  - a launch, or one that crashed, is counted always, as a release has one row an hour.
  So a day makes those rows and, past them, four at the most for each release and hour that is named: three of runs, by
  their outcomes, and one of launches. That is 676 for a release whose seven days all arrive at once, and 96 a day after. The first batch that finds the runs'
  part made says so in the journal, once a day (`ingest: sender's counts full`).
- **An error is a row of `reports`**, a server's too, with its request's id, its texts and the lines before it. An app's comes with its attributes as a server's does, since its line, which has them too, stays on the phone. A server's needs no
  symbol file, so ingest groups it in the batch's transaction, by what today's are grouped by (6.2), while an app's waits for the worker. What the platform wrote is
  a file as today; the few texts of a logged error are not, as a file each would cost more than they hold. Errors past those that a minute sends whole come as
  a count (`moreErrors`), which makes the group where none is yet: whichever of two batches comes first, the group's hour has them all.
  An app's `warn` is left out, as the SDK sends none and nobody waits for one.
- **A phone's kept lines** are what a person sends with a mail to support, up to a batch of them. They are a report that is in no group and
  that the worker never reads. Any copy of an app can send them, so an install may once in `keptLinesEvery`, and a project's apps
  `maxKeptLinesPerDay` times a day; one left out is said in the journal.
- **A flow's rule is the code's, and the process that started last has the word.** Two releases run side by side during a deploy, each
  saying its own at its next run; by arrival, the rule would go back and forth. `instances` holds what a process said of itself: its last sign of life by
  the server's clock and its end, whichever of its batches comes last, so that one that fell silent is told from one that was stopped.
- **What is kept, and how long.** An `ok` run of what is no flow goes after `soundRunDays`, as there are the most of them, its count
  says all that is asked of it, and a week is what a person who looks into a trace needs. Every other run and every report stays
  `keptDays`. The hours of a day are then added into that day's first hour, one row where there were up to 24, and stay `countedDays`: one
  table and one way to read it, by day for what is old. A page of it takes the hours' rows away in the transaction that adds them, so a stop
  between two pages neither loses nor doubles a count. A release that nobody registered goes `keptDays` after a call last named it, as today
  (6.3), with its rows of counts by the hour, in pages: any copy of an app can name releases, and a year holds the counts of those alone that
  are registered or a server's. A group goes once no row of `group_hours` is of it (`has_hours`) and nothing met it for the `keptDays`,
  or with the last release that it was met in. One whose first release goes is from then on of the first of its others,
  by either way of counting. A daily pass takes the rows of counts first, and then the groups and the releases, so what a
  row's end leaves with nothing goes in the same pass. A flow's name with a rule said within `countedDays` stays though nothing ran: that it does not run is what its rule is to tell.
- **A project's deletion** takes the new tables among its others (`tablesOfAProject`), and `runs.release_id` is no foreign key: it would want an index on
  the largest table for the deletion alone, which goes by the run's end.

## 7. Hazards, and what makes each impossible

Each was met in the Go server this one replaces or in the Swift ports, but 16, which the sampling invites, 17, which is the apps' SDKs', and 19, which is Foundation's; the mechanism and the layer that holds it are part of the design.

1. **Map order.** Rows inserted, lines printed or keys encoded in a dictionary's order differ between runs; Swift's
   `Dictionary` order is seeded per process. An accumulator that is written, printed or encoded is an
   `OrderedDictionary` (swift-collections) or an array sorted by a named key. Every value that vigil encodes is
   written by `OneRPCWire.json`, whose encoder, in OneRPC's generated files, sets `.sortedKeys`, but a long line of the
   journal, which `withinALine` writes again by `JSONSerialization` with `.sortedKeys`. A `Set`'s order is
   seeded the same way. Held
   by the gate (a swift-syntax check refuses a `Dictionary` type or an inferred dictionary literal in the sources of the
   server's targets, of the wires' and of VigilServer, the servers' SDK, and a
   `Set` type or a `Set(…)` not sorted where it is made (`Set(x).sorted()`, `Array(Set(x)).sorted()`), except a lookup
   marked `// lookup: <reason>` on the line before its declaration, and the name `JSONEncoder` outside the generated files) and by a test
   that produces each golden output (brief, answers, row ids) in two processes and compares them.
2. **A write outside a transaction.** Only the `Store` target and its tests import OneSQLite. Its write functions take a `WriteTx`, which
   only `Store.write { tx in … }` makes (one OneSQLite write transaction); reads get a `ReadTx` from `Store.read`. Held by
   the compiler: OneSQLite hands out no connection, and runs no statement outside the body of a `read` or a `write`. The
   gate's import check refuses OneSQLite elsewhere, and its swift-syntax check a `SQL(trusted:)` outside the tests, which
   would take a text built at run time as a statement.
3. **Waiting on the network while holding the writer.** OneSQLite's `write` takes a synchronous closure, so an `await` on
   the network inside `Store.write` does not compile. Held by the compiler, and by a check of the gate that plants such a call
   and expects the build to fail: the gate typechecks server/testdata/plants/await-in-store-write.swift
   against the built Store as it is and with `-D PLANT`, and expects the compiler to refuse the closure that holds the
   planted await as `Store.write`'s argument. A blocking wait
   does compile (a semaphore's `wait`, `sleep`, `usleep`, `nanosleep`; `Task.sleep` blocks no thread, and a Task the
   closure starts holds no writer): outside the tests, one of which holds the writer on purpose, a swift-syntax check
   refuses one inside a closure passed to a call named `write`, or inside a function handed a `WriteTx` or a member of `WriteTx` (in its
   declaration or an extension), which only run inside one.
4. **A nil read as a value, a zero meaning none.** Optional for what may be absent, enums with associated values for
   what depends on a case (`FindingSubject`, `Regression`, `CommitRange`, `Symbolication`, setup gaps). Held by the
   compiler, and by swift-format's NeverForceUnwrap in the gate.
5. **A decision woven into I/O.** The decision targets (`Ingest`, `Verify`, `Findings`, `Keep`, `Setup`, `Grouping`,
   `Brief`, `AgentAnswers`, `Domain`, `VigilWire`, `VigilServerWire`, and the readers: `Budget`, `Retrace`, `DebugInfo`,
   `SwiftDemangle`, `CxxDemangle`, `Tombstone`, `Reports`, `Symbolicate`, `MarkRuns`) depend on no OneSQLite, Hummingbird,
   AsyncHTTPClient, Store, Blobs, Outbound or networking; no target but `HTTP`, and `TracedServer`, which stands for a
   user's server (section 8), imports Hummingbird, none but `Outbound` AsyncHTTPClient, none but `HTTP` and `Outbound`
   NIO, but for the NIOCore of `TracedServer`, and none but `TracedServer` and `AcceptanceTests` VigilServer and
   swift-distributed-tracing, which are a user's server's. The servers' SDK, VigilServer, is no target of the server's: it
   runs in a user's server, is what swift-log and swift-distributed-tracing hand their records to, and sends by
   AsyncHTTPClient, whose requests and answers are of NIO's types, so those four are its own to import and the rest stay
   refused there (`Role.serversSDK`). Held by the gate: its import check (a target imports one of
   the package's targets, or a product server/Package.swift names, only as its own direct dependency; OneSQLite only in
   Store, Hummingbird only in HTTP and TracedServer, HTTPTypes only in HTTP, AsyncHTTPClient only in Outbound, NIO only
   in HTTP and Outbound, and NIOCore in TracedServer too, each also in its target's own tests; VigilServer and each
   module that has swift-distributed-tracing's API (`tracingModules`) only in
   TracedServer and AcceptanceTests; no `@_exported` import, which would hand a module past the check; `import
   FoundationNetworking` nowhere), and its manifest check, which reads server/Package.swift as `swift package
   dump-package` gives it and refuses such a dependency, direct or not, and any of TracedServer's that is not in
   `tracedServerMayTake`, what a user's server takes, and `Store` as HTTP's: HTTP reads and writes through `Service`
   alone, whose `store` and `blobs` are internal, and the values it reads back are Domain's. A
   decision target's sources also run no program and call no service by a way no import shows: a swift-syntax check
   refuses there `Process` and `NSTask`, the C library's `posix_spawn`, `system`, `popen`, `fork` and `exec` calls,
   `URLSession` (Foundation's own on macOS) and `socket` and `getaddrinfo`, so symbolication is vigil's own code in its
   process. SwiftPM's `--explicit-target-dependency-import-check error` cannot hold this: under Swift 6.4's default
   build system it refused nothing (an import of a target no dependency named built with exit 0), and the deprecated
   native one let a dependency's dependencies through.
6. **A clock read inside a decision.** Decisions take `now: Timestamp`; only entry points read the clock. Held by a
   swift-syntax check refusing in decision targets `Date()`, `Date(timeIntervalSinceNow:)`,
   `Date.timeIntervalSinceReferenceDate`, `systemUptime`, a clock type's `.now` and `ContinuousClock` and
   `SuspendingClock` themselves, and the C library's and Core Foundation's clock calls (`cClockCalls` in
   checks/Sources/GateChecks/SourceChecks.swift). The environment is read at an
   executable's entry alone (`Main.swift`, `main.swift`), which passes the values down: a swift-syntax check refuses
   `ProcessInfo.processInfo.environment` and the C library's environment calls (`environmentCalls`, beside it) in any
   other source file.
7. **Text parsed back as data.** Rows hold Codable facts; words are rendered only at the edge (brief, a tool's answer, CLI). The only stored text is what a person, an agent or a client wrote. Held by a gate test listing every
   TEXT column against an allow-list of such text.
8. **One report counted twice.** `batches`, and in its service a report's `dedupe_key` and an operation's trace and span, are unique, and
   counts are written in the transaction that inserts what they count, so a conflict means already counted. One
   exception, a cost stated: an operation past the keep rule (6.3) has no row to conflict with, so one sent again under
   another batch's id is counted again; an SDK sends a batch again under its own id. Held by the schema and acceptance
   tests, and the exception by `aProblemPastTheKeepRuleSentAgainIsCountedAgain`.
9. **State shared between tasks** (the rate limiter, the room of the bodies held, the open connections, the counts of strangers' refusals,
   the uploads under way, `/health`'s newest answer). Each is an `actor` owned by `serve`, but for what was found lost of the
   database (4), a lock of the Store's own (`Store.firstLoss`): the body of a write reads it, which the writer's thread calls and
   where nothing can be awaited. Held by Swift 6's strict concurrency.
10. **Deep recursion on input from outside.** A Swift stack overflow kills the process. Every recursive reader has a
    length and a depth bound that throws: the demanglers, DebugInfo (`maxResolveFunctionDepth`, its trees walked
    without recursion), a tombstone's reader, which descends only into the messages it reads, so its depth is tombstone.proto's. A tree's release is not one `deinit` frame
    per level: CxxDemangle stores its tree in an arena (one array addressed by index), and SwiftDemangle's value nodes
    hand their children to a loop as they go. The readers run on the cooperative pool (8 MiB a thread on Linux, the
    stack limit's default); SwiftDemangle and CxxDemangle are built optimized in every configuration (as MarkRuns is, for its time), since an
    unoptimized printer's frame is tens of kilobytes: the stack a test measures is the server's. A MetricKit payload's
    frames nest as JSON, which Foundation's JSONDecoder refuses past 512 levels: a crashed thread deeper than 253
    frames leaves its payload `raw(notAMetricKitPayload)`, and no coder of JSON is written here. The reader goes down the
    frames by a loop, as a type that holds itself takes stack at each: the deepest payload is read on 512 KiB, what a
    thread of the pool has on macOS, which a test holds. A tombstone's
    reader refuses a group, which no tombstone holds, rather than nest with it, held by a group refused at the depth of
    one and of a million. The other readers' bounds are held by tests of the deepest input each accepts and one level
    more, run on the pool. The bounds were measured against Linux's
    8 MiB thread stacks (the deepest accepted names use 384 KiB in SwiftDemangle and 384 KiB in CxxDemangle, which a
    test holds on a thread of that size): before a static musl build or a macOS run is relied on, whose threads' stacks
    are smaller, they are measured again there or the work moves to a thread of a set stack size.
    What a reader allocates or loops over grows with its input's bytes and no faster, so a crafted input is refused
    rather than aborting or stalling the worker or the upload. Every reader entry they call (`SymbolTable(reading:)`,
    a table's `locations`, `SymbolFile.slices`, `Mapping(parsing:)`, `look(atMapping:)`, `MapID(mapping:)`, `readTombstone`, `keptTombstone`, `Reports.read`, `Reports.kept`,
    `symbolicate`, and `Remapper`, a mapping's lookups) takes a `WorkBudget` (the `Budget` target) of the
    bytes it holds of what it reads and makes of it (a section's copy, a decoded name, a row of a table; what it holds no
    longer it gives back, `letGo`) and the steps of its
    loops: `WorkBudget(reading:)` gives `baseBytes` and `baseSteps`, and `bytesPerByteRead` and
    `stepsPerByteRead` for each byte read, or `bytesPerJSONByteDecoded` in place of the first for a report's body, which is JSON
    (`WorkBudget(decodingJSON:)`), and never more bytes than `maxBytes` nor more steps than `maxSteps`; what real files take of them, and how large a file
    they leave readable, stands beside those numbers. One file at the rates measured passes `maxBytes` first, and so do a
    report's files together: these come to `maxSteps` first only where their tables hold little, as the steps of one that
    was read stay spent. Of the targets that read, Symbolicate alone makes budgets: one for each symbol
    file of a report, and in `identify` the one of an upload. A spent budget throws `TooMuchWork`: the upload answers 400,
    and tells a file that passed the bound its size gives (`UploadRefusal.tooMuchWork`) from one too large for what the
    server may hold (`tooLarge`), which uploading it again does not mend; a symbol file the
    worker parses, within a budget of its own size, names no frame (`unreadable`), and one that parsed names none from
    the frame on whose lookup passes the budget that the lookups of the report share, of the steps of the body's size and `baseBytes`, of which a Java frame's
    lookup gives back what it only works with and keeps what its answer holds; a report whose body costs more than
    such a budget is `raw(tooMuchWork)`. Either way the report is stored, so no later pass reads it again, each
    frame with which kind of reason left it unread (`Unreadable`), and the journal says what was found. A report's symbol files and their
    parsing share `maxBytes`, and the steps of one file as large as all of them, `maxSteps` at the most
    (`symbolicate`'s `sharing`, which the worker gives it, as the upload gives `identify` the bytes of its budget, so a test
    sets either small): files
    past `maxBytes` together leave the report `raw(tooMuchWork)`, by their sizes and before one is read, and a file parsed once the
    others spent the rest names no frame, so a report naming many large files costs no more than one budget. A file
    that was read holds of it what its table or its mapping does, all that was made to read it being let go
    (`SymbolTable(reading:)`; each name and path that its table keeps is counted once, however many functions share it),
    and one that was refused holds nothing; the steps of either are spent. An upload
    is held once, read from its file once it is whole, and it and what its reading makes of it hold `maxBytes` at the most, of
    one upload at a time. Work is shared rather than
    repeated: an ELF or Mach-O string table's string (a symbol's or a section's name) is decoded once however many names
    point at it, the symbols' sort ranks each name's string once, a section name longer than any DWARF section's is not
    copied, and an entry of the DWARF is drawn for what it holds at each decode, its list of attributes and its strings,
    and while one that is not UTF-8 is repaired for the room that this takes, and no entry is held while another it names is
    read; units that share a line program read it once, and each of its files' paths is cleaned in one buffer however many segments it
    has (`cleanPath`); a
    function's sequence is found by a binary search; an ELF's relocation symbols are read once, and of debug sections of
    one name only the last is read; a tombstone's mappings are indexed once; a mapping is parsed once a report, each of
    its names is kept and hashed once and stands in a key as its number (`NameID`), so a class's long name costs the
    same however many its methods are, and its frames are remapped one at a time until an exception's frames are kept,
    one asked for again by the answer that was made then (`Remapper`), each drawn with its names' bytes before they are made and the file guessed of a class made once for its frames. A number from outside is checked before
    arithmetic or a subscript uses it: a universal Mach-O's slices are at most `maxUniversalSlices` and apart, an ELF's compressed
    sections inflate to `maxInflatedSectionBytes` together, units read `.debug_abbrev` once, a LEB128 is at most `maxLEB128Bytes`, CxxDemangle
    prints at most `maxOutputBytes`, a GNU build id is at most `maxBuildIDBytes`, one obfuscated frame retraces to at most `maxFramesPerFrame` calls inlined into one another, each of at most `maxMethodsPerCall` methods, and an exception keeps at most
    `maxFramesPerException` frames. Held by a test of each bound; by the inputs once crafted to abort or
    hang a reader (`CraftedInputs`), each read by a test, or by `ReaderFuzz` alone, which holds its time and its memory and not what it draws; and by the gate: a swift-syntax check refuses a
    `for`, `while` or `repeat` loop in DebugInfo, Retrace, Reports, Symbolicate or the Tombstone reader whose body does
    not open with a plain `try budget.step(…)` (DebugInfo's and the Tombstone reader's `try budget.draw(…)`, of steps),
    so every turn draws, and a
    for-in with a `where` clause or a case pattern, whose filtered turns skip the body; either stands with `// bounded:
    <why its bound is a constant or already drawn>` among the comments before it, and a marked loop that also draws is
    refused, so the marker cannot outlive the draw. A draw of a literal 0 is no draw, and a draw whose count comes to
    0 as it runs (a variable, an empty line) still draws one step, as `step` draws one at least; a `forEach`, a `reduce` or a
  `sequence(…)` in those readers stands only with the marker before its statement, as each iterates like a loop; and a
  reader takes its `WorkBudget` from its caller, none but Symbolicate (which gives each symbol file one of its size)
  making one. The check sees that a turn draws and not how much: a turn that does more than read a few bytes draws for it (the depth of
    the heap that orders a function's inlined calls, `stepsPerEntry` for an entry of the DWARF and again for finding it by
    its offset, `stepsPerLookup`, `stepsPerRelocation`, `stepsPerJSONDecoded`, the bytes of names that are sorted), so that a step takes some
    10 ns of a release build, as it was measured to in the crafted files; `ReaderFuzz`'s bound of an input's time
    alone is held. Iteration by another closure (`map`, `filter`) or by recursion is held by the crafted inputs' tests
    and by `ReaderFuzz`, an executable target the gate runs after the tests: the crafted inputs, then 5 s of random mutations of server/testdata's fixtures (a bit, a byte, a large integer, an inflated
    LEB128, a cut, a repeated run, and in a payload or a mapping a number that ends a decoder, hazard 19), each through the entries the worker and the upload call (a mapping also through
    `symbolicate`, with a report of 64 causes naming it), a new seed each run, with `SWIFT_DETERMINISTIC_HASHING` set so
    one repeats; its watchdog fails the gate when one input takes more than 20 s of processor time or the process grows past `maxBytes` and 512
    MiB resident (checked after each input as well), leaving the input; on Linux it caps its own address space at
    4 GiB, and the gate its run at 120 s. Some of its inputs are C++ and Swift names, recorded and crafted ones with a part
    repeated, each repeat naming what the one before it added.
    What a C++ or a Swift name costs does not follow from its length: a substitution names a part again, so a walk of a
    few nodes visits 2^depth of them, and a repeat count makes up to `maxRepeatCount` of one. Each name is therefore read within a budget
    of its own (`WorkBudget.ofAName`: `stepsPerName` and `bytesPerName`), from which every node made or pushed, every
    visit of a walk and every list made anew is drawn; a name past it stands in its frame as the file holds it, the
    journal says so (`refused_names`), and the rest of the file is read. What the names of a report's frames take is drawn
    from the budget of the report's lookups as well. The
    swift-syntax check of loops leaves the demanglers out: a turn of a loop there can cost more than one step (a list
    made anew, code points moved, a literal read whole), and a recursion over shared parts is no loop, and the check sees
    neither. The crafted names of their tests and `ReaderFuzz` hold them. A look ahead in a C++ name moves past nothing and
    draws nothing, so the digits that end a name, which may be a local name's discriminator, are looked for once a name and
    not by each local name in it: a test counts the bytes read (`theDigitsThatEndANameAreLookedForOnce`). A name's budget is given by `readingAName`
    alone, which draws the name's steps from who asks: the check refuses `WorkBudget.ofAName` in a reader or a demangler,
    and a budget made there by `.init(…)` as one made by its type's name.
11. **A refusal worded in an internal term.** Errors are typed (`throws(IngestRefusal)`, `throws(UploadRefusal)`,
    `throws(Refusal)`, `throws(QueryRefusal)`, `throws(AdminRefusal)`, a storage failure a case of the last two), and
    for each type one switch maps each case to its words. It is the surface's `words`, beside the status where the surface
    is HTTP, but for two: an `IngestRefusal`'s and an `UploadRefusal`'s is `APIError.init`, with the status too; a
    `Refusal`'s `words` gives the words alone, as its one status stands in the switch over the `VerbRefusal` that holds it.
    What is wrong with a mapping's line has its words at `BrokenLine`, as an upload's answer and the journal both say it.
    Held by the compiler's exhaustiveness.
12. **Untyped text in the journal.** A line whose keys no compiler checks cannot be queried by the runbook. Held by a
    swift-syntax check refusing `import Logging` and `Logger(` outside Journal, HTTP, the executable's entry and
    TracedServer, which logs as a user's server does, and by an acceptance test that every line serve writes parses as
    JSON with the common keys.
13. **Code only Linux's Foundation accepts.** The server runs on Linux, and a contributor on a Mac builds and runs it too.
    The two Foundations differ: a for-in over a FileManager directory enumerator builds on Linux and is refused by macOS's
    in async code. Held by the gate's build of every target, the tests' too, on macOS, and before that, on Linux, by a
    swift-syntax check refusing a for-in over `enumerator(…)`, or a name bound to one, unless it iterates `.allObjects`.
    Foundation on macOS also brings in the Objective-C runtime's types (`Method`, `Ivar`, `Category`, `Protocol`, `IMP`,
    `Selector`, `ObjCBool`, `objc_property_t`), so a top-level type of one of those names builds on Linux and is
    ambiguous on macOS in a module that imports both: a swift-syntax check refuses such a declaration, and one named
    under Apple's prefixes `objc_`, `mach_` and `NS`, where macOS declares more (`objc_super`, `mach_header`, `NSZone`).
14. **A closure compiled under another's name.** Swift 6.4.3 gives a closure in a macro's argument (`#expect(rows.filter
    { … }.isEmpty)`), written inside a closure's body, the mangled name of the next closure of that body, and emits only
    the first: the second call runs the first closure's code with no warning (the emulator test's findings filter
    answered the setup filter's empty rows; the object file held no code of the second). Held by a swift-syntax check
    refusing, inside a closure, a freestanding macro whose arguments hold a closure: the value is bound to a `let`
    first. A function's body and a macro's trailing closure (`#expect(throws:) { … }`) were not seen to do it.
15. **Foundation's Process on Linux.** Swift 6.4.3's `Process.run` lists /proc/self/fd to close the child's
    descriptors and copies each entry's 256-byte name field out of readdir's buffer: with about 1,350 descriptors
    open the last entry's copy reads past the buffer, a signal 11 when the next page is unmapped. The acceptance
    tests reached 1,600 (Process also kept each child's two output files open), and a loop of the harness's calls
    died in 5 runs of 8. Held by the gate: VigilHarness's `spawn` (the C library's posix_spawn, the child closing
    every descriptor from 3 itself and starting with no signal blocked, which the tasks' threads block) is the one way
    a program is run, a test's command through its `run`; a swift-syntax check refuses `Process` and `NSTask` in
    every target, and the C library's spawn, fork and exec calls outside VigilHarness; the package
    checks/, which the check does not read, runs every program by posix_spawn too (github.com/at-least/process-runner). A child's end says whether
    it exited or a signal ended it (`ChildEnd`), so a signal's number is never read as an exit status.

16. **A sampled count read as the whole, or the whole as sampled.** A rate of weights over a count of records, or a
    test's power read from weights, is wrong by the rate and passes every test at rate 1. Held by the compiler: a
    count is `Sampled`, `Estimated` or `WholeCount` (a problem count, every problem being sent; 3), none convertible
    to another or to `Int` but by a named property, and a rule's `rose` takes a count only with an expectation of its
    own population: `Expected<Sampled>` of what was sampled over the sessions sampled (crash_rate), `Expected<Estimated>`
    of a whole count over the estimated sessions (error_rate). So it is held from the rule to each reader of what it
    found, through the database: `Regression` has a case for each rule, with the numbers that rule compared and those
    that a fix's judgement or a brief reads beside them, and none that no reader reads for that rule. Each is stored as
    its type, a p95 by a name that says its unit, under a label of its own in the JSON of a finding's evidence and log
    and of a deploy's verdict, and the compiler asks every reader for each rule. A rise (`Risen`) stores its count beside an expectation and an exposure of the one population
    that count is over (`RateCount`), so a dismissal's level, a fix's rate and a brief's words put no number back into a
    population, but in two places: a volume's fix, which judges an app's sessions and a server's runs by one arithmetic
    and takes both as weights (`VolumeSeen`), and the daily pass's week of an operation, whose estimated runs are taken
    as no fewer than its problems, each of them a run (`fixRule`). And by tests of each rule at a rate under 1. A problem from outside
    the sample read as one of it is the same mistake once more: the count rows keep the sampled records' counts apart
    from the problems' (`operation_minutes`' `problems`), and the rules' tests run at a rate under 1 with failures from
    installs not sampled and a rate changed between the windows.
17. **A crash while a batch is being sent.** A recorder whose one queue or thread writes and also waits for vigil's
    answer keeps what the app does meanwhile in memory, for as long as the network takes: an app that dies then loses
    its last lines, its logged errors, the operations it began and a MetricKit payload, which Apple hands over once, and
    the next launch cannot know that anything is missing. A launch sends first thing, so an app that crashes at its
    start is the likeliest to meet it. In the Swift SDK `Sender`'s calls are `async`, and the recorder's queue runs
    synchronous closures and the synchronous methods of the actor whose executor it is, where an `await` of an answer
    does not compile; a Task of the actor's awaits it, which leaves the queue to what else it is given. A wait that blocks the queue's thread does compile (a semaphore a Task signals, the hazard's own form): a swift-syntax
    check refuses, anywhere in the Swift SDK's sources, a queue's `sync` or `asyncAndWait`, either of which would hold
    the app's own thread through a trim and never end on the recorder's queue, and a call of hazard 3's, but for
    `Task.sleep`, which blocks no thread. It goes by those names: another call that blocks (`pthread_cond_wait`, a lock,
    a read to a file's end) it does not know. Held by the compiler, by that check (`swiftSDKWaits`), and by tests with a
    sender that does not answer until the test does (`whatIsLoggedBegunAndEndedWhileASendIsUnderWayIsOnTheDisk`,
    `aPayloadReportedWhileASendIsUnderWayIsOnTheDiskAndGoesAfterIt`). In the Android SDK `Sender`'s calls block, and
    the recorder has a thread for them alone, which hands each answer to the one that writes. Held by tests with such a
    sender (`aCrashWhileASendIsUnderWayIsSentByTheNextLaunch`, `anOperationBegunWhileASendIsUnderWayIsOnTheDisk`,
    `anExitReportedWhileASendIsUnderWayIsOnTheDiskAndGoesAfterIt`); no compiler and no check refuses a call of
    `Sender`'s on the thread that writes.

18. **A number from outside that an Int has no room for.** Swift ends the process where a Double that an Int cannot hold is
    made one, and a weight, a rate and an expectation are Doubles reckoned from what a caller sent. `Int(holding:)`
    (Domain) is the one way: the nearest whole number, held at the Int's ends. Held by the compiler: Domain has
    an initializer of the spelling of Swift's own for a Double, deprecated, of each type of up to 64 bits, which stands
    before Swift's in each file that imports Domain, and the package builds with warnings as errors; and by a check of
    the gate that plants such a conversion to each. A file that does not import Domain is not held: none of those under
    Sources but the harness's has a
    Double to convert.
    A `SamplingRate` is `SamplingRate.least` at the lowest, wherever it comes from (`service set`, a batch, a stored
    row), so a record's weight is bounded where it is read, and so is each sum of weights. SQLite fails a sum that
    passes an Int64, and the pass that asked it with it: a row a caller's own number is added to stays at
    `maxStoredCount` (section 4).
    An acceptance test sends each number of the two schemas, whose fields it reads, at the ends of what its field holds,
    then a look, a daily pass and every query read what was stored.

19. **A JSON that ends its decoder's process.** Foundation's JSONDecoder stops the process, with no error to catch, at some
    long numbers with an exponent where an integer of 64 bits goes, or an enum or a time read as one, on Linux and macOS;
    a Double, a Decimal or an Int32 there is read or refused. And it takes stack for each level that a JSON nests and a type
    follows. A report is stored before it is read, so one such would end each start that reads it again, until it is given
    up (6.2). So whatever a stranger wrote is decoded in one of two ways:
    - A request's body by `OneRPCWire.read`, which refuses such a number and more than 64 levels before Foundation's
      decoder has the bytes: OneRPC reads a method's own by it, and vigil a tool's call and an MCP request. The
      answer is a 400 with why, which an SDK drops its batch on, and MCP's is JSON-RPC's parse error (-32700). So is MCP's
      to a body with a text that is no JSON's, as the whole is then none: a line end or another control character not
      written as its escape, an escape that JSON has not, bytes that are no UTF-8. The decoder finds these only in a text
      that is asked for, so `readCallersJSON` looks at each text first. What is JSON and no request is -32600, and what is
      no `params` of its method -32602, each with the request's id where that was read.
    - What nests deeper than `OneRPCWire.read` takes, a MetricKit payload, and what is read a line at a time within a budget, a
      header of an R8 mapping, by types whose whole numbers are each a `WholeNumber` (Domain), read as a Decimal, which holds
      each number of 64 bits as it was written; a fraction that begins past its 38 digits is not seen, and the number is read
      as whole. What is no whole number, or none its field has room for, loses the least
      that it can: a payload's signal, exception type or thread that did not crash is left out alone, and the crash's
      message, which is no part of its fingerprint, says `signal not read` or `exceptionType not read`, as the type is a part of
      it and such a crash may stand in a group of its own; a frame's offset of the thread that crashed leaves it `raw(notAMetricKitPayload)`; a header with a
      line that is no whole number of 0 to UInt64.max names nothing, and a line past Int.max up to there is left out alone.
    What vigil wrote itself, by `OneRPCWire.json` and from values it had read (an exit record and a logged error as stored, a
    column of the database), is decoded as it is: no number in it is spelled as a caller spelled it. That call refuses what
    `read` would refuse, a value of more than 64 levels and a key of more than 30 combining marks in a row, and a refusal
    would end the process where a report's body or an answer is written, and the pass or the request where a column is. No
    caller brings one about: the types written are vigil's own, their keys the names of fields, and each text of a caller's,
    an attribute's key and an operation's name too, is a value, which may hold any. Two lines are written of names that are
    not vigil's: a verb's body by the CLI, which refuses such a parameter's name first, as a mistake (exit 2), and a line of
    Hummingbird's or NIO's log, whose metadata has their keys, and which is told as `journal: line not encoded` where
    `OneRPCWire.json` refuses it. Held by the gate: a
    swift-syntax check refuses the name `JSONDecoder`, as a type or in an expression, under Sources/ but in the functions
    that `decodersMayStand` (checks/Sources/GateChecks/SourceChecks.swift) names, each with how often it stands there and
    why it may, and in what reads the tests' own server; and it refuses an entry of that list which no file meets. It does
    not see the types that such a function decodes: `ReaderFuzz` gives both readers such numbers, and tests send them to
    each route, to ingest in every number of a recorded payload, and to a start that finds one stored.

## 8. How it is verified

- **Acceptance tests** are the `AcceptanceTests` target, `AndroidEndToEndTests`, which holds the one that runs an Android
  emulator, and, on macOS alone, `MacAcceptanceTests`, which holds those that
  need `VigilSDK` (an app's client of the same HTTP surface: its queue and sender against the server) or a simulator.
  What they send, ask and wait for in the same way is `AcceptanceFixtures`. Their only other dependencies are `VigilHarness` (starts the built
  `vigil` binary, server/.build/debug/vigil, which `swift test` builds, by posix_spawn (hazard 15), on a free port with
  a SQLite file and a `BLOB_DIR` of the test's own, and runs systemd's notify socket in process, on POSIX sockets, as
  only HTTP and Outbound take NIO), `VigilWire` and `VigilServerWire` (to build an app's and a server's batches),
  `VigilServer` and the `Tracing` it is called by (a server's client of that surface), and `CraftedInputs` (bytes that a
  reader once failed on); each target's are
  `acceptanceTargetsMayTake` (checks/Sources/GateChecks/Roles.swift). They go in
  through HTTP and the CLI and read back through them, or, what no tool answers, by RUNBOOK.md's queries on the
  run's database. Every process of a test's folder reads the test's own clock
  (`ServerClock`), which stands still until the test moves it, so no test rests on how long its steps take; a test that
  reads back lines a real device stamped, as the iOS app's does, runs its server on the machine's
  (`withServerOnTheMachinesClock`). At most `testsAtOnce` of the server's tests hold a folder at once (`withFolder`),
  these with their servers and the unit tests that write files alike; the rest wait. The gate's import and manifest checks
  keep these targets and `AcceptanceFixtures` from Store, Blobs, OneSQLite or a decision target; they run on Linux, where the manifest names
  the Mac's target for them alone, and refuse a folder of the server's Sources/ or Tests/ that is no target's. They are written from this file.
- **Each acceptance test is seen failing** on a planted mutation of the code that decides it, before its stage is
  committed.
- **Unit tests** of the decision targets take values and no database. `Store` tests and `Service`'s, which hold what a
  call writes, write a SQLite file of their own. The readers' tests read the recorded answers of the platforms' tools
  under server/testdata.
- **A test's files**: a test of any package that writes one makes it in a folder of its own, deleted at the test's end,
  passed or failed, and closes a store before that. The two SDKs' own tests end each recorder before that too; those of
  MacAcceptanceTests end none, and rest on all it held having been sent. The server's take the
  folder by VigilHarness's `withFolder`, checks/'s by TestFolder's, the Swift SDK's by the trait `.ownFolder`, which its
  `temporaryDirectory()` asks for, and the Kotlin ones by JUnit's `TemporaryFolder` rule with `assureDeletion()`. A
  folder that cannot be deleted fails the test. The repository's checks refuse a test that takes the temporary folder
  itself.
- **The API**: GenerateAPITests holds the generated files to the schemas of sdk/swift/Schema, and OneRPC's own tests
  hold its wire format on Linux's and Apple's Foundation and in Kotlin; `Ingest.plan`'s unit tests hold what ingest
  refuses, skips and counts; MacAcceptanceTests (the SDK is Apple's alone) runs the Swift SDK's real queue and
  sender against a harness server of its own: what it stores, what it refuses, and the recorded iPhone payload passed
  through the subscriber's path, a new error whose brief names the frames of the fixture dSYM.
- **The status**: the `status` tool and the head of `findings` through the CLI and MCP (AcceptanceTests), its lines
  decided from values (FindingsTests). No page is served, so no test opens a browser, and every test of the server is
  Swift.
- **The servers' SDK**: its holding, sampling, queue and sending as unit tests of its package, and its batches against
  the harness server as acceptance tests, which run `TracedServer`: a server as a user's is, with Hummingbird and
  the SDK, a target of server/Package.swift that is no part of vigil. A trace is read back by the `trace` tool, and
  how it was sampled, which no agent's answer says, by RUNBOOK.md's query of that.
- **A trace end to end** on Linux, AcceptanceTests' `anAppsFailedRequestAndTheServersLinesAreOneTrace`, run when
  `ANDROID_HOME` is set: the Kotlin SDK runs on the JVM, its sources and those of e2e/trace built and run as a module
  of e2e/android's Gradle build, and opens a launch as `Vigil.start` does, but for Android's `Context`, which no JVM
  has. Two operations each make a request to a `TracedServer`, which answers one and fails the other: the app's
  operation, the server's spans under it and the server's lines are read back as one trace by the `trace` tool, of each.
- **Android end to end** on Linux, on an emulator of the run's own (API 34, e2e/android/emulator.sh), AndroidEndToEndTests'
  `anAndroidAppsRunsAndCrashesAreStoredWithTheirFramesAndLines`, run when `ANDROID_HOME` is set. VigilHarness's `withEmulator` starts
  the emulator and an adb server for the run alone, ends both when the test passed or failed, and fails the test where a
  process of them is left alive or holds a file open for writing outside the run's folder; its comment says why the adb
  server is not shared. No adb command of a run starts a second server where the run's own has ended, as the
  `adb reverse` the app reaches the server by ended with it: a test that fails after that names the end in its failure,
  and one that passes all the same says it on standard error. So runs on one machine share no device. The emulator takes
  the first pair of ports it finds free: the test holds the pair it would take first and expects another; where another
  process holds that pair, the test says so on standard error and does not check which pair the emulator took. Of the
  emulators its adb server lists it expects its own alone. The test builds the e2e app's release with the SDK, runs
  `release.sh` (mapping, native libraries, registration with the APK's version and build) against a harness server, installs
  it, launches it once and has Android make its activity anew, crashes Java and native code, and relaunches. It asks the
  tables that `SendBatch` fills (6.7) for each operation that ended, one that a launch was ended before it sent too, for each launch and
  crash, for a group of each crash and of the error logged from a class R8 renamed, and for the record of the device's lines, and
  asks `vigil report` for the retraced and symbolicated frames, the logged error's past the SDK's own; the lines before each crash
  are those of the launch that crashed. Each launch first calls `Vigil.start` with a Context that has no ActivityManager, which throws and begins nothing,
  so its four launches are four starts: the e2e app
  finishes its activity before it crashes in native code, so Android starts no process of its own after the crash (5.1;
  without it one native crash in ten to twenty was followed by another launch), and the test launches again only once Android's exit records name the crash and its
  activity manager holds no process of the app: the next launch's stop comes before the crash of a process that is
  started and not yet named, and writes itself over the crash in the record of one that has ended and is still held, and
  `pidof` finds neither. A count that is not the expected one, or a group that never comes, prints each stored batch's
  journal line, the activity manager's lines of the app's process starts and deaths, and the exit records.
- **iOS on a Mac**: a simulator gets no MetricKit, so the Mac runs `swift test` of the SDK, and MacAcceptanceTests'
  `theIOSAppsReleaseStepAndLaunchReachTheServer` takes the e2e app that checks of the gate built before it, as a
  simulator is one turn of the Mac's, for which other repositories wait: `ios-project` generates it (e2e/ios/project.yml, by
  xcodegen, into an ignored project), and `ios-app` builds it with the SDK from the root Package.swift, between
  `ios-app-begun` and `ios-app-built`, which keep the time at which that began. An app that is not
  there or is older than its sources fails the test. The test runs its release step (e2e/ios/release.sh: the
  dSYM's DWARF uploaded, the release registered) against a harness server on the Mac, installs it on the simulator
  `VIGIL_SIMULATOR` names, launches it, and reads its lines back, the error it logged as a group of its `#fileID` and
  `#function` that crashed no session, and no setup gap. The gate's `tests-on-macos` step makes that simulator for the
  run and deletes it after (one-gate.json's `simulator`); run by hand with none, the test fails with the command that
  gives it one, and it says on standard output how long each of its stages took; the recorded iPhone payload goes through the SDK's subscriber path in
  `aMetricKitCrashSentByTheSwiftSDKIsBriefedWithItsFrames`. A person checks a real device's crash after each SDK
  release, and its payload is recorded as new testdata.
- **The release binary**: checks/'s ReleaseSmoke builds what the box runs (scripts/release-build.sh: the release configuration
  with `--static-swift-stdlib`, since the plain release build needs 13 libraries of the toolchain that no Debian
  package holds; stripped; stamped with the commit, 5.5's `version`) and runs that file: it
  runs on Debian 13 alone and refuses one that loads a library of a package (`dpkg -S`) outside the run section of
  debian/packages.txt, needs a glibc symbol newer than Debian 13's, looks for a library in a home directory, or
  says another version than the checkout's; then `init` makes its database in an empty directory, and there, under
  the unit's umask, with the unit's variables and none of the machine's, serve listens, the database is 0640, a project is created, RUNBOOK.md's
  deploy-check batch is answered 200 and an old format's 400, `/health` and the status tool (asked with a token made there) answer, SIGTERM ends it
  with 0, the journal holds no line of the level `error` or `critical` (swift-log's, which a library may write), and its
  standard error holds nothing. `--in-debian` adds the same run
  alone in a bare `debian:trixie` container holding only the run section's packages, as an account without rights and with
  the container's variables;
  RUNBOOK.md's install step runs it before the binary is copied. Neither is part of the gate: the release build takes 20 s when nothing
  changed, 1.5 to 2 minutes after a change to a base module and 3 to 4 from nothing, so a break only the release
  configuration shows is found by ReleaseSmoke, not at a commit's gate.
- **The gate** is one-gate.json, run by OneGate's command (github.com/at-least/one-gate): `one-gate test` before each
  commit, the test steps that have not passed for the files they read; `one-gate test --all` every step. Its checks and
  steps, with what each runs and reads, are that file's, after OneGate's standard, which leaves the repository no
  configuration of its own. What a check needs a program for is Swift, which a compiler checks, where a shell script
  would run on past a mistake: the package checks/, its own so the server never links swift-syntax, its tests run
  before it judges anything, with a planted case of each rule. checks/ and the server are built with SwiftPM's native
  build system (the Swift SDK and the servers' SDK with the default one, as an app and a user's server build them), deprecated but rebuilding an edit in seconds
  where the default one's planning alone takes about 10. The server's tests run on Linux, where
  the server does, as do the repository's checks, the plants and `ReaderFuzz`. macOS builds the server with all its tests
  (hazard 13) and runs what it alone can tell of, its step's targets in one-gate.json, so a new test is Linux's unless it is
  written into one of those. `AndroidEndToEndTests` is a step of its own
  (`android-end-to-end`, whose `why` in one-gate.json has the reason), and OneGate refuses a target that no step
  names. The servers' SDK's own tests are one step, run
  on both: a user's server runs on Linux and is built and tried on a Mac, where the SDK has code of its own and
  AsyncHTTPClient another client under it. Of the runs that share a home's
  `~/.cache/onegate/locks`, one holds the machine at a time, a second waiting and saying so, as two checkouts' runs
  would share its cores. Runs with a home each, that folder not shared, do not wait for each other.
- **The repository's checks** are checks/'s too, run with those of section 7 over the files git lists (those it has
  and, but for the first check, those not yet added and not ignored), each with a planted case in its tests and a
  refusal when it reads too little. A file that git itself says is deleted is left out; any other that git lists and that
  cannot be read ends the run, as do a warning of git's beside its list and a target's folder that cannot be read:
  - No text marks whose decision a sentence is, with a date or without: a test named for the behavior holds it, and
    the sentence keeps its reason. Read in the documents, the sources (Kotlin, Swift), the scripts, the workflow and Gradle files, and deploy's units.
  - A symbol file has one name in every text and identifier.
  - No key or token is shown or run among a program's words, which every user of the machine can read while it runs: no
    `Authorization` header as a word of `-H` or kept to become one, and no key's variable set among the words of another
    program. The ways it does not tell are in the comment of `keysInWords`
    (checks/Sources/GateChecks/RepositoryChecks.swift).
  - No Swift or Kotlin test takes the system's temporary folder itself, as what it makes there stays after it. The check
    goes by the names it lists (`swiftNames`, `kotlinNames` in checks/Sources/GateChecks/RepositoryChecks.swift), so a
    way to it by another name is not seen. In each of the two Swift SDKs' tests the one file that gives a test its folder
    may take it.
  - A test that Linux leaves out stands in a target that macOS runs, of the server's those of the step `tests-on-macos`: in
    another it would be run nowhere. So a test of another target stands under no condition but the first clause of an
    `#if os(Linux)` (`testsThatRunNowhere`, checks/Sources/GateChecks/MacsHalf.swift).
  - The iOS app's end-to-end test, where it finds no app built, says how to build one by the gate's own commands.
  - Each constant of server/Sources/HTTP whose name ends `LimitBytes` bounds a body, and an acceptance test uses it by name.
    What that test does with it the check does not see.
  - A Swift file whose first line ends `(THIRD_PARTY_NOTICES.md).` is named in THIRD_PARTY_NOTICES.md, by its path,
    a `{A,B}.swift` list or its folder's `*.swift`.
  - No file under a testdata folder holds a home directory's path with an account's name; `shared` stands for one.
  - No build file (a Package.swift, Package.resolved, .gradle file) names Sentry.
  - The Android SDK takes kotlinx-serialization-json and its two plugins alone. sdk/swift/Package.swift names no package
    and the targets VigilWire and VigilSDK, the second depending on the first alone, VigilWireServer, depending on
    VigilWire alone, VigilServerWire, and VigilServerWireServer, depending on VigilServerWire alone.
    sdk/swift-server/Package.swift takes the packages of `serverSDKPackages` and the products listed with each alone, of
    sdk/swift's the VigilServerWire target, and holds the targets that `SwiftSDKManifest.servers` lists and no other,
    VigilServer depending on VigilServerTrait beside those products. The root Package.swift takes the same packages, by the same floors, and each
    product of theirs under the trait `Server`, with no trait enabled by default, and holds the targets that
    `SwiftSDKManifest.root` lists (checks/Sources/GateChecks/RepositoryChecks.swift) and no other, those of the apps' SDK
    taking no package.
    sdk/swift-server/Package.resolved pins what server/Package.resolved does of the packages both name.
    checks/Package.swift takes swift-syntax, OneRPC and ProcessRunner alone. The packages server/Package.swift names are
    held by the manifest check against the list of section 10, by URL (its direct ones: what they bring is theirs).
  - The two SDKs offer one surface: every declaration an app can name (Swift read with swift-syntax, Kotlin by its
    declarations' keywords) has the same name on both, letter case apart, but for those that `namesOfOneSDK` lists as offered by one alone, and both have the severities info, warn,
    error and fatal; and the Swift SDK's queues hold a batch to VigilWire's limit unless a test gives another: each
    argument `batch:` in that SDK is `batchLimitBytes`.
  - The servers' SDK shows a server the declarations of its set-up alone, a type's members and what an extension adds to
    another package's type among them, and what each type it declares public conforms to (`serverSDKDeclarations`): its spans
    and its handler are given as swift-distributed-tracing's and swift-log's.
  - An admin command is named `vigil-admin`, as it is run on the box (5.5), in the documents and in what the Swift, the
    Kotlin and the shell scripts say, but in the harness, which runs the binary itself. Which other files are not read, and
    where a command broken over two lines is not, `adminCommands` and its comment say
    (checks/Sources/GateChecks/AdminCommands.swift). The commands are read from `VigilAdmin`
    (server/Sources/vigil/Admin.swift), the root the binary parses them under, so their own usage says `vigil-admin`
    too; each it lists is declared in that file and says its `commandName`.
  - A value two languages or two programs must each write is one in all of them, read in its own unit: the table
    `sharedValues` of checks/Sources/GateChecks/SharedValues.swift names each with what breaks when one differs. The
    lines an SDK writes of its own (`vigil.queue status=full`) have the same words in both of the apps', but for those that
    `linesOfOneSDK` lists as written by one alone, and each of the servers' SDK's is one of theirs.
  - No document gives the value of a constant of the server or the SDKs beside its name: the code alone says it. Nor does the doc comment
    of what an app or a server calls in an SDK give a number, but a version after its system's or tool's name or in code.
  - RUNBOOK.md lists each journal line with its level and fields as the `JournalEvent` types have them, and the
    settings, the port and the unit's values as the binary and deploy/vigil.service do.
  - The hazards of section 7 are numbered from 1, each number once and in order, as the sources and one-gate.json name a
    hazard by its number.
  - Texts point at what exists: in the root's documents, this file, scripts/, deploy/
    and the whole-line comments of the root Package.swift and of the Swift under server/, sdk/swift and sdk/swift-server, a path under one of the repository's folders is a
    file or folder git lists and a document named in capitals is one of the root's; a test named in a `Tests:` list
    of section 10 is a Swift `@Test` function or a Kotlin test `fun`. A glob, a path with a placeholder and a build
    product name no one file and are not read; what a stage not built yet will make is listed, and leaves the list
    once it exists.

## 9. Not in this server

- Every record: vigil samples by design, and what no sampled record and no problem shows is not seen (6.3).
- Sampling decided in vigil after the records arrive (holding every trace in its memory until its end to keep the
  failed ones): it would take every record over the network and lose what it held at a restart; a server's SDK
  decides at the source instead (5.4).
- Metrics (OpenTelemetry's, swift-metrics', MetricKit's metric payload, none of which has been seen): an operation's
  count, failures and durations are read from its records.
- OpenTelemetry and OTLP. In the apps it has no report a frame of which vigil can symbolicate (a binary's id and an
  offset), keeps less across launches than the SDKs do, and would bring a dependency the SDKs refuse (5.1). In the
  servers, what makes a problem always sent is a step that holds a trace until its root ends, and swift-otel 1.6.1 keeps
  its processors, sampler and exporters internal (`OTelSpanProcessor`, `OTelLogRecordProcessor`, its exporter
  protocols), so no such step can stand before its export; its public `Tracer` reports the server's own sampling, not
  the incoming flag. Without it vigil holds the servers' API and settings as it does the apps'. A server in another
  language would need OTLP ingest or an SDK of its own, added when one exists.
- A server process's own crash: Swift's backtrace goes to its journal, and no record of it reaches vigil; its
  lines before it do, as any problem's.
- Health checks, outages, jobs and check-ins.
- Any page, any message pushed to a person (a chat bot, mail) and a record of who was told, a scheduled agent, a list
  of what waits on a person: an agent in a session the developer opens is the one reader (1).
- The release step as a stored finding with a dismissal per release: setup gaps are computed and cannot be dismissed.
- The schedule table, the in-memory symbolication queue and its 503, `pending` copies of reports: the domain rows say
  what is due, and `reports` is the queue.
- The Go server's data, its batch formats and stored formats: the server starts on an empty database and an old
  build's batches are not received. `POST /v1/batches` is answered 400 before any key is read, its body unused, which
  is not support for the old format: an SDK of the Go server drops a batch on 400 alone and sends it again for good
  on any other answer, so the 400 tells the builds still installed to stop (`ingest: old format refused`, a line a
  second at most with how many were answered since the line before).

## 10. Build order

Stages 1 to 26 are built; 27 and 28 are not. Each stage is gated (`one-gate test`) and committed alone. A stage names the
tests that hold it; an acceptance test is seen failing on a planted mutation before its commit. The server's
dependencies are these and no other (held by the gate's manifest check, whose list a stage adds a package's URL to),
each added by the stage that first needs it: zstd's own SwiftPM package (3), swift-syntax (6, in checks/ alone), OneRPC
(7, in checks/ alone, which generates the API's code), OneSQLite (8), swift-collections (where an ordered accumulator is
first written), Hummingbird 2, swift-http-types and swift-nio (HTTP takes its bytes, addresses, times and errors, and its channel's handlers, by which it bounds a
body's time; Outbound the head and the bytes of AsyncHTTPClient's answers; TracedServer the address of a caller),
swift-nio-extras (NIO's own, already built for Hummingbird: the parts of a request as they pass through a connection, by
which HTTP bounds a body's time),
swift-argument-parser and swift-crypto (SHA-256 of a token and a diagnostic; Apple's, already built for
AsyncHTTPClient) (9), AsyncHTTPClient (9, in Outbound); zlib is the system's (3);
swift-log, the language's own logging API, through which Hummingbird and NIO log, in Journal, HTTP, the executable's
entry and `TracedServer`, which logs as a user's server does, alone; and swift-distributed-tracing (25), in the
end-to-end tests of the servers' SDK alone: `AcceptanceTests` and `TracedServer`, the one target beside HTTP that takes
Hummingbird, as it stands for a user's server.

What the server or an SDK needs is taken in this order:

1. What the language or the platform has built in: Foundation's Codable, the platform's zlib, and an SDK's HTTP
   client (URLSession on Apple platforms, where it is the mature one; HttpURLConnection on Android).
2. Else the package published by the format's or the language's own project: swift-argument-parser,
   swift-collections, swift-syntax, swift-log, kotlinx.serialization, zstd's own SwiftPM package, and outbound HTTP (the CLI's
   calls to the server, the test harness's) by AsyncHTTPClient, the Swift Server Workgroup's client
   on SwiftNIO, the same on Linux and macOS: on Linux URLSession is FoundationNetworking, a separate implementation
   over libcurl. Only the `Outbound` target imports it, as one target each imports Hummingbird and OneSQLite: a request
   (method, URL, headers, body) in, its status, headers and body out, `OutboundError` typed; the CLI and the harness call it.
3. Else the most established package built on the official base, its reason written beside it: Hummingbird 2 on
   SwiftNIO, since Swift has no official HTTP server library (SwiftNIO
   is the low-level base; apple/swift-http-api-proposal with swift-server/swift-http-server is an experimental
   proposal, seen 2026-12-10). The framework is so the dependency most likely to be replaced, and replacing it must
   touch one module: Hummingbird and its types are imported in vigil only by the outermost HTTP target, which owns the
   routes and turns a request into a call with the server's own values and a result into a response, as only Store
   imports OneSQLite. NIO's types stay in HTTP and Outbound: an import is internal unless it says `public`, so the compiler
   refuses one in a declaration Outbound exports.
4. A coder or decoder of a standard format (JSON, protobuf, zlib, zstd) is never written by hand, but for one: the
   Tombstone target reads protobuf's wire format itself, for the dozen fields of `tombstone.proto` it reads and the
   messages `keptTombstone` walks, since a package and its generated code for them would be most of the target.
5. The API between the SDKs and the server is the owner's OneRPC (github.com/at-least/one-rpc, at an exact tag, in
   checks/ alone): both sides' types and calls are generated from one schema, sdk/swift/Schema/v1 of the apps and
   sdk/swift/Schema/server-v1 of the servers, so neither side's code can drift from the other's, and what it generates
   is plain Codable and kotlinx.serialization, which rules 1 and 2 take.
6. SQLite is the owner's OneSQLite (github.com/at-least/one-sqlite, at an exact tag): SQLite's own interface is C, and OneSQLite holds
   by the compiler what this server asks of storage (no statement outside a transaction, no `await` while the writer is
   held, no value joined into a SQL literal as text; its one way round, `SQL(trusted:)`, the gate refuses), stops a read at its time limit, and carries SQLite itself, so the binary
   runs the one its tests ran, whatever the box's Debian holds.

1. **The readers kept.** Take the readers ported from the Go server. Remove Histogram, Counts, ReleaseStep and Verify
   (Verify and the setup gaps are written anew in stages 13 and 14, taking the judge's cases from the Go server where they still
   hold). Move internal/*/testdata to server/testdata/<package>/, repointing the record scripts, the Swift
   tests and the repository AGENTS.md's On macOS paths. Tests: the ported Retrace, SwiftDemangle, CxxDemangle and
   DebugInfo suites against the moved testdata.
2. **The demanglers bounded.** CxxDemangle and SwiftDemangle release a tree without a frame a level, refuse a name
   past a length bound, count depth and throw `tooDeep`, and run on the cooperative pool; CxxDemangle's 1 GiB-stack
   thread goes. Depends on 1. Tests: the recorded answers unchanged, and a too-deep and a too-long name for each.
3. **DebugInfo reads what it refuses.** Compressed debug sections (zlib, zstd): zlib inflated by the system's
   (a system-library target: macOS's SDK, Debian's zlib1g-dev, Swift's Static Linux SDK), zstd by facebook/zstd's own
   SwiftPM package at a pinned release, built from its C source on every platform; no decoder is written here, as no
   JSON coder is. The relocations of a relocatable file's debug sections are applied as Go's debug/elf does (listed in
   THIRD_PARTY_NOTICES.md), for the machines the NDK builds for. Depends on 1. Tests: a fixture built with `-gz=zlib`
   and `-gz=zstd` and an object file of each NDK ABI, each answering as llvm-symbolizer recorded.
4. **DebugInfo compared with the tools.** Real symbol files, not only the small fixtures: dSYMs of real apps, built
   and recorded on a Mac (no path naming an account), and Android .so files built with several NDK
   versions on Linux, with compressed and uncompressed debug sections. Every function, several addresses each (hundreds
   of thousands of addresses): llvm-symbolizer's answers for ELF and atos's for Mach-O are recorded, and DebugInfo's
   are compared with them one by one; the Go server's package, while it existed, answered the same addresses as a third
   opinion. Each disagreement is reduced to its smallest case, fixed, and kept as a fixture with its recorded answer;
   a difference that is the tool's own is recorded as such with its reason, as retrace's differs.txt holds R8's. The
   stage is done when the comparison is clean; the corpus stays outside the repository (its size, and app binaries),
   its counts and the tools' versions written in the commit, and the reduced cases live in server/testdata. Depends
   on 3. Tests: the reduced cases, each answering as its tool recorded.
5. **The readers in Swift's own shape.** SwiftDemangle, CxxDemangle, DebugInfo and Retrace are each restructured as
   Swift would write them from the start: enums with associated values and exhaustive switches for node kinds and DWARF
   forms instead of kind integers with optional payload fields (a demangler's node keeps one type, its kind an enum and
   its text, index or children one enum, since a substitution puts any node anywhere), value types, Optional for
   absence, typed throws, a parser as small composable functions over a byte cursor, names by the Swift API Design
   Guidelines (not the C++ or Go function names), and no state shared through a long-lived mutable object where a value
   passed and returned does. Every recorded answer (swift-demangle's, c++filt's and the Go tables', atos's,
   llvm-symbolizer's, R8's retrace cases) and stage 4's comparison stay unchanged, which is what holds the rewrite. A
   new upstream release is taken by rerunning the record scripts against the new tool and fixing what differs, not by
   diffing source. Depends on 4. Tests: the recorded answers and the comparison, unchanged; mutation checks rerun per
   module.
6. **The gate's checks.** A swift-syntax tool run by the gate (section 7: Dictionary types, the name `JSONEncoder`, clock
   reads, imports, a for-in over a directory enumerator), NeverForceUnwrap, and the manifest check of each target's
   dependencies (the decision and acceptance targets', OneSQLite in Store alone, Hummingbird in HTTP alone, NIO in HTTP and
   Outbound, AsyncHTTPClient in Outbound alone), written so they hold once those targets exist.
   Depends on 1. Tests: a planted case of each check is refused.
7. **The API.** sdk/swift/Schema/v1's OneRPC schema and checks/'s GenerateAPI (OneRPC at an exact tag, in that
   package alone), writing VigilWire's `API.generated.swift`, VigilWireServer's `API.server.generated.swift` and
   the Android SDK's `Api.generated.kt`; `Domain` (Timestamp, the ids, `FindingSubject`, `FindingState`, `Verdict`,
   `Refusal`, `Line`) in server/. Tests: `theGeneratedFilesAreWhatTheSchemaGenerates`; the stored JSON
   of a finding's subject and state.
8. **Storage.** OneSQLite, the schema of section 4, `Store` (the only target importing OneSQLite, `WriteTx` and `ReadTx`),
   `Blobs` (bodies under keys that no row names yet, dated keys, a symbol file's new key). Depends on 6, 7. Tests: Store tests on SQLite files of their own;
   the TEXT-column allow-list; the planted `await` inside `Store.write` fails to build;
   `aBatchsBodiesThatCannotAllBeWrittenLeaveNoFile`, `theSymbolFilesThatNoRowNamesAreDeletedAndNoOther`,
   `theSweepLeavesNoEmptyMonthOrYearThatIsOver`.
9. **Ingest and admin.** Hummingbird 2 in the HTTP target alone (held by the gate's import and manifest checks),
   `Outbound` (AsyncHTTPClient), the `Ingest` decision target (a batch's plan, the rate window), `Service` (the calls
   the surfaces make), the `vigil` executable (`init`, `serve`, `project`, `key`, `token`, `version`),
   the apps' batch route through OneRPC's `oneRPCAnswer` (auth, rate limit, body limit, gzip, one transaction a batch, sessions, release installs, live
   releases by `liveInstalls`, lines, reports waiting), `/health`, the tool table with MCP and the CLI, the tool-call count and
   `tool-calls`, and the first tool, `logs`. Also `VigilHarness` and `AcceptanceTests`. Depends on 8.
   Tests: `aBatchSentAgainIsStoredOnce` (its lines, read with `logs`), `aLineOfAnUnknownSeverityIsLeftOut`,
   `aBurstPastTheRateLimitIsAnswered429`, `anOldSDKsBatchIsAnswered400SoItsBuildDropsIt`,
   `aBatchPastTheBodyLimitIsRefused`, `aBatchIsStoredAtOnceWhileItsProjectsPartOfTheRoomIsFull`,
   `aThirdProjectsBatchIsStoredWhileTwoProjectsBodiesFillTheShare`, `aSteadyUploadOutlastsTheCallsThatFillTheRoom`,
   `wholeBodiesThatWaitForTheWriterGiveWayToNone`,
   `slowBodiesOfTheGreatestDeclaredLengthLeaveABatchItsRoom`, `bodiesOfTheOldFormatInAnyNumberLeaveTheOthersTheirRoom`,
   `aBodyThatIsCutOffIsANoticeAndNoFailure`, `aStopEndsThoughBodiesStall`, `aCallFindsAPlaceWhileSilentConnectionsHoldThemAll`,
   `aCallFindsAPlaceWhileAnswersAreNotTaken`, `aCallFindsAPlaceWhileConnectionsAskOften`, `aSlowCallerGetsItsWholeAnswerWhilePlacesAreFree`, `aCallerHasTheIdleTimeoutToTakeItsAnswerIn`,
   `theConnectionsAreLookedOverNoOftenerThanEveryRound`,
   `theMemoryOfAFloodOfBatchesIsItsShares`, `theWriterIsAskedOnceForAllTheCallsOfASecond`,
   `healthAnswers429WhileAsManyCallsAsMayWaitForTheWriter`,
   `strangersRefusalsAreALineASecond`, `cliMistakesAreAnsweredInTheirWords`, `aToolsCallThatIsRedirectedIsFollowedNowhere`,
   `aSettingServeCannotStartOnIsRefusedNamingItAndItsFix`, `aPathWrittenWrongIsRefusedAndNeverMadeAnEmptyDatabase`,
   `initNamesWhatStandsWhereTheDatabaseIsWanted`, `projectCreateNeedsAPublicURLAppsCanReach`,
   `whatVigilCreatesOnlyItsUserAndGroupRead`, `serveDeletesWhatAKilledUploadLeftAtItsStart`,
   `tokensAreShownOnce`, `everyRouteAnswersTheErrorShape`, `aMissingParameterIsRequiredOnEveryPath`,
   `mcpKeepsNumbersAsWritten`, `everyToolCallIsCounted`, `anMCPRequestThatDoesNotReadIsAnsweredWhereItWentWrong`,
   `aRefusedToolCallSaysWhyInTheJournalAndNeverTheTextSearchedFor`, `aVerbAndAnMCPRequestAtTheLimitAreReadAndOnePastItIsRefused`,
   `aRegistrationAtTheLimitIsTakenAndOnePastItIsToldWhatToSend`, `aPassThatDoesNotReturnIsNamedInTheJournal`, `aProjectsAndATokensNameAreLettersDigitsAndHyphens`,
   `aRefusalInTheJournalNamesItsProjectAndItsToken`,
   `healthAnswers503WhileTheWriterFailsThoughReadersAnswer`, `aDatabaseLeverThatIsNoAbsolutePathIsRefused`,
   `aFloodOfBatchesHasItsLinesUpToTheBoundAndOneThatSumsTheRest`, `eachKindOfLineThatACallHasWrittenHasTheBound`,
   `aVerdictHasItsLineWhileAFloodWaits`, `aStopSaysTheCallsThatNoLineHasSaid`,
   `aStopIsNoFailureInTheJournal`, `theTestLeversSetAreAWarningAtStart`, `aLogLevelThatIsNoLevelIsRefused`,
   `serveGoesOnWhenItsJournalsReaderIsGone`, `serveGoesOnWhenItsJournalCannotBeWritten`.
10. **Symbol files.** `POST /api/v1/symbols`, reading each kind's id, refusing a mapping without `pg_map_id` or with a broken line.
    Depends on 1, 9. Tests: `eachKindOfSymbolFileIsFoundByItsId`, `aMappingWithoutAMapIdIsRefused`,
    `aSymbolFileDeclaredPastTheLimitIsRefusedUnread`, `aSymbolFileSentInChunksIsRefusedWhereItPassesTheLimit`,
    `aUniversalFileStandsOnceAndGoesWithItsLastId`, `aStartDeletesTheFilesThatNoRowNames`,
    `aSymbolFileThatCannotBeDeletedIsToldOfAndTheRestAreDeleted`, `aSymbolFileThatIsGoneByThenCountsAsDeleted`,
    `aProjectsFilesAreDeletedBesideWhoDeletesTheSameFiles`,
    `anUploadReplacesAFileThatIsGone`, `theReplacedFilesThatStayAreToldOfAndTheUploadIsStored`,
    `aDeletionTakesTheSymbolFilesOnceNoRowNamesThem`, `theSymbolFilesThatADeletionLeavesAreDeletedAtTheNextStart`,
    `anUploadWhoseProjectIsDeletedAsItComesLeavesNoFile`, `anUploadIsStoredBesideOneThatStillComes`,
    `uploadsAreReadOneAtATimeInTheOrderTheyCameWhole`,
    `eachUploadThatFindsNoPlaceHasItsOwnLineUpToTheBound`,
    `anUploadPastTheMostIsToldToComeAgainAndThoseWhoseCallersGoLeaveTheirPlaces`,
    `aStopEndsTheWaitsOfTheUploadsAndStoresTheOneThatIsRead`,
    `anUploadIsOnTheDiskAndNotInMemoryWhileItComes`, `uploadsSentAtOnceTakeTheMemoryOfOne`,
    `aDeletedProjectTakesItsFilesAndItsKeys`.
11. **Reports read and symbolicated.** `Tombstone` (its own reader of protobuf's wire format for the dozen fields
    of `tombstone.proto` it reads, at one AOSP tag: a package and its generated code for them would be most of the
    target), `Reports` (an exit record's crash, hang or kill; the ANR dump's main thread;
    a MetricKit diagnostic's crashed thread), `Symbolicate` (pure, given the symbol files' bytes), the worker, which
    logs how many frames had a symbol file and still got no name (so a reader's gap shows in production) and names
    the files that were there and could not be read, with why (`unreadable_files`), and those with names past what is
    read of one, by length, nesting, what they print or their own budget (`refused_names`): the first `maxListedFiles` of each
    kind, and how many more there are; and the `report` tool. Depends on 2, 3, 10. Tests: recorded tombstones, ANR dumps and the iPhone payload; a tombstone
    holding a group; `aReportLeftWaitingByAStopIsSymbolicatedAtStart`, `aLateSymbolFileLeavesStoredReportsAlone`,
    `aReportIsItsBodyBesideItsFrames`, `aReportWaitsWhileTheDatabaseFailsAndIsReadOnceItAnswers`.
12. **Grouping and counts.** `Grouping`, `Keep`, the counts and debug ids in the worker's transaction, crashed sessions,
    and the `groups` tool. Depends on 11. Tests: `aLaunchIsOneSessionWhateverItsBatches`,
    `aBatchSentAgainCountsItsSessionOnce`, `aLaunchOfAnotherEnvironmentThanProductionCountsNothingAndKeepsNoBody`,
    `anANRIsAHangGroupedByItsMainThread`,
    `aVisibleKillIsACrashedSessionAndNoGroup`, `reportsPastTheKeptOnesAreStillCounted`,
    `anExitRecordWithAJavaStackIsACrashGroupedByIt`, `aQuestionSaysNoDataAndRefusesWhatIsNotKept`,
    `answersAndRowIdsAreTheSameInTwoProcesses`, `aJavaCrashBeforeItsMappingArrivesIsNoGroupOfItsOwn`,
    `aCrashWithNoFrameOfTheAppsOwnIsGroupedAndItsDeployCanPass`,
    `aSymbolFileUnderTheIdOfABinaryTheAppDoesNotShipRenamesNoFrame`,
    `aDiagnosticALaterBuildSendsIsGroupedByItsOwnBuildsBinaries` and
    `unsymbolicatedCrashesKeepTheirFirstThreeBodiesInARelease`; with the server's status lines (19),
    `anErrorNoSymbolFileNamesIsAStatusLineForAWeek`; with the verdicts and the admin commands
    (13-15), `aDeclaredSymbollessBinarysCrashIsAGroupAndItsDeployVerifiesAFix`,
    `aCrashInADeclaredSymbollessBinaryIsAnUntrackedFinding`,
    `aMissingSymbolFilesGapSaysBothWaysOutAndADeclaredBinaryIsNoGap`,
    `aBinaryIsDeclaredListedAndUndeclaredByTheAdminAlone`, and the units
    `aCrashInADeclaredSymbollessBinaryIsGroupedByItsNameAndOffsets`,
    `aDeclaredBinaryBesideOneThatLacksItsFileStillMakesNoGroup`, `aLackedFileIsMissingTillItIsUploadedOrItsBinaryDeclared`,
    `aGapOfABinaryThatCanBeDeclaredSaysBothWaysOut`.
13. **Deploys and verification.** The registration route and commit ranges, `Verify` written to section 6.4, the
    verification pass, findings opened by verdicts. Depends on 12. Tests:
    `aRegisteredReleaseIsDeployedByThreeProductionInstalls`, `madeUpSettingsCallsMakeNoDeploy`,
    `aRegisteredReleaseIsADeployAtTheInstallItLackedAndNotBefore`,
    `aReleaseRegisteredAfterItsInstallsRanItIsADeployFromThenOn`,
    `theDeployBeforeARealOneIsNeverAReleaseThatWasNotRegistered`,
    `aReleaseThatShipsAfterADeployMetLaterIsStillNamedUnregistered`, `theFirstDeployIsABaseline`, `aNewCrashInTheReleaseIsNewError`,
    `aCrashFromATestFlightTesterOpensAFinding`,
    `aRisingGroupIsErrorRate`, `aDoubledCrashRateIsCrashRate`, `aServersClockStandsStillUntilTheTestMovesIt`, `aReleasesFirstLaunchesCountInItsWindowThoughTheMachinesMinuteEndsBetweenThem`,
    `aHaltedRolloutEndsInconclusive`,
    `anAppsReleaseThatRanUnregisteredIsADeployFromItsRegistrationOn`, `aLateRegistrationFillsTheRange`, `noDataIsNeverAPass`, `aReturnInAnOlderDeployStillWatchingOpensNothing`,
    `anOldBuildWithoutTheFixOpensNoReturn`, `aGroupCrashingInTwoLiveReleasesHasOneFinding`,
    `aRisingGroupWithAnUntrackedFindingHasOneFinding`, `aDeployWithAnUnsymbolicatedCrashInItsWindowCannotPass`,
    `aVerdictInconclusiveForTooFewSessionsStillNamesItsUnsymbolicatedErrors`,
    `anUnsymbolicatedCrashBesideANamedNewErrorStillOpensItsFinding`,
    `aCrashRateRiseOfUnsymbolicatedCrashesIsStillCrashRate`.
14. **Findings and setup.** `Findings` (`next`, dismissal outcomes, fix matching), `Setup` (gaps from facts), the
    work verbs and the setup item. Depends on 13. Tests: `theWorkListIsWhatAnAgentCanStart`,
    `aFixIsVerifiedOnlyByADeployThatHoldsIt`, `aRecurrenceInTheFixsWindowReopensIt`,
    `aVerifiedErrorThatComesBackIsErrorReturned`, `aDismissedRateReopensOnlyAboveItsRate`,
    `aDismissedUntrackedGroupReopensWhenItsRateRises`, `anInstallIsKeptAsADigestThatNamesNoInstall`,
    `aFixOfADeployedCommitIsRefused`, `aMissingSymbolFileIsAGapFromTheFirstBatch`, `theSetupItemRefusesEveryVerb`,
    `aVerbsTextPastItsLimitIsRefusedInWordsByTheCLIAndMCP`,
    `aSymbolFileArrivingLateSplitsNoGroupAndItsWindowVerifiesNoFix`,
    `aNewErrorWhoseFileArrivedLateSaysItMayBeOlderThanItsRelease`,
    `aFixWaitsForALaterDeployWhenItsWindowHoldsAnUnsymbolicatedCrash`.
15. **The daily run.** Untracked, the stale fix, the sweep, the watchdog. Depends on 14. Tests:
    `eachPageOfTheSweepTakesWholeBatches`, `aSweepEndedMidwayIsEndedByTheNextPass`,
    `aBatchIsStoredBetweenTwoPagesOfTheSweep`, `rowsOfAClockSetBackGoByTheirOwnTime`,
    `theDailyPassReadsOfAHundredThousandGroupsThoseItOpensAlone`,
    `theDailyPassOpensAMixedWeekThreeAtATimeByKindThenByEvents`,
    `aGroupNoFindingNamedOpensOneOnTheDailyPass`, `untrackedKeepsThreeOpenPerProject`,
    `aBaselinesGroupsOpenUntrackedFindingsWithoutWaitingForItsVerdict`,
    `aLookOverThousandsOfNewErrorsOpensAFewAndWritesLittle`, `aRuleOpensTheMostCountedWhileItHasRoom`,
    `aCrashIsOpenedThoughLoggedErrorsFilledTheirPlacesALookBefore`,
    `aLookReadsTheMostMetNewGroupsOfAKindAndTheOlderThatMayHaveRisen`,
    `aDeployMadeBetweenALooksReadAndItsWriteEndsTheWindowItJudges`,
    `aProblemIsHeldBackOnlyByADeployYetToJudgeIt`,
    `onePassLooksAtTheLongestDueDeploysAndTheNextPassAtTheRest`,
    `anUntrackedGroupWaitsWhileANonBaselineDeployWatchesIt`, `aStaleFixSaysWhichDeploysHeldItAndWhyNoneSettledIt`,
    `theSweepDeletesAReportPastRetention`, `theSweepKeepsWhatAVerificationReads`,
    `whatADailyPassDidIsJournaledThoughItStopsAfterIt`, `aVerdictIsJournaledThoughALaterLookEndsThePass`,
    `workThatRunsLongIsSaidOnceWhileItRunsAndQuickWorkNever`.
16. **The agents' surface.** The `Brief` value and its Markdown (one golden file per rule, bounded, fenced client
    text), and the work list's cursor. Depends on 15. Tests: `clientTextCannotWriteTheBrief`, `noSurfaceShowsACharacterItWouldActOn`,
        `aBriefIsTheSameBytesInTwoProcesses`, `aBriefFitsItsBound`, `theWorkListPagesByItsCursor`,
    `theSetupBriefNamesTheKeptReportsThatLackedEachFile`, `theStatusShowsADeployWhateverItsAge`,
    `aGroupsReportsPageByHowManyWereRead`, `aQuestionPastItsTimeLimitIsAnsweredQueryTimeout`.
17. **The Android SDK** (Linux). The generated `Api.generated.kt` (kotlinx-serialization-json and the serialization
    compiler plugin, the SDK's one dependency; no org.json, no JSON text assembled by hand) and its client over
    HttpURLConnection, `launchStart`, the planted version and build; e2e/android/release.sh registers with `version=`
    and `build=`, read from the APK; the e2e driver is AndroidEndToEndTests'. Depends on 7, 16. Tests: `theLargestRecordsAreABatchUnderTheLimit`, `aJavaStackJoinsTheExitRecordOfItsPid`; the emulator test of section 8,
    `anAndroidAppsRunsAndCrashesAreStoredWithTheirFramesAndLines`.
18. **The Swift SDK** (macOS). The SDK compiles `VigilWire` and calls its generated client, `launchStart` and
    plain JSON; the iOS e2e app (e2e/ios) and its release step are made. Depends on 7, 16. Tests: `swift test` in
    sdk/swift, the real sender to a harness server, the iOS e2e of section 8.
19. **The server's status lines and no page.** What no finding holds, decided by `standingStatus` from values, and no
    page. Depends on 15. Tests: `aProjectThatNeverSentAndOneWithNoDeployAreStatusLines`,
    `theStatusNamesTheReleasesThatRunUnregisteredUntilALaterOneIsADeploy`, `noPageIsServed`,
    `aHeadIsAnsweredAsItsGetWithoutTheBody`, `reportsNobodyReadAreStatusLines`,
    `reportsWaitingLessThanTenMinutesAreNoBacklog`, `aSignalIsStaleFromADayOld`,
    `oneUnsymbolicatedErrorOfTheWeekIsAStatusLine`,
    `theStatusLinesStandInOneOrderTheServersFirstThenEachProjects`.
20. **The repository's tests in Swift.** What the root Go tests held is checks/'s repository checks
    (section 8): no text marks whose decision a sentence is, a symbol file has one name, texts
    point at what exists (paths, the root's documents, and the tests this section names), every ported Swift file is
    in the notices, the SDKs' dependencies are the allowed list and one surface, no fixture names an account, no
    build file names Sentry; that symbolication runs in process is hazard 5's (a decision target's imports, its
    dependencies, and no program run or network call in its sources), and the server's packages are this section's
    list, held by the manifest check. Depends on 1-19. Tests: a planted case of each, among
    them `aMarkOfWhoseDecisionASentenceIsIsRefused`, `theOtherNameOfASymbolFileIsRefused`,
    `aDanglingPathDocumentAndTestAreRefused`, `aPortedSwiftFileTheNoticesDoNotNameIsRefused`,
    `theAndroidSDKTakesKotlinsSerializationAlone`, `theSwiftSDKTakesNoPackage`, `aNameOneSDKAloneOffersIsRefused`,
    `aFixtureThatNamesAnAccountIsRefused`, `aBuildFileThatNamesSentryIsRefused`, `aDecisionTargetRunsNoProgram`,
    `aDecisionTargetCallsNoService`, `theServerTakesOnlyThePackagesItsBuildOrderLists`; and the repository as it
    is passes each when the gate runs.
21. **Logged errors.** An error the app logs is a report with its site, grouped and judged as a crash is (5.1, 6.2),
    before the API is frozen, as a field added after it is refused. `Report.loggedError` in the schema; ingest's
    `loggedError` reports; a group's `outcome`; the Swift SDK's `log` with `#fileID`, `#function` and `#line`, the
    Kotlin SDK's with the caller's stack past its own; each sends a site once a launch. Depends on 17, 18, 20. Tests:
    `anErrorTheAppLogsIsAGroupAndOpensNewError`, `aLoggedErrorsSampleShowsItsInstallsLinesBeforeItWasLogged`,
    `aCrashRateBriefListsCrashesAlone`,
    `theDailyPassOpensAMixedWeekThreeAtATimeByKindThenByEvents`, `aLoggedErrorIsGroupedByItsSiteAloneAndEndsNoSession`,
    `aLoggedErrorsJVMSiteIsGroupedByItsRetracedFramesAndLacksItsMapping`, `aLoggedErrorsSiteIsPastTheKotlinSDKsFrames`,
    `aLoggedErrorIsAReportOfTheLaunchsReleaseWithItsSite`, `aLoggedErrorUnderItsLaunchsThresholdOrWithNoFrameIsRefused`,
    `aLoggedErrorIsOneExceptionOfItsSeverityWhoseFramesAreItsSite`, `aSiteLoggedManyTimesInOneLaunchIsOneEvent` (both
    SDKs), `anErrorsSiteIsTheCallersStackPastTheSDK`; the two end-to-end tests of section 8.
22. **The person's parts removed.** The `attention` tool, `escalate`, `waiting` and `AgentWait`, the dismissed list,
    `PersonReason` and the findings' `escalation` column go, with the tests that held them, and those of a stale fix
    asked of a person become its status line's; `standingNotices` becomes
    `standingStatus`, whose lines, with `unsettledFix` and the setup gaps, answer a first `status` tool (the server's own
    status; each service's comparison comes with stage 26), which the first line of `findings` names. README.md, DESIGN.md and
    RUNBOOK.md lose the daily agent run. Depends on 21. Tests: `findingsNameTheStatusAndRepeatNoneOfIt`,
    `theStatusToolAnswersTheServersStatusToAnAgentToken`, `aFixNoDeploySettledIsAStatusLineSayingWhy`,
    `noToolAsksForAPerson`.
23. **The apps' new wire.** The schema anew: `SendRecords` and `GetSettings`, the launch's `sampled`, `rate` and
    `threshold`, `platform` `ios` and `android`, `records` (lines with their attributes, trace and span; operations;
    reports; a problem's context by `contextOf`), the settings in every answer, a settings call counting its install
    toward the deploy rule; the
    `services` table and `service set|list`; ingest keys of kind `app` and `server`, each taken for its own platforms; ingest's weights and `Sampled` beside `Estimated` in every count sampling makes an estimate of; lines
    as rows, the line bodies gone. The apps' SDKs, of which the Swift one alone still does so (5.1): sampling by install, the settings kept and asked for, the device's
    ring of lines sent with a problem, `Vigil.operation` with its `traceparent`, its `tracestate`'s
    `vigil=s:<service>;r:<rate>` and `end`, a site's logged error
    and an operation's problem (a failure or a run past its budget) sent once a launch a name with its count; operations as rows; a problem's context lines
    deleted with its body; and ingest's refusal of a rate its service has not held in the last `rateHeldFor`. Depends on 22. Tests:
    `aSampledInstallSendsItsLaunchLinesAndOperations`, `anInstallNotSampledSendsItsProblemsWithTheirContextAlone`,
    `anOperationsProblemOutsideTheSampleIsSentOnceALaunchWithItsCount`, `aRateIsWrittenInPlainDigitsInTheTracestate`,
    `anOperationWithNoSettingsCarriesNoRate`,
    `anInstallWithNoSettingsYetSendsItsProblemsAlone`, `theSettingsReachAnInstallInEveryAnswer`,
    `aSessionCountsByItsInstallsRate`, `aContextLineCountsNothing`, `anOperationsLinesAreInItsTrace`,
    `anOperationNotEndedIsAFailureAtTheNextStart`, `aBatchWhoseRateIsNoFractionIsRefused`,
    `theTwoSDKsSampleTheSameInstalls`, `aServiceIsMadeByItsFirstRecordAndSetByTheAdminAlone`,
    `anAppsBatchWithAServerKeyIsRefused`, `aServicesDeploysAreItsOwn`, `aServicesWindowsAndFixesAreItsOwn`,
    `aServicesKindIsToldByItsName`, `theCrashRateReadsTheSessionsAndCrashesSampled`,
    `anErrorRateReadsTheEstimatedSessions`, `aReleaseWaitsForSessionsSampled`, `aFixIsJudgedByItsRulesPopulation`,
    `sessionsAreCountedByTheMinuteSampledAndByWeight`, `anExposureIsStoredAsThisJSON`,
    `anExpectationRescaledByAWholeRatioStaysWhole`, `aCrashExpectationOverAWholeRatioStaysWhole`,
    `everyRateReplacedInTheLastTwoDaysIsStillTaken`, `aSampledBatchAtARateItsServiceNeverHeldIsRefused`,
    `aSettingsCallAnswersTheSettingsAndCountsItsInstall`, `aSettingsCallNamesItsInstallAndRelease`,
    `aProblemsContextIsKeptWithItsBodyAlone`, `aContextIsAProblemOfTheBatchSentByALaunchOutsideTheSample`,
    `aTraceOrSpanIDOfTheWrongShapeIsRefused`, `anOperationIsPlannedAsItEnded`, `anOperationsWeightIsSetByWhatItIs`;
    the two end-to-end tests of section 8, each also sending an operation.
24. **Operations judged.** `operation_minutes` and `durationBuckets`, `fell`, the rules `failure_rate`, `duration` and
    `volume`, the operation subject, `untracked` operations, and a rate-like subject's fix verified under a fifth of its
    opened rate. Depends on 23. Tests: `aRisenFailureRateOpensFailureRate`, `aSlowerP95OpensDuration`,
    `anOperationReachedLessOpensVolume`, `aRateFindingIsVerifiedUnderAFifthOfItsOpenedRate`,
    `aRiseIsVerifiedBackAtItsRateBefore`, `aRateThatDidNotFallIsARecurrence`, `aCrashGroupsAnyEventIsARecurrence`,
    `anOperationThatFailsAndNoFindingNamesIsUntracked`, `aLowerRateDecidesLaterAndOpensNothingFalse` (with failures from installs not sampled, and a rate changed between
    the windows), `aProblemFromOutsideTheSampleCountsInNoRate`, `operationNamesPastTheCapAreCountedAsOther`,
    `aPercentileIsReadFromTheHistogram`.
25. **The servers' SDK.** `VigilServer` in sdk/swift-server, which takes
    `serverSDKPackages` alone (the gate's dependency check holding it to that list, and its gate part on Linux and on macOS) and which a
    server takes by this repository's git URL with the trait `Server`, an app pinning none of those packages: its `LogHandler`, `Tracer` and `Instrument`, the held trace, sampling at the local root
    by a followed `vigil=` entry, a request of the trace that runs there or a number drawn, the per-minute cap on problem traces and its count records, the
    bounded in-memory queue and ring, and sends that make no record of their own. The servers' API (5.4). Ingest of
    server batches, whose key's kind the path tells before the body is read: services of kind `server`, their instances'
    hosts, a release a deploy at its first production record or settings call, the registration's `service=`, root
    operations as exposure, `serverWindow`, the keep rule for a problem operation's body, counted over its name's
    problems (6.3), a server's logged errors, whose reports have no launch (`reports.launch_id` takes null) and which
    ingest groups as it stores them; the words of a server's exposure, root operations and not sessions, wherever a
    verdict is shown (the brief, the `verdict` journal line), and, where its window held
    no whole day its release served, that no volume was judged; in a brief the origins a rate or a volume was judged by,
    each by its service's name with its runs before and after. An end-to-end test on Linux: a harness server, a
    Hummingbird server with the SDK, and a request made inside an app SDK's operation (the Kotlin SDK's, on the JVM),
    read back as one trace. Depends on 24. Tests: `aBudgetAndAThresholdMakeAProblem`, `aServersLineSentWithItsSiteIsALoggedErrorThere`,
    `aSpanIsAnOperationAndARootIsExposure`, `aServersReleaseIsADeployAtItsFirstRecord`,
    `aServersLoggedErrorIsGroupedAsItIsStored`, `aServersVerdictIsSaidInRootOperations`,
    `aServerBatchWithoutAVersionIsRefused`, `aServerBatchWithAnAppsKeyIsRefused`,
    `aSpanAnAppsOperationMadeIsStillAServersRoot`, `aServersVolumeIsJudgedOnAWholeWindowAlone`,
    `aTraceSampledOnOneServerIsSampledOnEvery`, `aProblemsTraceIsSentWholeWhateverTheRate`,
    `aCallersTraceIDDecidesNothing`, `aServerFollowsTheEntryOfTheServerBeforeItInTheSampleAndOutOfIt`,
    `requestsOfOneTraceAtTheSameTimeAreSampledAlike`, `anAppsFailedRequestAndTheServersLinesAreOneTrace`,
    `aServerDeployDecidesAtTheEndOfItsWindow`, `aServerSendsAFewProblemTracesAMinuteAndCountsTheRest`,
    `theOperationsPastAMinutesBoundAreCountedAsOne`, `theOperationsPastAMinutesBoundAreOneOfEachOrigin`,
    `aServersCountOfItsOtherOperationsIsNoOperations`,
    `aSampledTraceIsSentWholePastTheProblemCap`, `aCarriedRateNoAppHasIsDecidedByTheServer`,
    `aFlagWithoutVigilsEntryIsDecidedByTheServer`, `aServersOperationsAreJudgedByOriginAndSummed`,
    `aServersVolumeIsJudgedOnADayItsReleaseServed`, `aServersFixesAreVerifiedByTheNextWholeDay`,
    `theServerQueueDropsItsOldestPastItsBound`, `theSDKsOwnSendsMakeNoSpanOrLine`,
    `aRequestIsSentWithoutItsQueryAndItsCallersAddress`, `aCallIsSentWithoutItsQuery`,
    `nothingStoredHoldsARequestsQueryOrItsCallersAddress`, `aHeaderThatSignsAUserInIsNotSent`,
    `aRequestsLoggedHeadersAreSentWithoutThoseThatSignAUserIn`,
    `aRequestsLoggedHeadersThatAreNoDictionaryAreNotSent`, `nothingStoredHoldsAHeaderThatSignsAUserIn`,
    `aRequestIsNamedByItsMethodAndItsRoute`, `aRequestsOperationIsStoredUnderItsMethodAndItsRoute`,
    `anAppThatTakesThisRepositoryPinsItAlone`, `aServerThatForgotTheTraitIsToldTheLineToWrite`.
26. **The agents' surface compacted.** Every answer as lines under a fields line; `status` whole (each service's
    newest deploy against the time before it); `findings` as lines; the brief at its bound with its Subject and
    Next; the five queries, `logs` with its filters, `operations` and `trace` new; no other tool reads (what every
    deploy and every release's exposure were, `status` says of the newest and RUNBOOK.md's queries of the rest); a call's
    answer bytes counted. The end-to-end tests that read a trace back read it by the `trace` tool. Depends on 25.
    Tests: `anAnswerIsOneLineARecordUnderItsFieldsLine`, `clientTextInALineEndsNoFieldAndBeginsNoLine`,
    `theStatusFitsItsBound`, `aBriefFitsItsBound`, `aBriefsNextCallsReadItsFindingFurther`,
    `aServersSampleShowsItsTracesLinesAndNoOthers`, `anUntrackedFindingsBriefNamesTheDeployThatFoundItSince`,
    `aClientsTextBeginsNoLineAndEndsNoFieldOfAFencesList`, `logsReadsTheLinesOfAClockLongBehind`,
    `logsNeedsAServiceAndAWindowOfADayAtMost`,
    `logsFiltersByAnAttributesValue`, `aTraceIsItsOperationsAsATreeAcrossServices`,
    `theReadsThatTheServiceAloneAsksReadNoWholeTable`, `aClientsTextEndsNoFieldOfAnyQuerysAnswer`,
    `eachOperationIsInItsTreeOnceWhateverParentsAClientNamed`, `anArgumentGivenTwiceIsRefused`,
    `everyToolCallCountsItsAnswersBytes`, `noAnswerBringsBackAnArgumentWholeOrBare`,
    `noSurfaceShowsACharacterItWouldActOn`, `howAnAnswerIsReadIsSaidOverMCPAndByTheCLIsHelp`,
    `aToolsDescriptionIsTwoSentencesAtMost`, `aWindowOfCountsLeftOutEndsAtTheLastWholeMinute`,
    `aPageAfterTheLastFindingSaysThatNoneFollowsIt`, `aDebugLaunchsRowsAreMarkedInLogsAndTrace`.
27. **The switch.** The first production server of this code, in place of the Go server. Depends on 1-26. The Go
    server runs on the box under this project's former name, crashcart (its unit, its user, /var/lib/crashcart and
    its domain): vigil's names differ, so the switch stops and disables the Go server's unit and moves none of its
    files, and going back is starting it again; vigil takes over its domain and port, as the two never run at once.
    - Before it: no scheduled job tells the Go server by a check-in any more, so nothing goes silent at the switch. What
      tells instead is in force: the developer's own daily check of the backups, made from another machine than the one
      they are taken on, and a third machine's, the same day, that this check itself ran, both seen to tell, each by its
      own message; and servers in which a loop that failed ends the server, so that systemd starts it again and its failure
      unit tells.
    - The server starts on an empty database, by RUNBOOK.md's steps, on the developer's word to deploy; the two never
      run side by side. CI and agents take new keys and tokens, apps send only `SendRecords` from their next build,
      their release steps send `service=`, `version=` and `build=`, and the project's servers take `VigilServer`
      and register each deploy.
    - Before the first app build that sends `SendRecords` goes to review, the API is frozen, since that build stays
      installed for years: `GenerateAPI release` is a step that tagging the SDK runs, and the API.released.txt it writes
      into each folder of sdk/swift/Schema is committed; and `aBatchOfTheKeysInstalledAppsSendIsStillTaken` goes, as
      `generate` then refuses every field added to a released method, a `T?` too. From then on a new kind of record is a
      case more of its enum, its server deployed before the SDK that sends it (an older server answers the case 400, and
      the SDK deletes the batch), and any other change is a method of another name or a `v2` beside `v1`. Until then the
      schema changes freely, as no installed app sends it.
    - Tests: `theRunbooksQueriesRunOnADatabaseTheServerMade` (every `sql` block of RUNBOOK.md, run with the sqlite3
      CLI on a database made through the entry points; it fails where the CLI is not installed), and on Linux
      RunbookCommandsTests, which gives the commands of its sections from "A stop" to "Backup" as they stand there.
    - A week after it: Android's launches are compared per release against the exit records of its
      installs, which every process death leaves. Their difference should be the processes still alive or not
      yet reported; a larger one is told to the developer before an Android crash_rate finding is acted on.
28. **Thirty days after the switch.** Depends on 27. `tool-calls` is read; a tool no agent called is removed, its
    answer moved into the brief where a brief needs it, and the answers with the most bytes are cut first.
