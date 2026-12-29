# vigil server: the specification

For agents. This is the design the server in server/ is built from. Once a part is built, its code is the spec
for what code can say (a constant's value, a route, a column); this file keeps what code cannot: what vigil is
for, what the outside fixes, the concepts and their names, why each rule and threshold is what it is, and what makes
each known mistake impossible. Section 10 says which stages are built: where this file and the code of a built stage
disagree, one of them is a bug, and the change that settles it corrects both; what a stage not built yet changes is
this file's until that stage is built. "The Go server" in it is the first vigil, which this one replaces; its code
is not in this repository.

NEXT.md, at the root, holds what is decided and not built yet, first of all the words by which an agent reads a problem
and mends one. MCP, which this file describes, goes by it, and nothing new is built on it.

## 1. What vigil is for

vigil tells a coding agent what a project's apps and servers did in production, so that it can find what broke
and fix it. Its reader is an agent alone: the owner opens a
Claude Code session and its agent pulls from vigil through one tool table (MCP or the CLI). vigil pushes
nothing, runs no agent, serves no page and tells no person anything by itself.

A project is one codebase: its iOS and Android apps and its servers are its **services**, and every instance of each
(an install of an app, a process of a server, however many machines a cluster runs) reports to the one vigil.
Apps send through vigil's own SDKs: their platform's crash, hang and exit reports, an error they log with where it was
logged, the log lines before a problem, and **operations**, a named piece of work (a purchase, a sign-in, a sync) with
its outcome and duration. Servers send through the servers' SDK, by an API of their own (5.4): each request, with how it
ended, each piece of work that a span is made of, and each error they log with the lines before it. An app's request
carries a W3C `traceparent`, so a failure the app saw and the server's errors of that request are one trace.

The SDKs send every operation, request and error, and all of it is counted whole (6.7); a line goes only with a problem
that it led to, or with what a person writes to support. One SQLite file on one machine holds a cluster's traffic: what is
written has a bound for each day (6.7), and what is kept grows with problems and days.

CI and a server's deploy step register each release with its commits, and an app's release step uploads its symbol
files. An agent reads three answers: `status`, with what keeps vigil from telling all that happened and each service's newest
release; `groups`, a service's crashes, hangs and logged errors by their cause; and `report`, one of them whole. Which of them is
new, rose or is mended vigil's rules know (6.8), and none of the three says so yet: NEXT.md has the words that will.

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
| registration | CI's or a deploy step's record of a release's commits |
| instance | one running copy of a service: an app's **install** (one copy on one device, a random UUID the SDK keeps; never an account) or a server's process (a random UUID its SDK makes at the process's start) |
| session | one start of an app's instance: a launch with the SDK started in it; a server has none |
| line | one log line that an instance wrote: time, severity and message, and an app's with its attributes; it stands with the report or the run that it came before |
| operation | one named piece of work with how it ended (`ok`, `refused` or `failed`, with a word), its duration and the trace it is of: an app's `Vigil.operation`, or a request or a piece of work of a server (5.4) |
| run | an operation as vigil stores and counts it: a row for some days, and by the hour a count of its **end**, which is its name, its part, its outcome and its word (6.7) |
| trace | the runs and errors of one trace id, across an app and the servers its requests reached |
| report | one platform report (an Android exit record or a MetricKit diagnostic, stored as the platform wrote it), or a logged error |
| logged error | a log call at `error` or above, sent as a record of its own with its **site**, where it was logged: Swift's `#fileID`, `#function` and `#line`, the JVM's stack past the SDK, or a server's logger call's `file`, `function` and `line`; its **event** is an app's launch that logged it (sent once a launch, with its count) or a server's one occurrence (5.4) |
| error | a report that is a crash, a hang or a logged error; a kill is a report, not an error, and a crashed session when the user could see the process (6.2); a logged error crashes no session |
| problem | what a day still stores once most of its room is used: an error, a kill, a kept line, and a run that is not `ok` (6.7) |
| group | the errors with one fingerprint in a service |
| unsymbolicated error | an error read while a symbol file its deciding frames need was missing or unreadable, or on a day that reads none, or one whose group would be one more than a day makes (6.7): it joins no group (6.2) |
| symbol-less binary | a binary of the app's own that a person declared, by its file name in a project, to have no symbol file and never get one (a vendor's library); its frames are read as a platform's are (6.2) |
| symbol file | what a release step uploads so frames resolve: an R8 mapping, a dSYM's DWARF file, an unstripped ELF library; found by the debug id inside it |
| credential | an ingest key (a project's: of kind `app`, which every app binary holds, or `server`, which only its servers' environments hold; `SendBatch` takes the first, `SendServerBatch` the second) or an API token (scope `ci` or `agent`) |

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
bodies are written too and an upload before its file is (`Store.lookForItsFiles`); nothing asks by a timer. What was written over in
its place or cut has the same files: it is found once a call has met it (`SQLiteDatabase.damageMet`), and not before: by that
call itself, or, where its body caught the error or nobody waited for it any more, by the next call and at the latest by the close. What such a body wrote
is rolled back. An error alone decides nothing, as SQLite says damage of a temporary file of its own too. A full disk, a lock that another holds, a read past its time or a caller that goes is no loss, and serve goes on.

A lost database is an error, and vigil ends: what it could still save is worth less than what saving it needs, and the last backup
goes back (RUNBOOK.md, "A log without its database"). The first loss found is the Store's alone (`lost`) and stands until the process
ends, whatever comes back to the path. From then on:

- serve writes `database: lost`, its one line of the loss, and ends with `noDatabaseExitStatus`, after which systemd starts no other
  (`endServe` in server/Sources/vigil/LostDatabase.swift). Until then the calls under way have `answersAfterALoss` for their 503,
  with what was found and what is done, for which an SDK keeps its batch. What takes longer is cut: a body that is still sent, a
  report that is being read, the sweep. A loss that a stop finds, by its last write or its close, ends in the same line and status.
- One file is made, `<DATABASE_PATH>-lost`, beside the database's own file (`LostDatabaseMark`), by the real path that this had
  before the open, each link on the way followed as SQLite follows it (`placesOnTheWay`): a link that is changed or taken away since
  leads neither the mark to another database nor the lost one to a start without it. systemd's word of the loss is gone once the
  machine starts again, and what the loss left may open as if nothing was lost. While anything is at that path serve, every command
  that opens the database, and `init` end with `noDatabaseExitStatus` before they look at, open, make or delete anything else, and a
  person alone takes it away, by RUNBOOK.md's step, or, where a folder stands there, by the refusal's own, which moves it. It is
  made by serve and by each admin command that saw a loss, with the database open or as it opened it; not where an open only may
  have met one (`StoreError.NextOpen.isNotKnown`), as that open beside a serve that is well would keep the next start from a sound
  database, nor where a path has no database, an empty one or a log alone, where each start is refused anyway and a path written
  wrong would leave such files about. The first is never written over, no folder is made for it, and it is flushed. serve writes it
  on a thread of its own and the journal's line on the one that found the loss, so that neither waits for the other, and ends
  `answersAfterALoss` after the loss whether or not they are done; a command waits for the file as long. Where it cannot be written,
  vigil says so (`LossNotRemembered`: serve, once it runs, by a line of its journal, for a disk that hangs after `marksALossWithin`;
  a start and a command by their error) and ends by the same status.
- Nothing is written to the database or its other paths, and nothing is deleted there or in `BLOB_DIR`: a read or a write
  that is asked for once the loss is known is refused before it comes to the database, so it waits for no lock that another
  connection holds; a write that stood in line for the writer by then still begins its transaction, waits there for another connection's
  lock where one is held (at the most `busyTimeout`, and serve ends within `answersAfterALoss` all the same), and is rolled back before its
  body runs (`Store.writeAtAStop`); a call under way that
  fails by whatever cause throws the loss in the place of its own error; `Store.close` is refused, as a close would write the log into a file that was emptied and delete the
  log at the path, which may be another's; and no body and no symbol file goes, as the last backup's rows may name it: the
  sweep asks for a loss right before each file that it deletes, also in the midst of a day (`Service.deleteDaysOfBodies`), so that
  one alone can go whose deletion begins in the microseconds in which the loss is found. A batch or an
  upload whose look came before the loss may still write its file, which no row names: it goes as what a kill leaves does.
- An admin command that meets a loss, by a call or as it closes, leaves the same file and ends with an error of the same words and
  the same status.

Every close tells whether it closed: a command that ends with a database it could not close ends with an error, which names what had
ended it before where something had. A loss that was seen and had ended it is said once, as the close is refused for it too.

SQLite is enough because what is written is bounded, whatever comes, as an app's key is in every copy of the app: a
project's apps store `rowsPerSenderDay` rows and `bytesPerSenderDay` bytes a day at the most, its servers as many, and
the counts' rows have a bound of their own (6.7). The status's `dayFull` tells of a day that did not store
everything. The reads of the agents' queries each seek what grows with a service's days in an index by what they ask (a service, a group, a
trace, a time), so their cost is those rows and never the table's. The store's tests hold it of every statement of
vigil's that runs in them (`refusingWholeReads`, by OneSQLite's `statementsThatRan`): one whose plan can read all of a
table, or all that one owner has of a table that grows with what is sent, is refused, but for the lines that
server/Tests/StoreTests/WholeReads.swift excuses, each with its reason.

A foreign key makes SQLite look in the table that holds it for each row deleted of the one it names, and where no index
begins with its column that look reads the whole table, though no row be left to find. So each has one, but for those that
`theRowsAForeignKeyTakesAlongAreFoundThroughAnIndex` lists with the reason. What a batch brought (its reports, its
launch and its own row) is indexed by its arrival too, and a run by its time, by which the sweep finds what goes and reads
nothing that stays: not by the first id it keeps, as a row stored while the clock was ahead would then hold back every
one after it.

Schema.swift has the columns, with what each holds. What it cannot say is here, and section 6.7 has the reasons of the
tables of runs, of counts by the hour and of a sender's day.

- **`services`**: a service is made by the first batch or registration that names it. `last_batch_at` is when its newest batch
  arrived, which `noSignal` and `staleSignal` are said of (5.3).
- **`releases`**: a server's release has no build, kept as `''`. `made_day` is the day of the call that first named it and
  `seen_day` the last on which one did (written once a day): any copy of an app may name a release, so the calls of a day make
  `maxNewReleasesPerDay` of an app at the most that nobody registered, and one that nobody registers goes once no call named it
  for the kept days (6.3). `app_binaries` is the binaries a production launch of the release listed (`platform.ios.appBinaries`,
  kept as `batch_launches` keeps them), recorded once: a diagnostic of the release is grouped by them whichever build's launch
  sends it.
- **`release_debug_ids`**: every debug id
  of the app's own a release named: the launch's (the iOS executable's UUID, the R8 map id) and those its reports' frames
  named in the app's own binaries (an embedded framework listed in `platform.ios.appBinaries`, an NDK library inside the
  APK, under `/data/app/`), with the binary's file name (`binaryName`, which a declaration of a symbol-less binary takes)
  when a report's frame said it. System libraries are never the app's: a report names a dozen beside its own, and no
  upload can answer them. Each has a row, as each report may name more, and a list would be written anew for every one. An
  id that has not the form of its kind (`SymbolFileKind.isAnID`: a UUID, or hex digits) is left out, as no build gives one:
  its frame stands as that of a binary without an id. A release holds `maxDebugIDsPerRelease` at the most, of which
  `releases.debug_ids` is the count, so that adding one more reads no other; the journal's `ingest: batch stored` and
  `worker: symbolicated` count those left out for either reason, and `status` names the releases that
  hold as many as one may (5.3). Which of them the project has a file of is asked of `symbol_files` by each key when
  `status` is read, and stored nowhere: it reads them of a service's newest
  `maxReleasesRead` releases that are registered or a server's (`releases_registered`) and of as many that nobody registered
  (`releases_unregistered_by_day`), of those that a call named in the kept days, and ends at one more than `maxMissingCounted`
  missing ones, past which it says "at least". The cost: the files that an older release lacks are told nowhere. Any copy of an app may name the most ids of
  each of the most new releases of every day, and keep them all from the sweep (6.3), as every
  call that names one again renews its day. What renews it cannot be its own installs' calls alone: a plain call names any
  release as its own, and an exit record of a build whose last own launch is nearly the kept days ago would leave its crash
  to the next sweep.
- **`batches`**: a batch, an app's or a server's, is stored once.
- **`batch_launches`**: what the launch of an app's batch that sent reports
  said of where it ran, stored once for the batch, however many reports it holds: its OS version and device model, and its app's
  own binaries on iOS. A caller writes them as long as a batch is, so what is kept of them is bounded (`maxAppBinaries` names, the
  first listed, none longer than `maxBinaryNameBytes`; each text cut to `maxDeviceTextBytes`), and the batch is stored
  all the same: a frame in a binary left out is read as the platform's are, and the journal's `ingest: batch stored` counts
  what was left out. It is swept with its reports.
- **`reports`**: `at` is when the thing happened by the server's clock (6.7). `counts` is whether its sender was in production, an app's launch or a server's process:
  no other report counts toward launches and groups (6.7). `launch_id` is the launch that sent it, which
  grouping reads beside the body; where the report is of another release than that launch, the binaries its
  own release recorded stand for the launch's, if it recorded any (`reportLaunch`). A server's report has none. It is
  indexed by id where it waits and, in an index of its own, where `next_try_at` is set, the two that the queue is read by;
  by id where it is being read (`reports_being_read`), one report at the most, by which a reading that begins takes back
  the one before, a stop takes back its own and a start finds the one that did not end; and by
  (service_id, received_at) where it joined no group and a frame's symbol file was missing or could not be read, which
  `status` counts (5.3). `kind` is
  `androidExit`, `metricKitDiagnostic`, `loggedError` or a phone's kept lines (6.7). `dedupe_key` is (install, pid, timestamp)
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
  waits behind it, the oldest of it dropped past `maxQueueBytes`, and a stop or a deploy of the server loses the batch
  and what waited.
- **`groups`**: `seen_day` is the last day on which an event of it was counted (written once a day), by which it is swept (6.7);
  `first_release_id` the release of its first production report, or where that one was swept, as
  `first_release_is_swept` says, the first of its others; the fingerprint is the
  SHA-256 of the outcome and each exception's type with its innermost `framesPerFingerprint` deciding frames (function names, or the
  binary's file name and offset where none names one; no lines); the title the first exception (a logged error's
  site) and its message's first line; `outcome` its errors' (crash, hang, loggedError).
- **`instances`**: a server's processes alone, written once an instance and never
  swept (a process may outlive `keptDays`, and its row is one a start). `is_judged` is set once a look has told what became of one that
  fell silent, and taken back as it sends again. `started_at` is as its first batch said it, and no later one moves it.
  `life_node` is written again where a sign or a stop moved the end of its life so far that it stands under another node (6.8).
- **`runs`**: a run's row has all that its sender said of it, and the bucket of its duration where it ended `ok`, by the buckets in which
  `run_hours` counts it (`ok_duration_bucket`), so that the slow runs are found by an index whichever bound they are asked past. One index,
  `runs_by_end_release_and_bucket`, serves both what became slower and what is refused or failed more often: a run that did not end `ok` has no
  bucket, and is found by its end, its release and its time as if the index had none.
- **`problems`**, **`problem_log`**, **`fixes`**, **`fix_releases`**, **`looks`**, **`absences`**, **`silences`**, **`awaited`** and **`first_installs`**: 6.8 and 6.1.
- **`symbol_files`**: the ids one file answers for name that one file.
- **`tool_days`**: how often each agent tool is called, and the bytes of what it answered.
- **`symbolless_binaries`**: the declared symbol-less binaries, with why a person declared each.

Bodies are files under `BLOB_DIR` (default `blobs/` beside `DATABASE_PATH`): a report's body as the platform wrote it and a symbol file; all
else is in rows. A row names its body by `blob_key`. A report's body is written under a key made for it before the
transaction of its row begins, with those of its batch, as every other batch, `/health` and the sweep wait
while one holds the writer (`Blobs.write(unnamed:)`): each file is flushed to the disk, and after the last of them their
folder, once. So a row never names a body that is missing or short, and what a kill leaves of a batch is files that no row names:
some of the batch's bodies, the last of them short, where it came before their flush had ended, and all of them where it
came before the commit. They go with their day, and the batch sent again is stored whole beside them. A body that no row
came to name (of a batch refused or stored before, or of a report stored before) is deleted at once. A symbol file, which comes for longer, is written the same way: under a new key that no row names until it is
whole (`NewSymbolFile`). The file, the folder that holds its name and each folder made for it are flushed before the transaction
of its row commits, which SQLite
flushes too (`synchronous` stands at its default, FULL), so a power loss takes nothing that was answered 2xx, but where a
kill came between the making of a folder and its flush, or that flush failed: the next write finds the folder there and
does not flush it, so until the system writes it by itself a power loss takes it with what it holds. A write that fails
deletes its file (a full disk would stay full of a large upload that no row names), and a dated body's that a kill left goes with
its day. Whether a symbol file stays, the rows alone tell: it stays while one of them names it. The upload that takes a
file's last id from it deletes it once its own transaction is committed, one that no row came to name deletes its own, a project's
deletion deletes the project's once its rows are gone, and
`serve` deletes at its start each file under `symbols/` that no row names, which is what a kill, or a deletion that
failed, leaves of any of them (`serve: interrupted uploads deleted`); a folder that nothing is left in stays. A file that it cannot delete it names in the journal and goes on,
as its database does not name the file (`serve: symbol file not deleted`), and so it does with a folder that it cannot read (`serve: symbol
folder not read`). It holds a lock of `BLOB_DIR` until it ends, and a second `serve` there is refused,
as it would delete the first's uploads in flight. What vigil creates is its user's and group's to read and no one else's: every command sets its umask to 027
at the entry (the admin commands run outside the unit and its `UMask=`) and sets the database, its `-wal` and `-shm`
to 0640 when it opens them, at the real path where `DATABASE_PATH` is a link, so a file made readable by all is private from the next command on. The database holds
the ingest keys, the tokens' hashes and users' lines. A dated body's key is `<dir>/<project>/YYYY/MM/DD/HH/…`, so the
sweep deletes a day as one directory, which also takes a body nothing names.

## 5. The surfaces

### 5.1 The apps' SDKs and their API

The apps' SDKs send everything by `SendBatch` (6.7) and keep the app's lines on the device. What is here of them holds for both
but where it names one.

The SDK's surface: `Vigil.start(url, key)` (Android also takes `context`), first
thing at launch; `Vigil.log(severity, message, attributes)` with four severities: info, warn, error, fatal; `Vigil.installId`; and
`Vigil.operation(name)`, which begins an operation and answers it: its `traceparent`, the header the
app puts on each request the operation makes, so the server's side of it is the same trace, and its `end(outcome)`,
which records it with its duration (a second `end` records nothing). The outcome is `ok`, `refused` or `failed`, each with a word
that is a constant of the app's (`Vigil.Word`, which a Swift enum of Strings is by its raw values) and that `ok` alone may lack: a word is counted, so a free text cannot be given
where one is wanted. `Vigil.sendLines()` sends the lines on the device. The gate holds the two surfaces to each other. An error logged while an
operation runs has its trace and span: the operation begun last and not yet ended, whatever thread or task logs
it, as neither a thread nor a task is the same thing on both platforms. An operation the launch never ended is
recorded at the launch's next start as `failed`, as a process that died inside it is a failure its user met; its duration runs to the last line its launch wrote, or is 0 if it wrote none
after the start. It has the word `not_ended` and is under the launch that began it. An operation named "" is not recorded, said in a `warn` line,
`vigil.operation status=refused reason=empty_name`, as vigil refuses one; nor one begun while `maxRunningOperations` others run (a guess,
measured on no app), `reason=too_many_running`, as an app that never ends one would grow what the SDK keeps of them
past any bound; nor one whose word is "", `reason=empty_word`. A line's message is cut at `maxMessageBytes`, and its logged error's with it. A message, a value or a description that an SDK cuts, a server's too, ends in how many bytes went, `+N_bytes`, within its bound, as the server's own cut of one (`sdk/testdata/cuts.json` holds all four to it); a name (an operation's, an attribute's key, a process's) is cut with nothing after it. A line keeps its first `maxAttributes` attributes ordered by key (by its Unicode scalars as sent, unnormalized: Swift's `<` on a String compares them normalized), as a Swift dictionary keeps no order. An operation's `traceparent` is
`00-<trace id>-<span id>-<flags>`, the ids random, the flags `01`, as each one is sent. It brings
no dependency that pulls further libraries into an app, since it serves other apps too (a Connect client once brought
okhttp, moshi, coroutines, ktor-http and kotlin-reflect into one); the one allowed is Kotlin's own serialization
(kotlinx-serialization-json, which depends only on the Kotlin standard library, and its compiler plugin at the app's
Kotlin version, 2.2 or later, which that library and the plugin need; the
generated file and each of the SDK's files that names `kotlin.time.Instant` opt into `kotlin.time.ExperimentalTime`
themselves, so an app's build sets nothing). An app takes it at a tag of this repository (`v<major>.<minor>.<patch>`,
one tag for both platforms). `start` never fails the app: a disk failure stops recording for the launch with one line
(Android `System.err`, iOS `os.Logger`); a line logged before `start` is dropped with one line; a failed send is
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

**What an install sends** is everything: its launch, each operation that ends, each error's site once a launch, and
what the platform says of a launch's end: every exit record that Android gives, whatever its reason, and every diagnostic payload of MetricKit's. A line under `ERROR` stays on the device, in one file over launches
(`ring.lines`; Ring.kt, Ring.swift), the oldest out as the bytes of it pass `ringBytes` (`RING_BYTES`; a guess, measured on no app): sent, the lines would be most of an app's bytes, and are read only
where something went wrong. The file is cut to that bound once it is a quarter past it, so that a line costs its own writing and not the
ring's. A line is with the system as it is written, which outlives the process, and an empty line begins each launch's, by which the last
lines of the launch that ended are told from what the next one logs. The last `linesBefore` (`LINES_BEFORE`) lines come with an error,
a failed operation and an exit record of the process before, whose own they are. A MetricKit payload comes some time after the launch it tells of and names none, so with it go the
last lines that were logged before its `timeStampEnd`, by the device's clock as both are, as far as the ring still has them. That end may be hours after a crash, and the lines
then those of a launch between: nothing in the payload tells. A person who writes to support has met what no rule finds, so there
the app calls `sendLines`: the whole ring is sealed as one record, alone in its batch, and goes at once; one that still waits gives its place to it, as the
newer holds what it held. vigil finds them by the install's id, which the app writes into the mail.

An error is held until the next tick, with how often its site came meanwhile. The first batch of a launch is its start and goes
at once, with no record in it.
A batch is a file: its head, then one record a line, and a rename seals it, so a kill leaves a record in one batch and in no two. Each try of it has the same `batchID` and its own `sentAt`,
the device's clock as the call is made, which the file never holds, as vigil sets the times in it right by that. A batch that began longer ago than vigil takes a record of (`oldestTakenMs`, `OLDEST_TAKEN_MS`) is
deleted unsent. What the SDK throws away is counted in a record `dropped`, by what it was: such a batch, one trimmed as the queue was full or that does not read
(`batches`, with what the counts in it had said), a record or an operation that a kill cut, a call of an error or an operation dropped as too much waited, a
MetricKit payload past a batch's limit and an operation never ended that began longer ago than vigil takes, whose batch would go with it (`records`), and a line that a kill cut or that was dropped so (`lines`).
In both apps' SDKs such records alone seal no batch at a launch, nor at a tick or in the Android SDK's drain of a crash while the last call failed or the queue has no room for one, as it would push out a batch that is counted
in turn: they wait on the disk, one of each kind (`writeCounts`), and go with the next record, which dates them, or once vigil answers. Sealed so by themselves, both SDKs' are of when they are sealed (`sealAsOf`). Those that a launch left alone are the next one's, under its release. A batch that held them
alone and is thrown away is not itself counted, and what it said is.
The apps' SDKs write no record behind others that vigil is not sent, as they do not read or began too long ago (a launch left them, or the process stood still
for days, its device asleep or its app suspended): it would be deleted with them, so those are sealed first, by themselves (`append`).

An app's event is the launch that met it: an app that fails in a loop would send thousands, and one device's loop would
outweigh every other install's launches. A server counts occurrences instead (5.4), as its process lives for days.

The batches go to `POST /v1/SendBatch`, with the project's `app`
ingest key as `Authorization: Bearer`, answered 200 and the batch's `batchID`, or a status and the error
shape, where a 400 that reads as the error shape alone tells each of the three SDKs to drop the batch, as each of the server's
own to a batch does (the 400 its HTTP library gives a head that is no HTTP has none, and is no word on a
batch). An answer that does not read is not vigil's, whatever its status: a captive portal's page,
or that of a proxy whose TLS or `Host` is set up wrong, whose 400 taken for vigil's would empty the queue, crashes too. The
batch goes again by its backoff, as behind a 5xx, so while such a proxy stands nothing behind the oldest batch goes
either. None of the SDKs follows a redirect, as what answers at vigil's
address may name any other, which would be sent the device's lines and the project's key: it is an answer that
stored nothing, and the batch goes again. A 429 or a 503 that names a time to wait (`Retry-After`, or `retry_after_seconds` in its error) has the apps' SDKs try again after
that time (the first of the two that is more than 0) and not at a tick, at most after its longest backoff: vigil's own says a second, and a queue that waited half a minute for each would take an hour to go.

**An answer before the body is read.** A server that answers without reading the body, as Caddy does by `respond` and as its proxy does where vigil refuses at once,
closes the connection once some hundred KB of it are left unread, and the write of the rest breaks. On the JVM HttpURLConnection reads the
answer all the same (200 KB and 5 MB); on Android (API 34) it reads that to 200 KB, and that to 5 MB is lost, also when it is asked for after the
broken write or by `Expect: 100-continue`. URLSession gives the answer to 5 MB in most calls and loses it in the others (macOS 27.3): the reset may take it where the server closes as it
has answered, and some calls whose connection stands, the body unread, never give it and end by their time. An SDK takes a call whose answer is lost for a failed send, which waits by the backoff, and asks for the answer by no other call:
a batch is sealed at `sealBytes` (`SEAL_BYTES`), Android's gzipped, so few are past what such a server reads of it, and all that the answer could tell is the wait that a 429
names. Caddy gives the answer to any caller where it reads the body first: `vars read {http.request.body}` before a `respond`, `request_buffers` with a batch's size in a
`reverse_proxy` (seen with Caddy 2.7.6).

Android sends gzipped (`java.util.zip`); iOS sends plain, as
Foundation has deflate and not the gzip frame. Each
SDK has a limit of the whole queue (`queueLimitBytes`, `QUEUE_LIMIT_BYTES`), several times a batch's, so what is handed
over together (two MetricKit payloads, a launch's exit records) is kept and sent, and one order: every tick, the
start's among them, seals what is pending (but counts that wait, above), deletes the oldest batches past that limit, and then sends. It does so
whether vigil answers, fails or has not answered yet, so neither an app that logs faster than its batches go nor
launches that each end before their first answer fill a device. The batch being sent is never among them, as its answer
alone deletes it, but its bytes count. The apps' SDKs read an answer up to `maxAnswerBytes` (`MAX_ANSWER_BYTES`), as what answers may be no vigil, and each SDK says at most
`maxReasonBytes` of its words. The apps' SDKs take one that is longer for none of vigil's, whatever its status and whatever stands before the cut. An answer that comes slowly or never ends fails its send, as it would hold up every other of the launch, and so does a
body that the network does not take. Both give a whole call `callTimeout` (`CALL_TIMEOUT_MS`), URLSession's own limit in Swift, and on Android a
`disconnect()` from a thread beside the call, as HttpURLConnection has a limit of each read alone. Each SDK waits a failure's backoff out by a monotonic clock, so a device's date set
back holds no send up, and makes no further call in the turn that took the failure, so a device that slept through the wait sends no later batch first, and awaits vigil's answer beside the queue or the thread that writes, one call at a time: a line,
an operation's begin and end and a platform's report that come while a send is under way are on the disk before its
answer (hazard 17), and a batch sealed meanwhile goes after it without waiting for the next tick. The SDKs' limit of a batch and
ingest's body limit are one number (`batchLimitBytes` in VigilWire), on the body as sent and as inflated; a
body past it is answered 400, since it will never fit, and the SDK drops it.
Both seal at `maxRecordsPerBatch` (`MAX_RECORDS_PER_BATCH`), what vigil keeps of one, and past `sealBytes` (`SEAL_BYTES`), so far under the limit that the largest last
record leaves the batch within it. A MetricKit payload is a batch of its own; one that has no room there for the lines before it goes without them, as it is worth more, and one that has none by itself is
never written, and counted (`dropped`).
Batches are oldest first by a number that only grows, which a launch counts on from the largest in the folder: a device's
clock set right after it was ahead sends none early and has no trim delete the newer.
A trim deletes the oldest batches, whatever they hold, as no batch is of lines alone but the one for support.
A call of the app's (a line, an operation's begin) is dropped, and counted, where more than `maxWaitingBytes` of them wait for the
disk: an app that logs faster than it writes would else hold its lines in memory until the system ends it. An operation's end is
dropped by no bound, nor is a crash's own line, a MetricKit payload, an exit record or a call of `sendLines`. An iOS executable linked without an LC_UUID ends the app at `start`, as an Info.plist without
a version or a build, or with an empty one or one past `maxReleaseTextBytes`, does: no dSYM could be found for its frames, and vigil refuses a launch
that names such a release with 400, every batch of it, which nobody at the app would be told. An Android app with no `versionName`, or an empty one or one past
`MAX_RELEASE_TEXT_BYTES`, throws at `start` for the same refusal; its build is a number.

- **One source.** The API is a OneRPC schema under sdk/swift/Schema/v1, plain Swift no target compiles: `SendBatch`'s
  input and output, the types their fields hold, and the error shape (`ErrorBody`). checks/'s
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
- **A batch**: `batchID` and the launch's `installID` are lowercase UUIDs, and `platform` is `ios` or `android` with what that
  platform alone has, and names the service. Ingest (`Ingest.plan`) refuses with 400 only what it cannot place, and leaves a bad record out alone (6.7); OneRPC refuses
  a batch without a field that the schema does not write `T?`, one of a platform or a record of no known kind, and one with a number that its
  field cannot take, and names the field; a body that is wrong as a whole has no field to name, and its answer no `source`. A
  key it does not know is ignored, so a later SDK's new field or list reaches an older server as nothing, never as a refusal.
- **Every text of a caller has a length** (server/Sources/Ingest/TextBounds.swift), an app's as a server's, since whoever
  has a copy of an app has its key, and what is read later by a count of rows (the reports of a group, a launch's files) is only then of a bounded size. Where an SDK bounds a text too, the bound is that SDK's own or above it, which
  the gate holds, so what an SDK cut is not cut again, and ends as a text cut here does. No SDK bounds a name of the source (a file, a function, a class, a
  method, a binary), so an honest app's may be past the bound
  here. A longer text is cut at a scalar and ends in how many bytes went,
  `+N_bytes`, all within its bound, and the attributes past `maxAttributes` of a line or an error are left out and
  counted in the batch's journal line. But a version, a build and a server's host past `maxReleaseTextBytes` refuse the
  call with a 400, as a cut one would name another release or machine; a report that names such a release of its own is
  left out alone, counted as `unreadable`. What the worker reads of a report is stored in `maxReadReportBytes`:
  the type and the message of every exception, as the last cause is the root, then the innermost frame of each, then the next
  of each, as far as there is room, with how many of each are left out, which `report` counts and says. It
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
- **The answer** to a stored batch, now or before, is 200 with its `batchID`. An SDK takes nothing
  else for stored: a 200 without the `batchID`, or with another's, is the answer of something in front of vigil (Caddy gives an empty
  one where no route matches), which stored nothing, and the batch waits as after a 5xx. Deleting it would lose every
  report while one line of the Caddyfile is wrong.
- **A launch is a session.** The first batch of a launch has `launchStart` true, later ones have it false, and a session is
  counted when a production batch with `launchStart` is first stored, so a retry (same `batchID`) counts nothing.
  A process Android starts on its own is a launch like one the user starts, and a session: Android starts the top
  activity's process again, with the same intent, when the process died in native code before the activity was
  resumed and its death reached the activity manager before debuggerd's report of the crash did (API 34: `Start proc
  … for top-activity` a few milliseconds after `has died`, with no `Force finishing activity` between), so an app
  that crashes there is at times counted two sessions and two crashes for one tap, which is what its user saw.
- **A logged error** is `at`, `severity`, `message`, `count` (its site's times in the launch, which is shown and counted in nothing) and `site`: `swift`
  (`fileID`, `function`, `line`) or `jvm` (`frames`, innermost first, at most `maxSiteFrames`, each `className`, `method`, `file?`,
  `line?`). Each SDK sends one a launch for each site, the first logged there at `error`
  or above; the line itself is a line of the ring as any other. Swift's `log` takes `#fileID`, `#function` and `#line` as default
  arguments, which a logger of the app's own forwards (DESIGN.md); Kotlin's takes `Throwable().stackTrace` at
  `ERROR` and above alone, past the frames of the SDK's class by its name at run time (R8 may rename it), so a
  logger of the app's own is a frame of the site. The SDK's own lines (the `vigil.*` lines, and the crash handler's
  `fatal` where an exit record or a MetricKit payload reports the crash) send none; on Android before 11, which keeps
  no exit record, the handler's `fatal` is a logged error at the throwable's frames (none for a throwable with none).
- **An operation**'s name is the app's own words, at most the SDK's `maxNameBytes`, as is an attribute's key; a value at most `maxValueBytes` (both a guess, measured on
  no app).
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
  retyped (`GenerateAPI` refuses each): a new kind of record is a case of its enum, and any other change a method of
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
once. iOS subscribes to MetricKit and sends each diagnostic payload at once; its environment is `debug` where the app's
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
model and OS version at `MAX_DEVICE_TEXT_BYTES`; a summary past Android's 128 bytes is not planted,
and its records name no release; a record's trace is read only for
a record not already queued, as Android returns its whole history at every launch, and only once the record before it is
on the disk, as the traces of a history would fill a heap together; a record is known by its pid and
time, not by the newest time queued, which a clock once wrong ahead would leave hiding every later record. A send HttpURLConnection refuses by throwing (a header with a line
break, a permission) is a failed send, said once a streak, and a batch refused with 400 is deleted, said in a
`vigil.send status=refused` line once a launch for each reason (a launch vigil refuses would otherwise send that line,
refused in turn, at every tick), and a URL that is none or not http's or https's fails no
`start`: every send waits; whatever else is thrown on the SDK's thread that writes or on the one that sends (Android's
exceptions across IPC, an Error as the heap has no room left), stops recording for the launch with one line, as a disk failure does. A batch that was picked and is not on its way yet as the recorder stops is not sent, and stays for the next launch. A sealed batch file the SDK cannot decode is deleted unsent and counted. OneRPC decodes a file as it does a body, so one that lacks a field not written `T?` (an older SDK's), or has a time outside the years that OneRPC takes, is
such a file. The Android SDK reads each of its files by `oneRPCRead` and the Swift SDK by `OneRPCWire.read`: each
refuses one nested deeper than `OneRPCWire.read` takes before it is decoded and throws one kind of error for whatever
does not read, and each says where and why it does not (Android on `System.err`, iOS by `os.Logger`),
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
  At most `mostUploads` are under way at once (`Uploads`): their bodies come side by side, and then each waits for its turn to have
  its ids read, as that holds the whole file in memory. There is one turn (`ReadingTurn`, server/Sources/Service/ReadingTurn.swift),
  of the uploads and of the worker's readings of a report's symbol files together: they have it one at a time, in the order they
  asked, and each asks again for its next, so neither keeps the other out. A report that names no stored symbol file takes none.
  What was freed goes back to the system before the next has the turn (`giveBackFreedMemory`). An upload waits
  `longestWaitToBeRead` at the most, by which its answer comes before a proxy in front commonly gives up on it. No body waits
  unread, as its connection would be idle and closed after `idleTimeout`, and nobody would learn that its caller went away.
  One past `mostUploads` is answered 429 (`BUSY`, `Retry-After`) unread, and so are one whose turn did not come in time and one that
  still waits at a stop, of both of which nothing is stored; the words say which of the three it was, and tell who
  runs the release step to run it again, as its curl ends with the answer printed. An upload that stalls, that is not whole
  within `wholeUploadTime` or whose caller goes away in its midst, loses its place, the first by the least rate of every body
  (6.1), so no body holds a place for longer than that time. The reading of its ids comes after it, and its caller may
  take a place again.
  The answer has `symbol_files`, the ids that were read, and past `percentNearLimit` of `symbolFileLimitBytes` `near_limit` too, words
  with the file's bytes and the limit, which the release step prints and the line `symbols: stored` has as well: the file is taken as
  any other, and who releases the app knows of the limit before a file is refused. Nothing takes a file past it.
  A proxy in front of vigil may take less than vigil does and answer a large file with a 413 of its own: no answer of
  vigil's to an upload is a 413, its own refusal of a file past the limit being a 400, so nothing in the journal tells
  of it. `project create` says so beside the call it prints, and RUNBOOK.md's Install step 4 gives the way past the
  proxy.
- `POST /api/v1/releases?project=&service=&version=&build=` (a server's without `build`) with the commits, newest first,
  as the body, one whole SHA (40 or 64 hex digits) a line as `gitLogOfARelease` (server/Sources/Domain/Ingest.swift) prints them (LF or
  CRLF), a line of anything else refused: a registration, answered with `commits`, how many it has, one that stands twice counted once. It
  takes `commitsOfARelease` of them and refuses a longer list with that command, as what is before the end of a list a release holds by
  the one that it lists the newest commit of (6.8). A release
  registered again has the later commits. An app's release step sends it last,
  so a release whose symbol files were refused is not registered; a server's deploy step sends it before the new release
  starts.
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
an agent can run, a crafted message can ask it to run; so client text in any answer is quoted and marked untrusted.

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

One rule holds for a client's text in every answer: no character a terminal or an editor acts on rather than shows reaches it, each a question mark
in its place, by Unicode category (`isActingCharacter`: a control but tab and line feed, a format character such as a
bidirectional override or a zero-width one, a line or a paragraph separator), since an ingest key is in every app
binary and such a character reorders, hides or erases the words beside it. One function replaces them,
`withoutActingCharacters`, at the one exit of the writer of every tool's answer rather than field by field, so a new field
cannot miss it. In a line of an answer a client's text is a quoted
string with its quote, backslash and line feed escaped, so it can end no field and begin no line; the line that names
the fields marks which of them are a client's (`untrusted`), as the head line does with a `name(untrusted)=`. One
declaration both marks a client's text and quotes it (`Column.untrusted`, `Asked.untrusted`), so none stands marked and
bare; a word of the server's own that could not stand bare is quoted too, unmarked. A service's name, an instance's id
and a trace's id stand bare though a client sent them, as ingest checked each to a closed form that holds no space and
no quote.

- **One tool table** (the `Tools` target), read by both the CLI (`vigil <tool> --<parameter> <value>`, with `VIGIL_URL`
  and `VIGIL_TOKEN`) and MCP (`POST /mcp`, an agent token), and the one function that answers a call serves both. MCP
  reads each number through Decimal, which keeps the digits it was written in, up to 38. An argument is taken as it was given
  and never trimmed. The CLI prints the answer's
  body, and exits 2 for a refusal the call caused (a 4xx), 1 for the server's or the network's. Each tool's description
  is one or two sentences, as every session holds them all; how an answer is read (`readingAnswers`) is said once, in
  what MCP's initialize answers and in the CLI's help.
- **`status`**, the first call of a session: of each service its newest release, the one that a batch or a registration named
  first last, and when it was last heard; and before them each thing that keeps an answer from holding all that happened, or a
  crash from being read, one line each with what it means and what mends it (`StatusLine`): `reportsWaiting`
  (reports waiting longer than `backlogStaleAfter`), `reportsFailed` (reports whose read failed), `noSignal` (nothing ever arrived
  for a service, or for a project that has none), `staleSignal` (nothing for `signalStaleAfter`), `unsymbolicated` (a
  service's errors of the last `lackingAFileFor` that are in no group and have a frame whose symbol file was missing or could not be
  read, with the newest one's id, of which `report` says what became of each file), `noSymbolFile` (the debug ids of
  the app's own that its releases named and no file was uploaded of, the first `maxNamedInALine` of them, with the two ways out:
  the release step uploads the file, or, for a binary no symbol file exists for (a vendor's library shipped stripped), a person
  declares it symbol-less, whose ids are then missing in no release, those that named them before the declaration too, as what is
  missing is asked as it is read), `dayFull` (the day of a project's apps, or of its servers, that
  did not store all that came, 6.7: since when it stored problems alone, and nothing; what is counted all the same; and what to do
  where somebody else has the key, which is never to revoke an app's, as that stops every installed build), `tooManyNewGroups`
  (such a day made `maxNewGroupsPerDay` groups: an error whose group would be one more is in none, 6.3; that a day has made its rows of counts, by which an error is in none too, the journal alone says, 6.7), each of these two
  in words of its sender, as an app's day and a server's are filled by other things and mended in other ways,
  `tooManyNewReleases` (an app on which the calls of a day named `maxNewReleasesPerDay` new releases that nobody registered,
  said beside `noSignal` too, as its first batch may be the refused one: until the day is over each call whose own
  release is one more is refused, and the install's later batches wait behind it, 6.1) and `tooManyDebugIDs` (the releases
  that hold `maxDebugIDsPerRelease` debug ids: any other id was left out,
  so a file that only such an id is of is said to be missing nowhere). Of a day the newer of today and yesterday is told, whatever was
  mended since, as what it did not store is missing all the same.
  At most `maxStatusBytes` (a guess, measured on no app), as every session reads it first: the projects with the most to
  say are one line each until the rest fit, naming `status --project <slug>`, which answers that project whole, under
  the bound of every query's answer. Of more projects than have a line each the head line says how many are not shown,
  and that no call lists them.
- **`groups`**: a service's groups with their `outcome` and their events in the window and by its newest releases, those with
  most events first; with `--group`, the group, its newest reports that happened in the window
  (each one's id, whether its body is kept, its instance and its trace) and its events by hour. The events are those of
  `group_hours`, by the whole hour in which they happened, so the first and the last hour of a window count whole. Beside them
  stand how many different installs of an app, or callers of a server, they were of, which no count holds: they are read of the
  group's stored reports, the installs that sent them, or who called for the runs of their traces, and so are fewer than they were on
  a day that stored counts alone; an answer says so of itself (`countedBy`).
- **`report --id`**: a report's exceptions, of a longer chain than it shows the first and the last, each by its number in the chain, and
  their frames, the innermost of each, then the next of each, so what is cut at the end is no cause's place of failure; with the symbol files that left a frame unnamed, those of the frames
  shown first and then those of every other frame of the report, of which the ones that could not be read stand before
  the rest, as `status` sends its reader here for them, and which give way to the frames where the answer has no
  room, each in the words of `LackedFile.State`: it is missing, or it was uploaded and does not parse, holds no slice of its id,
  is past its budget (uploading it again changes nothing: it is right where the build wrote it, and the journal says
  which bound it passed) or names nothing at the frame; then the body its client sent, in parts at its lines' ends: the first few beside the frames, which were read
  from it, and the rest by `--skip`. What is cut of a report's exceptions and frames its body has, those too
  that are past what is read of an exception or a chain, or past `maxReadReportBytes`, and so not kept beside it, which the head
  line counts; once the body is no
  longer kept no call answers it, and the head line says so.
- **Pages, windows and arguments.** Of a list of groups, a group's reports and a body's parts, one a page holds part of ends in a
  `next:` line, the call that reads on: its `--skip` is how many rows, or parts, were read, as a page's rows have an
  order of their own and no one id to go on from, and its window the one this page read, so a later page is of the same
  rows. A report read late counts at the hour it happened in, and may move a group between two pages: a page is
  of what is stored as it is read, and a session that must have every group reads the pages again. A page holds one row
  at least, whatever the texts beside it, so that call always goes on. Of every other list the head line says what was
  cut and what has the rest: an earlier `--to` has older hours, the body a report's
  exceptions and frames; a report's further symbol files no call lists.
  What the rows of a table share (a release) is a small table before them, named by its number, so
  no row repeats a commit's whole id. Every answer's head line says `no data` for
  empty (zeros read as a quiet hour), where a partial window starts, and what cut it; a window that ends before the kept
  days is a refusal. A window is `from`/`to`, the last
  `defaultWindowHours` when left out, echoed in the head line. A time is written and taken in one form, ISO 8601 in UTC with milliseconds
  where it has any (`shown`, `time(shown:)`), so one an answer printed is the next call's argument as it stands. An
  argument given twice, at the CLI or in the API's URL, is refused, as one of the two would be left out in silence; in
  MCP's JSON the reader has left one out before vigil sees it. One given
  empty is refused too, as an answer to the call without it would be of more than was asked. A refusal says what the
  argument takes, an empty one's too. The CLI refuses what is no argument itself, in the words it says back quoted and
  cut the same way, and names an address that did not answer, or answered with a redirect, without its query, which
  holds a call's arguments.
- **One error shape** everywhere, App Store Connect's: `errors[]` of status, `code`, title, detail, `source.parameter`,
  and `meta.retry_after_seconds` in the body (and in `Retry-After`), since MCP hands a model the body alone. A tool's
  refusal, and every other route's, says a caller's text back as an answer does a client's, quoted and cut
  (`shownArgument`), an argument's name in `source.parameter` too where the tool takes none of that name: an agent passes
  on what it read, and a call holds up to its route's bound of it. `code` is an enum, `ErrorCode` in server/Sources/HTTP/Errors.swift, which lists them: `QUERY_TIMEOUT` is
  never retried unchanged, `BUSY` is retried after its time. Its privacy thresholds and noise are not taken: they would
  hide what debugging needs.
- Agent reads run on the pool's read-only connections, each interrupted past `queryTimeLimit` and answered
  `QUERY_TIMEOUT` (504; the CLI exits 1, as the call was no mistake), which names the arguments that would have read
  less: the last quarter of the window it asked, from the first day kept and up to now, or one project. A reader in WAL mode never waits on the writer, so a read answers `BUSY` (503, with when to
  ask again) only when other reads held every reader for that whole time and it never ran (the lever's `crowded`). The
  interrupt is held on a Store of the test's own, and the answer through the entry points by `DATABASE_FAILS_WHILE`'s
  `late` (5.5), since a read that really runs that long is no test.
- **Every tool call is counted**, refused ones too: a journal line (tool, token, duration, outcome, the answer's
  bytes) and a `tool_days` count, in a transaction of its own after the
  query, whose read runs on the read-only pool. `vigil-admin tool-calls` prints each tool's calls and bytes over
  the days it keeps, so a query nobody calls is found and removed.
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
it holds and no app needs a server's. It sends everything by one call of it, `SendServerBatch` (6.7), and asks vigil for
nothing: no rate, no threshold and no setting, so what a server sends is read in its code alone. A batch is of one process: its
service, version, environment, instance, host and start. Its records are an operation, an error of the log, how many more
of an error a minute had, what the code says of a flow (its rule), that the process stopped as it was told to, and how much the SDK threw away.

- **Sending.** The queue is in memory, sent each `sendInterval` and as `Vigil.run` ends, for `stopTimeout` at most: a process
  that dies loses the records of its last seconds, as a server's own crash is not vigil's to see (9). A batch holds `batchLimitBytes` at the most, ingest's limit on
  a body, and says the machine's clock at each try (`sentAt`), so what the clock is wrong by is taken off however late the
  try that arrives. One that vigil did not answer as stored, its whole answer within `requestTimeout`, is sent again as it
  was, under its own id, after a wait that doubles to `maxBackoff`; a 200 is vigil's only with that batch's id, as a proxy's
  page answers 200 too. A 429 or a 503 that names a time has the next try wait for that long, where it is longer: vigil
  says when a day's bound is over, and a try before it is a batch sent for nothing. One vigil refused, by a 400 with its
  error shape and by no other answer (5.1), is dropped. A round of sends ends with the batch that took all that waited, and
  what is recorded meanwhile waits for the next, so a server that records without a pause sends each `sendInterval` all the same.
- **A sign of life.** Where vigil answered no batch for `signOfLifeInterval`, an empty one goes, so vigil tells a process
  with nothing to say from one that died. `Vigil.run` sends that the process stopped as the last record where its body
  returned, as that is how a server ends that is told to; where the body threw it sends all but that, as nobody asked for that end.
- **What the SDK throws away is a count in vigil.** The queue has at most `maxQueueBytes` (a guess, measured on no server),
  the batch on its way among them, each record counted at no less than the bytes it is sent as; past it its oldest
  records go. The next batch says at its head how many records (a count of a minute's errors as many as it holds) and how many refused batches went. That a batch was thrown away
  is no reason to send one by itself: a vigil that refuses every batch would be sent the next at once. What vigil cannot be told, as
  it does not answer (a send that fails, once a streak, what a stop lost, with what was thrown away before and no stored batch said, and that it was not told of the stop, as where it refused the last batch), is a line on the
  process's standard error, and so is why a batch was refused, at each doubling of their count, as the reason names a record's place and value and may
  be a new one each time, and at each while the process stops, as nothing says it later.
- **Nothing that vigil refuses a batch for is sent**, as that would lose every record in it: the set-up refuses a service, a
  version or a host that vigil would, before the server serves (and a version or a host of more
  than `maxSetUpBytes`, as both go with every batch, and a full one would then be past ingest's limit; and a text in the
  key's place that vigil makes no key of (`isKey`), as the key's bytes are replaced wherever an answer repeats them, and a
  short text's would be found in a good answer; and a URL that holds a user or a password;
  nothing the SDK says holds the key or a URL's user or password), a span a library named "" goes as
  `unnamed`, and a duration is read off a clock that never steps back.
- **A bootstrap the server forgot** is a line on standard error too, as vigil sees such a server as one with no traffic. Where neither a line nor a span was recorded, the line gives the missing
  calls to write, `bootstrapWait` after the start and as `Vigil.run` ends, but where the body threw, as it may have ended
  before them. A quiet server that is set up is known by having asked its `Vigil` for the handler and the tracer, and is
  told nothing.
- **A request waits for nothing of it.** A logger call and a span's
  end hand their record over and return, its size read off its texts before the recorder's lock is taken: neither waits on the queue, the network or a lock held across a send, and neither
  throws, as both run on the server's request path. The SDK's own sends make no record: its AsyncHTTPClient is one of its
  own, handed no Logger and no Tracer (left alone it takes the one the process has set up when it is made), so a send can
  never be traced, sent and traced again.
- **A request** is each span of kind `server`, which the framework's middleware makes, named by its method and its route,
  `GET /orders` and `POST /orders`, as a route's pattern alone would count the two as one;
  a name that says its method already stays as it is. What a caller makes up is in no name of a framework's that names by the route: a path that no
  route takes is `GET NotFound`, whatever it is, and a method that IANA does not register for HTTP, which HTTP/2 lets
  through, is `HTTP` there, as OpenTelemetry has it. It ends by its answer's status: under 400 `ok`; 4xx `refused`, the
  word `http_404`; 5xx `failed`, `http_500`; and one with an error and no status `failed`, `unnamed`. A failed one has the
  type of its error as its `detail`, by its short name, as the long one of a private type holds an address of the build.
- **Work** is any other span that is no call to somewhere else: a job's, a consumer's, a `withSpan` of the server's own. It is `ok`, or `failed` with the word
  `unnamed` and its error's type. A span of kind `client` or `producer` is such a call, which has no row: a line written in it is of the operation it is made in, and so is the parent that a request made in it names.
- **A flow** is a run of a piece of the server's business by `Vigil.flow`, the one call by which its end is said: `ok`, `refused` or `failed`, with a word. A person
  refused again and again is a fault with no error, which no count of errors shows. The words are cases of the flow's own enums, so the compiler knows each, and the body returns
  its end with what its caller gets, so a path that names none does not build (the gate's `flow-path-without-an-end`); a flow
  that nothing refuses has no word to say it by (`Never`). The value goes with the end and not beside it, as a transaction's
  closure hands both on. A thrown error ends the run by the word that the flow's rule has for it (`thrown`), and is thrown on as it came; with none it is `failed`, `unnamed`, with the error's type as `detail`, and a cancelled
  task's `CancellationError` is `failed`, `cancelled`, as it is a stop, or a caller who left. The call writes the server's own log line of the same values, `error` where the run failed
  and `info` else, so the two never tell different things; vigil's log handler takes it for no error, as the row counts it already, and holds it as a line that an error may bring.
  A flow has a trace's place as any work has, and its own split of time. Its caller is on its own row alone, and the request's by `Vigil.request(by:)` on the request's.
  A caller's id of "" is no caller, as everybody whose header came empty would be one person, refused again and again; nor is one longer than `maxNameBytes`, which is not cut, as two ids
  with one beginning would be one person's too: the first such in a process is said on its standard error, without the id.
  `Vigil.sendingNothing` writes the log lines and records nothing, for a server's tests.
- **What the code says of a flow** (`FlowRule`: which refusals are faults, how often one caller is refused, how long there may be no `ok`, what follows one) is one member that each flow has to have, made by one call whose labels have the defaults: as members with
  defaults of their own, a misspelt one or one of another type would be a new member to Swift and the default would count without a word (the gate's `flow-rule-that-is-wrong`). It goes before the flow's
  first run in the process, and again with a later run where the batch that held it was thrown away, so vigil knows a rule from the first run on, and no rule is set
  anywhere but in the code. Of two flows of one name vigil makes one: the rule of the first that ran is sent alone, and a line on the process's standard error names both types, once for the name.
- **A request's id** in the server's own log (`Vigil.request(id:)`) goes on every record of the request as its batch is made, so what was recorded before the id was known has it too, but for what a batch
  took before. A lookup in that log is how an agent gets the lines that are not sent.
- **An operation's time** is told in three: that in which at least one database call ran, that in which a call to another service ran and no database call,
  and the rest, which is the process's own. Calls side by side are so never added up, and the three make the whole: each operation reads the clock under the
  lock that orders its calls (`CallTimes`), its own start and end with them, so of two threads' readings the later never counts first. A
  statement is a call by `Vigil.database`, which a server writes in the one place that sends its statements, with the
  statement's name; a call elsewhere is a span of kind `client`, AsyncHTTPClient's by itself, or of kind `producer`, counted by the host that it asks
  (`server.address`, else `net.peer.name`, else the span's name, masked; a name with a `/` or a `?` in it may be the URL, with a password, a query or an id in its path, and goes as `unnamed`). Neither makes a row, as a request that asks ten of each would be twenty-one rows, of which
  nobody asks for twenty. A call is of each operation around it, the request as the work inside it. One that still runs as its operation ends counts up to that end. The
  `maxCallsNamed` names that took most go with the row, each with its count and the sum of its calls' own times, and how many names were left out; an operation tells
  `maxCallNamesPerOperation` names apart (a guess, measured on no server), and the calls past them are one, `(other)`, or a name with an id in it would hold as many as a job makes.
- **None of a span's attributes is sent**, nor its status's message, the error's words, its events or its links: a request's query, its caller's
  address, its headers, a database's statement and its connection string stand there, whoever wrote them. The method,
  the status and the host that a call asks are read off them.
- **An error** is a logger call at `warning` or above, its severity `warn`, `error` or (`critical`) `fatal`: with the call's `file`, `function`
  and `line` as its site, its message, its metadata as attributes (the logger's label is none), the trace and the span it
  was made in, and the up to `maxLinesBefore` lines before it of the same request, whatever their level; of the process, where it is of
  no request. Any other line is held for such an error alone and never sent, as the server's own log has it. Of a request the lines are held until the
  last of its work has let go of its context, in `maxHeldLineBytes` for all requests together (a guess, measured on no server): past it the lines of the request that has held them
  longest go, all of them, so a request that never ends costs no more than that. An error's own lines have at most `maxBytesBefore` bytes.
  A minute sends the first `maxErrorsPerSiteAndMinute` of a site and severity whole (a guess, measured on no server), and then how many more came, with the message of the first that was not sent, as a loop
  would else send as many as it turns. A site is a place of the program's source, so the code bounds how many are counted apart.
- **A line's words.** The metadata is the server's own words and is sent as it is, but for two keys
  of Hummingbird's `LogRequestsMiddleware`: `hb.request.path`, under which it writes each request's whole URI, and which
  is cut after its path, so without its query and its fragment, where a sign-in's token may stand, and
  loses the user and the password before its host; and `hb.request.headers`, under which it writes the request's headers, those that
  the server has it write, a dictionary that `authorization`, `cookie` and `set-cookie` are taken out of, their names in
  any case, and that is sent with every other header as it is. A value there that is no dictionary has no names to go by
  and is left out whole. A dictionary among the metadata, those headers' too, is written with its pairs in the order of
  their names, as swift-log's own words for it have them in another order in each process.
- **The mask.** What is plainly a mail address, or plainly a phone number (`+` and as many digits as `phoneDigits` in Masking.swift has, the first no 0, as no country's code begins with one and `+0000` is a time's, or a Taiwanese mobile's, with single spaces or hyphens between),
  is `[mail]` or `[phone]` in a message, in an attribute's value and in a `detail` before it leaves the process: a person's data
  there is a mistake of the server's code, and this keeps the plainest of it at home. An address is `[mail]` whole, whatever its name
  holds, as a person's number is often in it, and of a number with spaces whose last digits are an address's name the others are `[phone]` before it.
  It is one pass over the bytes, and reads no more of a text than its bound and
  the longest number and address past it (`maxMaskedBytes`), as a line of any length is masked on a request's path: what begins before the bound is masked whole, so no part of it stands at the end.
  A text inside a list or a dictionary is masked before it is quoted, as a line's end before a number is a letter by then, and once more with all around it. A number
  that is part of a word, of a longer number or of one with hyphens stays, as an order's and an id are. An id, a caller, a
  subject, a name and a word are never masked, but the name of a call that its span gives: the code says what goes there, and one masked would name nothing.
- **A trace goes on under its caller's id**: a request that comes with a `traceparent` is of that trace, its parent the caller's span, and
  each request that the server makes in it carries the trace on, its flag `01`, as vigil takes every trace whatever
  its caller's flag says. The caller's `tracestate` goes on with its vendors' entries as they came, within `maxEntries`, the most entries the
  recommendation allows, and `maxTracestateBytes`, the bytes it has every participant pass on at least, as a caller's
  header may be of any length: where some must go, whole ones do, those over
  `largeEntryBytes` first and then the last ones. A request passed on in no span of this server's goes under its caller's
  own span. The caller's
  header is read once, as the request comes, before the server knows who sent it, and no more of it is kept than what is
  written on. One over `maxReadTracestateBytes`, which is more than a server takes of a header, or with a byte in an
  entry that the recommendation allows in none (all but printable ASCII; around an entry it has spaces and tabs), is as
  one that did not come.

An `app` key is refused for a server's batch, and a `server` key for an
app's, as any app binary holds an app key and one forged record would make a service or a release.

- A server's deploy step registers its release (5.2) with `service=` and `version=` its commit; no build.

### 5.5 Server admin

`vigil-admin` runs the `vigil` binary with the service's settings and user: `init` (makes the database and
the blob directory, once, at install, and refuses a `DATABASE_PATH` that holds a file; no other command makes either,
so a path written wrong is refused and never served as an empty database), `serve`, `project create|delete
<slug>` (delete takes the bodies of its reports, then its keys and rows, its own last, so one that a folder stopped or a kill cut midway
leaves the project and is ended by the same command run again, and then its symbol files, of which a start deletes what is
left, section 4; a project's and a token's name is a lower-case letter, then lower-case
letters, digits and hyphens, at most `maxNameLength`, `isName`, since it stands bare in a URL's query and in the
commands that `status` and `project create` print), `key create [--kind app|server]|list|revoke` (`app` unless named; `list` prints how to send with the
newest key of each kind: an app's start calls with theirs, and a server's beside the `Vigil.Configuration` that reads it from the environment), `token create <name> [--scope ci|agent]|list|revoke` (a token is shown once), `binary declare <project> <name> --reason
<text>|list <project>|undeclare <project> <name>` (a symbol-less binary, 6.2: the name is the binary's file name as
`status` shows it, `isBinaryName`: ASCII letters, digits and `._+-`; the reason holds `maxReasonBytes`; no
tool and no token declares, as it changes what every later crash of the project is grouped by; the table's row holds
the reason and the time, and `serve`, which sees the table change within a tick, journals `binary: declared` and
`binary: undeclared`, since an admin command is another process whose output no journal keeps; a change made while
serve is stopped is journaled by systemd-run's own line alone), `service list <project>`, `tool-calls`, `version` (the commit the binary was built from, `-dirty` after it when the checkout had changes; the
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
became of its writes (`logLostInTheOpen`), as the next open finds nothing amiss; a database whose `<DATABASE_PATH>-lost` is there,
which is asked before all of these (section 4), with what that file says and what is at the path; a file that was moved, deleted
or replaced so (`fileLostInTheOpen`), which the package tells by a value (`filesChangedDuringTheOpen`) that is asked before the
error's code, and with it whatever else SQLite could not open it for, as an open does not see each such change, but a lock that
another program holds and a want of memory or of threads, which end by themselves (`StoreError.NextOpen`); where a path has no
database file, an empty one or a log alone, the mark of a loss is there, or the open was refused in one of these two ways, the
command ends with `noDatabaseExitStatus`, and with 2 for every other setting: the unit names it in `RestartPreventExitStatus=`, so
systemd makes no start after it, which could open what is there by then, or without what was in the log, as if nothing was lost,
and that until the machine starts again, after which the mark alone holds; a `BLOB_DIR` that does not exist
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
reader was free for; with `held <n>` nothing
fails, and each write after the process's first n waits until its pass is
stopped, but for what the stop itself stores (6.2); so a test sees a running server's database fail, time out, wait and answer again; never set on the box),
`READING_HELD_WHILE` (an absolute path: while a file is there each reading of a report waits once it is stored that it
began, so a test ends or stops serve in the middle of one; never set on the box),
`LISTEN_ADDR` (its default is `defaultListenAddress`; port 0 takes a free one, which the journal's `serve: listening`
line names), `CALLER_ADDRESS_HEADER` (the header in which the proxy in front writes a caller's address, 6.1; without it calls are
counted by project alone, and each start says so, `serve: calls counted by project alone`), `PUBLIC_URL` (which `project create` prints the SDKs' and CI's calls with, and `key list` the SDKs') and
`NOTIFY_SOCKET` (systemd's: `READY=1` once serve listens, `WATCHDOG=1` after each page of the sweep and each tick's work, which
`WatchdogSec` waits for). `/health` answers `ok` with the backlog (reports waiting, and failed reads), and
503 with the reason in the journal when the database does not answer, or in its own words when it was lost (4): it reads the
backlog in a write transaction that writes nothing, since a reader's snapshot answers beside a writer that fails, and ingest
needs the writer; so it waits while a long write holds the writer. Anyone may call it, so the writer is
asked once a second at most: its answer, or its failure, stands for the calls of the second from when it was asked, and a call
that comes while it is asked waits for that answer, `mostWaitingForHealth` of them at the most, as each holds a connection:
one more is answered 429 (`BUSY`) at once, which says that vigil answers and its database is busy.
Each refusal and decision is one JSON journal line (`ingest: refused` with the `project` once its key named
one, `ingest: old format refused`, `api: refused` with the `token`'s name once it was read and the `project` the request
named, `sweep`; `serve: caught up` once the start's sweep ran), so a run can be explained from
the journal. What calls from outside have written goes one way (`CallersLines` in server/Sources/HTTP/CallersLines.swift), which bounds the
lines a second of each kind, as journald drops every line of the unit, the server's own too, past its rate, and deletes the oldest lines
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
- No other line goes that way, so none of the server's own (a pass, a failed read, a lost database) is held back by a
  flood. What a report's reading writes is one of these: the worker reads one report after another, and `rowsPerSenderDay`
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
code; with none, of a library's metadata that has a key of more combining marks in a row, or nests deeper, than
`OneRPCWire.read` takes. The server's own lines are typed events
written by `journal(_:)`, each a `JournalEvent` whose type says its level, so none is written without one: `error` for a
failure of the server's or of what it depends on (a 500, a pass the database stopped, a read that failed), `warning` for
what a person should look at (`serve: test levers set` at a start with a test's lever set, a pass running long),
`notice` for a refusal a client or a person caused (a 4xx), `info` for what was stored or decided; a stop cancels the
sweep and writes no failure. The libraries' (Hummingbird's, NIO's) swift-log records go through Journal's LogHandler,
bootstrapped at the entry, as JSON lines with their label and metadata, at `LOG_LEVEL` and above (swift-log's levels,
trace to critical; default `notice`, which keeps request-by-request records out; another word is refused at the entry;
the server's own lines are written at every level; AsyncHTTPClient logs nothing unless handed a Logger, and is handed
none).

## 6. Rules

### 6.1 Ingest

- A batch is one write transaction: its `batches` row, its release, its runs with their counts, its launch and its
  reports, whose bodies are on the disk before it begins (section 4), those of the apps' keys on one queue
  and those of the servers' on another (`Blobs.writing(by:)`), as any number of small batches may come by an app's key, and a
  server's behind their flushes would be past the time its SDK gives a request. What was answered 2xx survives a crash. A batch already stored is answered
  200 and changes nothing. One that comes once the database was lost (4) is answered 503, for which every SDK keeps its batch
  and sends it again.
- A call of an app that names a release which its service does not hold makes it, but past `maxNewReleasesPerDay` (a guess,
  measured on no app) of a day (UTC) that nobody registered. A batch whose own release is one more is then
  answered 429 (`BUSY`, `Retry-After` the time until the day is over) and leaves nothing. The app SDKs send an install's oldest
  batch first and stop at one that is to be sent later, so the install's later batches wait behind it, its crashes too, until
  the day is over or the release is registered, which lets them in. A report of a batch that is taken which names one more (an
  exit record or a diagnostic of the build before) is left out with the lines sent before it, and counted as
  `unreadable`: were the batch refused for it, a stranger who spends each day's most would hold back a registered release's
  batches without end. The rate limit does not do this: a batch may name a release with each of its reports, so a second of
  calls within it could make thousands. A release that is held is taken whatever the day made, and so is one that is
  registered, before its first call or after a refusal: the release step alone keeps a real one free of what a stranger
  named. A server's release is not counted, as an app's key names none.
- 429 (`BUSY`) past `callsPerProjectPerSecond` requests a second per project and kind of key (a flood with the key any
  app binary holds shuts out no server), from an actor `serve` owns; the first refusal of a second past each bound is logged: the project's,
  an address's part, and the part of the callers whose address is not known (below). A call counts in the second
  that runs as it has its turn there, by the clock that the actor reads itself, and each other second begins the counts anew.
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
- Only `production` counts. A record of any other environment, `debug` or a word
  this server does not know, is stored and counted nowhere.
- A tester's launch is `production`: TestFlight and the App Store run the same binary, as Play's testing tracks and
  production do, and no launch says which of them its install came from (a MetricKit crash does, in its payload's
  `isTestFlightApp`, which the server does not read).
- **A release of an app is live** (`releases.live_at`) once it is registered and `installsOfALiveRelease` installs launched it in
  production, in whichever order these come, and what is not live opens no problem. An app's key is in every copy of the app, so
  anyone makes up installs of any version, but no registration, which takes a `ci` token; and a tester's launch says `production` as
  a user's does, so a registered release that one device runs is not out yet. `first_installs` holds the installs until they
  decide it, and no more of them. A server's release is live as it is named, as a server's key alone names one.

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
  (`worker: reading not taken back`), where it was lost (4), and where a write under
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
  journal's `ingest: batch stored` counts it (`releases_unread`), and the worker leaves it `raw(notAMetricKitPayload)`, so it is no
  crash of that release. What the decoder holds of a payload is drawn (`bytesPerJSONByteDecoded`), and its budget
  (`WorkBudget(decodingJSON:)`) has it for the longest that a batch may bring. The worker holds that for one report at a time,
  before it reads a symbol file; ingest decodes a payload too, to read its release, and again to count it on a day that
  stores counts alone (6.3), each time one of all that its calls bring (`PayloadDecoder`), as all that `appBytesHeld` has room for would take half a gigabyte together. Those seen are of 20 and 30 KB.
- What serve holds at its most fits the memory that RUNBOOK.md asks of the box, held by
  `whatServeMayHoldFitsTheMemoryThatTheRunbookAsks`, which has the sum under the unit's `MemoryMax=`: the files of the one report or upload being
  read with what is made of them (`maxBytes`), the report itself, one payload that ingest decodes, the bodies of every share, and
  the rest, which was measured (`MemorySum`, server/Tests/HTTPTests/MemorySumTests.swift, says of each part how). What was freed goes back to
  the system (server/Sources/Service/FreedMemory.swift), held by `readingsAndBatchesTogetherStayWithinTheSumAndGiveTheirMemoryBack`, as the sum would else hold of a new process alone.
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
  the exception, and `report` says it. The last is the root: of a stack past its bound the app's SDK leaves out frames of each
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
  they are they push no true caller out of the report. Its words are made there alone, for `report` and a group's title.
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
  file, and as an unsymbolicated error its every crash would be in no group for good. So a person declares
  it (`binary declare`), per project and by the binary's file name, which is what stays true across releases: the
  library ships in every release under one name with a new build id, so a declaration by id or by release would be
  made again at each release. From then on the worker reads no symbol file for it (one uploaded under its id names no
  frame, so its frames are the same in every report), its frames are among the app's own that decide a group, each
  told by the binary's name and its offset, or the unwinder's name, and lack no file: its crashes make groups,
  and `status` names its ids no more. An offset is stable within one build of the binary: a new build of the
  vendor's library makes new groups, which is honest, as it is new code. The worker reads the declarations for
  each report, as another process makes them. A declaration is not retroactive, as a late symbol file is not:
  stored reports are not regrouped. Taking a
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
  file and after it, one crash would be two groups, the first of which seems mended while the second goes on.
  So an error one of whose deciding frames lacked its file when it was read joins no group:
  the file was missing, or was there and could not be read, which depends on the report's other files (hazard 10's
  shared budget); for a Java stack a mapping any of its frames names, since that mapping names the exception's class
  too. Its row and its body stay as any error's do, its launch has crashed all the same, and `status` names the missing file. What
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
  symbolicated, and its row says what it was; it joins no group and is counted nowhere, and an error's body stays, to be looked at
  while one writes the app.
- The worker's transaction for one report sets its symbolication, its group, the counts and the debug ids of the app's
  own its frames named, and takes the body of what is no error. It counts by the hour in which the thing happened (6.7), never by the worker's clock.
- A launch is crashed in the hour of the report that ended it, of the release that the report names (an exit record's planted
  release, a diagnostic's own version and build): on Android an exit record that
  is a crash, an ANR, or a kill for memory or resources of a process the user could see (`importance`); on iOS a crash
  diagnostic. A crash is reported by the next launch, so the crashed count trails the launches by one. A logged
  error crashes no launch.

### 6.3 Keeping

Section 6.7 says how much a day stores and how long each thing is kept. What is here is what a full day costs, and how the sweep and a deletion go.

- **A full day.** An app's key is in every copy of the app, and a loop in a service logs without
  end, while the disk is every project's: so a project's apps and its servers have a bound of rows and of bytes a day each, whose comments
  (server/Sources/Domain/SenderDay.swift) say what a row and a byte are. A bound that was reached stays so till the day is over (UTC). The batch is answered as any other, and the
  journal's `ingest: batch stored` says how much of it was not stored (`past_day`).
  - An app's report is then counted by what its batch tells: it is read as it arrives, with no symbol file, as its body would
    else wait on the disk for the worker, which reads one at a time, and any number with it. One whose deciding frames need
    no file is counted in its group; any other in none, and its launch crashed, whether its files were uploaded or not. So no launch's crash is lost, no wrong group is
    made. One that cannot be read is counted nowhere, as the worker counts none either, and its batch's line of the journal
    has the reason (`past_day_unread`). The cost: on a full day no group has a crash whose frames a symbol file would have named.
  - An app's reports are taken by the day as it was before their bodies were written, which is before the writer is held,
    and the batch that reaches a bound is stored whole: what a day stores past the number is that batch and the reports'
    bodies then under way, `appBytesHeldOfAProject` of them at the most.
  - A group is made by what is counted, on a full day too, and any copy of an app can make one with every crash it sends:
    so a day makes `maxNewGroupsPerDay` at the most for a project's apps, and as many for its servers. An error whose group would be one
    more is stored as any other, in no group, and one that comes again the next day makes its group then. `status` says
    so (`tooManyNewGroups`). The cost: who has an app's key can use the groups of the apps' day up, and until it is over a new
    crash of the app is in none.
  - The ids of batches have no such number: each new batch that is answered stores a row of `batches`, and the comment of
    `callsPerProjectPerSecond` (server/Sources/Domain/Ingest.swift) reckons what a day of them takes.
  - The cost of the day itself: whoever has an app's key can send what fills the share
    for everything within a minute, and the quarter set aside for problems too. Until midnight UTC nothing more of the project's apps is stored; its servers' is.
  - A report counted on a full day that comes again in another batch, that day or later,
    is counted again, as the first left no row that holds its dedupe key.
- **A body** stays as long as its report's row, but that of what is no error, which is deleted after the worker's transaction. The day of a sender is what
  bounds them, with no rule by group or by hour.
- Rows go from the start of the day that is `keptDays` ago, so the sweep deletes them
  `rowsAPage` at a time, then each older day's directory of bodies (`<kind>/<project>/YYYY/MM/DD`, walked as the directories that exist). Symbol files are never swept: an old build stays on phones for months.
- A group that no event was counted of since the kept days began goes in any release, a registered one too: an app's key makes any number of groups, and
  nothing else would bound them. One that is met again is a new one. A group and a name that a problem is of stay as long as it does, and
  6.8 says which problems go.
- After the groups go the releases of apps that nobody registered and no call named since the kept days began
  (`sweepReleases`), each with its debug ids. A group that was first met in one is of the first of its
  other releases from then on, and holds that it was met before it (`first_release_is_swept`), as else the release after it would be told as the one that brought it. A registered release stays, and so does a server's.
- A group and a release each go whole in one page, with all that hangs on them, so one that is met or named again between two pages, or
  a day after a stop between them, has all its rows or is a new one: a release counts no id (`debug_ids`) whose row is gone, and has
  every hour that it was counted in. A release of more rows than a page takes, which an app's key can make, goes in pages of its own
  (`sweepAPage`). The first gives it a name that no call can have (`versionOfNoCaller`), so what names it meanwhile makes a new one, and each
  takes the groups that were met in it out of it whole. No answer shows it: `status` passes over it for a service's newest
  release, and what else reads releases asks for those of the kept days.
- A page of the sweep is a transaction, so between two of them a batch that waits has the writer, a stop is heard and the
  watchdog is fed, and what a stop or a kill leaves is the next pass's. No reader meets half of a thing between two: a page
  takes the reports that arrived before one time with their launches, so what is left of these is what a whole sweep to that time leaves,
  no batch's in part; and an agent's window asks for none before the bound.
  The bodies' directories go last, each found by its own name, and the month's and the year's that is over and empty, also
  where a kill came between it and the last that it held.
- An app's key makes any number of the ends that its
  runs are counted by, so a page passes as many of them as it may delete rows, and the next goes on after its last (`sweepRunsPage`).
- `project delete` goes in pages of as many rows, each table before those its rows refer to (`tablesOfAProject`): the bodies
  of its reports, then its keys, so no batch that asks after them is let in, its other rows, then its own row, with what came meanwhile, a batch that
  was let in before the keys went too, and last, once no row names them, its symbol files (section 4). A folder of the project's files that is a
  link ends the deletion before anything is deleted, and so does a link that is found in one later, as vigil deletes nothing through a link: what it
  leads to may be another project's, and a disk that is not mounted looks empty there. The user deletes the project's files
  there, and the link. An empty folder that cannot be deleted ends no deletion, and the command names it. An app's key makes any number of groups and of releases, so a page reads as few of
  them as it may delete, and what refers to those goes with them. It is a
  process of its own beside `serve`, so it leaves the writer free between two pages (`pauseBetweenPages`). Until it has
  ended, `status` lists the project and answers from what is left: an older newest release, `noSignal` once
  its services are gone, reports with no body. Every such
  line of it is the deletion's, and calls for nothing.

### 6.6 Periodic work

`serve` runs one TaskGroup: the HTTP server, the symbolication worker (woken by ingest and by the tick), and one tick a
second that runs the sweep (at start and every 24 h, and an hour after one the database or the disk
stopped, `sweep: stopped`), makes the minute's look for problems and the hour's (6.8; before the sweep at a start, as the first says since when vigil heard nothing), wakes the
worker for a failed read come due, and feeds the systemd watchdog, as each page of the sweep and each day's directory
does, so a long sweep goes on and a stuck one stops the feeding; one still
running after `sweepRunsLongAfter` is journaled by a task of its own (`sweep: running long`, with its
start), so the line before systemd's `Watchdog timeout` names what did not return. What is due is read from the domain rows;
there is no schedule table, so no lost or stale schedule row exists to rebuild, and a tick that finds nothing due
writes nothing. `looks` is no schedule: it says how far the looks came, and a look that the database stopped is made again a minute on from there. The sweep is idempotent, so running it again at a restart harms nothing, and tells its caller of what each page took once it is
committed, which `sweep` sums in the journal, of one that did not end too.

### 6.7 A batch that says its own time

`SendBatch`, an app's, and `SendServerBatch`, a server's, send everything: no rate, no weight, no settings and no estimate stands
between what happened and what is counted. The apps' SDKs send by the first (5.1) and the servers' SDK by the second (5.4). `groups` counts of `group_hours`, and a server's callers of the runs that the errors' traces have; no tool shows a run or counts launches yet, and
the tests ask them by SQL. `report` and `groups --group` show a report
with when it happened beside when it arrived, and with what its row holds as its body where it has no file.

- **The door** has its bounds on a body and on a second's calls (6.1). Each method takes its own kind of key, by the
  schema's folder it stands in: an app's key is in every copy of the app, and must never write a server's run or a flow's rule.
- **Every time is by the server's clock.** The sender says its clock as it sends (`sentAt`), and what that clock is wrong by is
  added to each time of the batch: a phone an hour ahead, or a year behind, counts in the hour in which the thing happened. The
  way a batch took is in that difference too, which is seconds. Nothing is after its arrival. A count is by the hour of the thing and
  not of its arrival, as a phone sends what it has when it next has a network, and an hour of arrivals would show a fault then.
  So a batch may count in an hour of up to `oldestRecordTaken` ago. What is older is left out and said (`too_old`), as the id of its
  batch, kept `batchIDDays`, would not tell a second copy; that a process ended is taken however late, as it is counted nowhere.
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
- **A sender's day.** The apps of a project and its servers have a day each (`rowsPerSenderDay`, `bytesPerSenderDay`), and the rows of the counts have a bound of their own (below). An app's key cannot spend what the servers'
  rows need. The new groups of a day (`maxNewGroupsPerDay`) are each sender's own by the same reason. Once `shareForEverything` is used,
  the rest is for problems: a run that is not `ok`, an error, an exit, a diagnostic. Past the day everything is still counted and nothing
  stored. An app's error is then read as it arrives, with no symbol file. Where one is needed to name it, it
  is counted in no group, as a wrong one would be worse, and its launch has crashed all the same.
- **A sender's day makes so many new rows of counts** (`maxNewCountsPerDay`), of `run_hours`, `group_hours` and `launch_hours` together, on a
  full day as on any other. The key of such a row is an end or a group, a release and an hour, and the sender chooses each: by the
  bounds of the names and the releases alone, any copy of an app could make far more of them a day than a disk has room for. No count is lost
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
  symbol file, so ingest groups it in the batch's transaction, by its site (6.2), while an app's waits for the worker. What the platform wrote is
  a file; the few texts of a logged error are not, as a file each would cost more than they hold. Errors past those that a minute sends whole come as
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
  between two pages neither loses nor doubles a count. A release that nobody registered goes `keptDays` after a call last named it
  (6.3), with its rows of counts by the hour, whole or under a name that no call can have: any copy of an app can name releases, and a year holds the counts of those alone that
  are registered or a server's. A group goes once no row of `group_hours` is of it (`has_hours`) and nothing met it for the `keptDays`,
  or with the last release that it was met in. A sweep takes the rows of counts first, and then the groups and the releases, so what a
  row's end leaves with nothing goes in the same pass. A flow's name with a rule said within `countedDays` stays though nothing ran: that it does not run is what its rule is to tell.
- **A project's deletion** takes each table by its page (`tablesOfAProject`), and `runs.release_id` is no foreign key: it would want an index on
  the largest table for the deletion alone, which goes by the run's end.

### 6.8 Problems

A thing to do is a problem, one for each cause, so that one fault is told once whichever rule finds it, and an agent that asks what is
wrong is given a few rows and not a count of each release. The rules stand in the Store (Problems, Looks, Rises, Silences and
Marks.swift), the shares and the test of chance in the Domain (Chance and Rises.swift). No tool answers with a problem yet: the functions of
Service (Problems.swift) and the journal do.

- **One place opens, joins and opens again** (`WriteTx.found`), and each change is a row of `problem_log` in its transaction. The writer is
  one, so two batches, or a batch beside a look, that find one cause open one problem. What a rule found, `facts`, has a type for each rule and
  is what it was then, as an answer that said the numbers of now would no longer say why the problem was opened; what is true now is asked of the counts.
  `rules` are those that found it since it was opened last. A text that a client wrote is a `SentText`, so that whoever shows it knows.
- **A cause is a value** (`Cause`), a group, an end over all the parts of its name, a name that is slow, a host, a flow, and a problem's row is for good:
  one that comes back has its history. A name or a group is held by the problem that is of it, and the title stands in the row where one is gone all the same.
- **A release that is not live opens nothing** (6.1). What it met stays counted, and the hour's look opens the groups that
  have none once it is live, which is also how a problem is opened that its day had no place for.

**What finds one, and when.**

- **`crash` and `error`, as the event is counted**: in the transaction of a server's batch, of a count of more errors, or of the worker's
  reading. A new group needs no share: it is new. A `warn` opens none by itself, as its writer said that it is no error.
- **`failed`, `repeated` and `restarted`, by the minute's look.** It goes through the runs by their ids and keeps in `looks` how far it came,
  in the transaction of each page: a stop, a kill or a late batch leaves none out and has none looked at twice, whatever time the run says of itself. A run
  waits `waitForAnError` before its turn, as its error may come in the next batch, and `failed` opens nothing where an
  error of the trace has a problem, or a flow that ran inside it failed too. Where the error comes later all the same, its group takes over the
  first problem that an end of the trace opened, or, having one, tells of it, and tells of the problem of each other end (`takeOver`).
  What an app sends tells of no server's run (`ServiceKind.toldBy`): whoever has a copy of the app chooses the trace that a request brings
  to the server. A run of a server is told of by the runs and errors of the project's servers alone, and one of an app by those of its apps and its servers.
  An error's problem tells of the failure whatever became of it, as the error was met again; a `warn` tells of none, as its writer said that nothing failed.
  `cancelled` is no failure: a server that stops, and a caller who leaves, end a flow so.
  `repeated` asks at each refusal how often its caller had it before and after, so that a batch that came late counts as well, and finds
  each try-on once, at the refusal that reaches the number. Production's refusals count alone, for the number and for what is read of a caller.
  `restarted` waits until a live process would have sent again (`killedAfter`), as a deploy has two of them run for a while.
- **`more`, `slower` and `silent`, by the hour's look.** It asks each name and each group of a `warn` whether a share rose since any of the live releases of
  the last `daysOfARise` days, all from that release on against all before it, and takes the least likely: a bad release is then told by every
  run since, though others came after it, and is named itself.
  - A rise is held against all the shares that the look asks of its service, not against its own alone, as many names asked each hour would else open problems by chance.
    It is `leastRise` times the share before at the least, as of many runs the test tells a difference that is no fault.
  - Of the rows that are there each caller counts once a day: who tries again and again says of one person what is said of many.
    The rows are of what the share was counted in alone, the live releases and the hours that are whole, and of one question so many since the release that rose and as many of
    before it (`rowsOfAnEnd`), so that a version that somebody made up, or the many rows of one side, leave none of the other's callers out. Of a side each
    end of the name in each release has an even part of these, and what one does not fill is the others', so that neither the number of the ends, nor that of the
    releases, nor that of the breaks in the hours makes a rise dearer or is held in memory, and one with many rows leaves none of another's out.
    Of a slowness they are of the runs that took longer than the p95 of before, and each bucket past it has a part of its own: the fast runs, which are the most, are not
    read, so that they neither cost anything nor leave a slow one's caller out, in whichever order they came. A row stands for as many runs as its bucket has by
    the counts for each that was read of it, so that one caller's many in one bucket are one caller's still.
    A day that stores problems alone counts its `ok` runs and keeps no row of them, and one that stores counts alone keeps none of any run. Where a side of a rise has runs and no
    row of any, both sides are counted by their runs, so that like is held against like.
    In a small shop a word that comes twice as often is told later by it, often by most of a day, and now and then not within days: of its few callers more are then
    refused again on the same day, so the share that is counted rises by less than the word does.
  - The hours of a day whose counts were not whole are left out, and `(other)` and `cancelled` are asked of nothing: what stands under them is of any number of causes.
    `whatIsNotTold` says which days and how many groups that leaves.
  - Of an end or a slow name that holds another one in most of its runs, the inner one is told (`ofTheirOwn`), as there the fault is: where it rose too, or has a
    problem that is not over (`ProblemState.isOver`), as one that is gone or quiet says nothing of what is met now. And an app's end that failed
    while a server was silent, or whose error has a problem, is told by that. A server was silent only while none
    of its processes sent, on whichever host: from the last sign of one that was killed or fell silent until the next one started or one that lived already sent
    again. Where another process served on, or the next one had started before that last sign, as in a deploy, it was not silent, though the process is told of. Each
    silence is a row of `silences`, whatever became of the host's problem, so a host that falls silent again tells of that time too.
    What tells of a rise, and what ran inside it, is asked of runs from all of what was read of it since its release (`rowsOfAnEnd`, so of one with more rows
    than that not of its oldest): of each caller of a day once, as the share counts them, by their first run of the day. Where these are more than `runsLookedInto`, that many
    of them are asked, spread evenly from the first to the last. What more than half of them say is said of the rise. So an outage tells of a rise
    until as many failures of another cause have come, whichever came last.
    A silence tells of the runs from its first moment until its end, and for one day after its first moment at the most (`silenceTellsFor`), whenever the look
    is made: the silence is the one thing told of that day, and not each app's failure beside it. Where the apps go on failing after it, that is told too, once for
    each end, as soon as half of the rise lies after that day. It does not tell for as long as the host's problem is open: a silence is a service's and a problem a host's, and whoever leaves the problem of a
    retired server open would hear of no fault of the apps.
  - `slower` asks two things: that more runs are longer than the p95 of before, which says that it is no chance, and that the p95 is
    longer too, which says that it is worth a look.
- **`silent` is found once a silence**, of a process, of a flow and of a run that was not followed. A process that another one came after is `restarted`'s.
  That is of a problem that is open or dismissed: a flow whose problem is marked fixed is back once it had no `ok` for its time since the fix was live, though the look
  that opened the problem came after that.
  A flow's silence and a follower's time count only while a process of the service lived, as else a server that went down would open a
  problem for each of its flows. `awaited` holds each `ok` run that another is to follow until that is known: one whose follower may have come and was not stored,
  as its day was full or its name one too many, opens nothing.
- **vigil's own absence is nobody's silence.** The minute's look writes when it was made last, so a start knows since when vigil heard nothing, and the
  door says when it refused a server for a reason of vigil's own: that is an absence for the servers of its project alone, and everybody's where the
  call failed before its key was read, as vigil's own is. These are `absences`, and every silence is measured by the time that is left (`Heard`), with
  what an SDK may still wait before it tries again. A process may have said to nobody that it stopped, and is not told
  as killed, where any of the time was not heard in which it could have: from its last sign, or the start of the one in its place where that came first, until a live one would have
  sent again (`killedAfter`).

**What becomes of one.**

- **A fix is a commit**, whole, or short where one commit of the service's releases begins so. The releases that hold it are rows
  (`fix_releases`), written with the mark and with each registration, so a commit that no release holds yet waits for one. A release whose list no longer
  reaches back to the fix holds it where it lists the newest commit of any that does, and so on from one to the next, in whichever order they were registered and
  the problem was marked. A mark and a registration look for those that reach it among the newest `maxReleasesRead` releases, and the release that is registered
  is written down itself however many are newer. A server that nobody registers is named by its commit, which it holds, and no other holds a fix by it that did not before.
  A release that is registered again with a list that has not the commit which was its newest is of another line, and holds what the new list says alone (`aReleaseRegisteredAgainHoldsTheFixesOfItsCommits`).
  They are rows of the commit (`fixes`) and not of the mark, and stay as the mark goes: a problem that is back, reopened, dismissed or marked with another commit has none to delete, of which there are any number.
  Counted for the fix are the runs of those releases alone, as old versions of an app go on for months.
- **Which releases a problem is asked of** has one answer (`releasesAsked`): those that hold its fix, where it is marked with one, whatever it came to; those from its own on, where it is open and has
  no share; and all, where neither is so or the cause has none. By it `gone` and `back` are judged, a flow is read to be silent, a rise joins, and a group is opened by the hour's look.
  So a flow whose problem is marked fixed is silent only once a live release holds the fix, by the time in which a process of such a release lived, and is back in the newest of these, though a newer one without the
  fix is live: neither the hours of an old release after a rollback, nor those before the fix came, are counted for it.
- **`gone`**: the share since fell by the test of chance, and little is left of what it had risen by (`leftOfAFixedRise`) over the share before the problem. Until then
  `isFixed` says how many runs would tell.
- **`back`**, in a release that holds the fix. For `crash`, `error` and `failed` a single one is enough: the cause is an event that the fix was to end, and one
  that is met says that it did not. What such a release met before it was live opens nothing then, and the hour's look opens the problem again once it is, by
  the counts of the last `daysOfARise` days; one that was dismissed stays so. What was met before the mark does not, as who marked it had seen that: of a release that was live
  then, whose events open it as they are counted, the look asks for the hours after the mark's alone, and of one that was not, for the mark's too. For `repeated`, `restarted` and `silent` it is one more finding, by the same reason. For `more` and
  `slower` it is that the share rose again over the one before the problem, as such an end is met in every release and one of it says nothing.
  It is asked as what opened it was (`rise`): of each release that holds the fix, whether it and all after it that hold it rose, and the least likely is taken, so that no good
  release hides a bad one after it, and the problem is of the one since which it rose, with the share of those. So each caller counts once a day, and of a `slower` the p95 is
  `leastRise` times the one before too. What it is held against stays the share before the problem. That one is of the runs and the days
  that there were then, may be low by chance and is asked for weeks. So the rise has to be none that chance explains over the
  releases before that hold the fix either (`chanceOfRise(over:and:holding:)`), which are taken with that share while they have fewer runs, and alone from then on. They hide no worse one after them: each of their
  callers counts once a day too, so before the callers are read a release is left out by the share before the problem alone, and a slow name is held against them by their own p95 so counted, where it is
  longer than the one before the problem: how many of the runs since are longer than that, and how many of theirs.
  Where the share rose so by its runs, and one of the sides has runs and no row of any to say their callers, nothing is said of the problem, that it is `gone` neither, and the next look asks again. A share before
  the problem that was itself counted by its runs is no lower than one by its callers, so it brings none back that did not rise, and a return has to be the plainer.
  Of a marked one the hour's look at the marks (`judge`) alone says that: what it finds of every name holds the newest releases against those just before them,
  which the fix may have brought under what the share was before the problem. A problem that had no share, as `repeated` found it, has none to be back over, and a
  rise in a release that holds its fix opens it as it would a new one.
- **What `repeated`, `restarted` and `silent` find has no share**, as it is a caller, a process or a silence. The problem's own row counts how often, and its rate is by
  the hour, from `daysOfARise` before it was opened, as one finding in the hour of its opening would say that it comes every hour. The hours are those in which a
  process of the service lived and vigil heard it (`Heard`), as of every silence: one in which nothing could be found says of no fix that it holds. The hours of the problem are of any
  process; those since its fix went live are of the processes of the releases that hold it alone, so that after a rollback the release before the fix makes nothing `gone`. Where a rule that
  has a share finds such a problem while it is open, as `more` does the refusals that one caller was the first to have again and again, the problem has the facts
  and the release of that rule from then on, and its fix and its dismissal are
  judged by the share. A rise joins it by the releases that the problem is asked of (`asItJoins`): where it is since another one, as one from before the fix is while the
  look's days hold it, or one that brought the rise itself where the problem was marked before the look saw it, those are asked against the share before the rise, and where they did not rise, or no row says by how many callers, it is not told. One more finding in a release that holds the fix brings it back all the same.
- **`quiet`**: nothing was met in the month since the fix went live, and it is said that too few runs tell, and not that it is mended. One that
  was met since stays `fixed` until the runs tell.
- **A dismissed one** opens again as it comes `returnsAt` times as often as when it was dismissed, and by the test of chance, so that a second event of a rare thing does not.
  The share when it was dismissed is that of the newest `daysOfARise` days of the kept ones in which anything ran, so that one that is dismissed after a quiet week, a
  feature out of season, has a share to be held against; where nothing ran in any of them, it is the share that the problem was opened with, of an error that of its first event,
  so that it comes back early rather than never.
- A mark that is taken back, and one that a new opening ends, is forgotten by the row. The log has both.

**What is bounded.** Each statement takes a page or what one release, trace or name has, and each change is a transaction of its own, so a batch waits no longer for a look than for
another batch. A write of a look or of a mark touches the rows of the one thing that it writes, by their keys, and what it costs does not grow with what is kept: whatever has to be judged is judged beside the
writer, and written through one door. A registration goes through each fix that a release which it lists the newest commit of holds, and writes a row for each of those that a problem is marked with now; each costs the same (`aRegistrationCostsNoMoreForAFixBesideMoreThatItHolds`). What was judged is a value of a type that conforms to `Judged`: it holds its basis, which is all that the judging rested on and that another may change, the one function that reads
this basis, and what is written. `WriteTx.carryOut` reads the basis anew and writes only where the whole of it is equal, and no type has a question of its own beside that. The basis of a marked problem's judgement, of a dismissal, of a rise and of a
group to open is the problem's whole row, or that there is none; of a silent flow its rule, its last `ok` and that row; of an awaited run its row, whether it was followed and, where it was not, whether the day and the names say what did not follow; of a process its last sign,
the first start in its place and when the service was next alive after it, which no batch moves but one that says that it was so earlier. Where it moved nothing is written: a look says nothing and the next one judges anew, and who dismisses is told to look at the problem and dismiss it again (`MarkRefusal.changedMeanwhile`). A batch,
a mark with a fix and the minute's look at the runs judge and write in one transaction. `whatWasJudgedIsWrittenOnlyWhereNothingItRestsOnMoved` has a case for each kind and each thing that may come between, and a new kind is a new case. `aWriteCostsNoMoreBesideMoreThatIsKept` has a case for each such write, and a new write is a new case: no statement of one
takes a step more beside ten times as much of each thing that is kept, wherever that stands towards what is judged. `aWholeLookCostsNoMoreBesideMoreThatIsKept` asks the same of every statement of both looks, with nobody listing them, but of those
that go through a stream beside the writer, each of which stands in `growBesideTheWriter` with its reason. The hour's look judges every marked problem, each at its cost, so the two shops of that test have the same number of them.
The facts of a problem that opens as it is met are read as it is written, of the counts of the last `daysOfARise` days, and what they are shares of once a transaction, however many it opens and in however many releases (`WholesReadOnce`): the counts of a release that is not among those read are read alone, and added. The live releases that a share
is asked of are read in the order of an index of these alone (`releases_live`), those that were named last first, up to `maxReleasesRead`, and are put in the order in which they were first named once they are read: a day may have any number of releases, live or not. How long a server's processes lived is read as a stream, from the one that lived last back, with none of them held (`timeHeard`), as a server that
crashes as it starts has tens of thousands a day, and so are the absences up to the end of what is asked, of which those that touch are held as one (`leaveOut`): a door that refuses a server each
minute leaves one, and a year of others at most one every other minute, which is 4 MB. When the service was next alive after one of them fell silent is asked of each such process, and
so is no stream: the first of the others that was gone after it says it where that one lived already, and where there is none (`instances_by_life`). Where
that one started later, another may have lived already: each life is kept under one node of a fixed binary tree over all times, the highest that it holds (`life_node`, `lifeNode`), so that one which
holds a time stands under one of the 64 nodes on the way down to it (`lifeNodes`). Of each of these one seek is enough, for the first start under a node after the time (`instances_by_node_and_start`) and for the last end under any other
(`instances_by_node_and_life`). Where none lived already, it is the first start after that sign (`instances_by_start_on_any_host`), as no life is of less than nothing (`livedUntil`): a process that says it stopped before it started lived at its start alone.
No process is passed over (`firstLife`), so none costs a step that was gone by then, however long it lived and however long ago it says that it started, nor one that came later. Whether an awaited run was followed
is asked by its subject and each `ok` end that the flow that was to follow came to in production (`run_ends_that_count`, `runs_by_subject`), so that those that debug builds alone made cost nothing, and a server which gives any number of runs one subject has none of the others read. A dismissal reads the rate of its problem so before it takes the writer. The hour's look goes through the groups by the day on which each was met
last, those of the last `daysOfARise` days alone, and holds `maxSuspectsOfAService` suspects of a service, those that chance explains least; its line in the
journal says how many it left out, which the next one asks of again. What it asks of a trace or a caller for one run is bounded too, as whoever has a key
can write any number into either. Of a trace it asks for `maxLookedAtOfATrace` of production's runs of the project's servers, and as many of its apps, each by the index, and for
each group of an error once, so that no other project, no debug build, no app beside a server's run and no error that is met again and again takes the place of what it looks for. One that is stopped tells the journal what it had written, as no later look tells of it again. An app's key is in every copy of the app, so a project's
apps open `maxNewAppProblemsPerDay` in a day, which leaves its servers' alone; what is past it stays in the counts, `sender_days` and the journal say since when, and a later day's look
opens it while it is met. A problem of an app that nobody wrote to goes with its log once nothing of it was met for the kept days
(`sweepProblems`), as those rows would else grow by whatever a stranger makes up. Every other one is kept, and the sweep leaves its group and its name.

**The made days** (ServiceTests, MadeDaysTests) are a shop of a fixed seed with its usual refusals, tries again, deploys and app releases. They hold that a
look asked every hour of every name opens nothing of them, and that each planted fault opens its one problem. The rules were set by them:
a rule that says too much is changed, and not the days.

## 7. Hazards, and what makes each impossible

Each was met in the Go server this one replaces or in the Swift ports, but 17, which is the apps' SDKs', and 19, which is Foundation's; the mechanism and the layer that holds it are part of the design.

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
   that produces each golden output (answers, row ids) in two processes and compares them.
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
   what depends on a case (`Symbolication`, `Unresolved`). Held by the compiler, and by swift-format's NeverForceUnwrap in the gate.
5. **A decision woven into I/O.** The decision targets (`Ingest`, `Grouping`, `AgentAnswers`, `Domain`, `VigilWire`, `VigilServerWire`, and the readers: `Budget`, `Retrace`, `DebugInfo`,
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
7. **Text parsed back as data.** Rows hold Codable facts; words are rendered only at the edge (a tool's answer, CLI). The only stored text is what a person, an agent or a client wrote. Held by a gate test listing every
   TEXT column against an allow-list of such text.
8. **One report counted twice.** `batches` and, in its service, a report's `dedupe_key` are unique, and
   counts are written in the transaction that inserts what they count, so a conflict means already counted. A run has no
   key of its own: it is told by its batch's id alone, under which an SDK sends it again. Held by the schema and acceptance tests.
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
    is held once, read from its file once it is whole, and it and what its reading makes of it hold `maxBytes` at the most, and no
    report's files are read beside it (5.2). Work is shared rather than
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
    and by `ReaderFuzz`, an executable target the gate runs after the tests: the crafted inputs, then, for the seconds that one-gate.json gives it, random mutations of server/testdata's fixtures (a bit, a byte, a large integer, an inflated
    LEB128, a cut, a repeated run, and in a payload or a mapping a number that ends a decoder, hazard 19), each through the entries the worker and the upload call (a mapping also through
    `symbolicate`, with a report of 64 causes naming it), a new seed each run, with `SWIFT_DETERMINISTIC_HASHING` set so
    one repeats; its watchdog fails the gate when one input takes more processor time than `secondsPerInput` or the process grows past
    `maxResidentBytes` (checked after each input as well), leaving the input; on Linux it caps its own address space
    (`addressSpaceBytes`). The three stand in its main.swift, and the bound of its whole run in one-gate.json, the `stops-after` of the
    step `fuzz`. Some of its inputs are C++ and Swift names, recorded and crafted ones with a part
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
    `throws(QueryRefusal)`, `throws(RegistrationRefusal)`, `throws(AdminRefusal)`, a storage failure a case of the last three), and
    for each type one switch maps each case to its words. It is the surface's `words`, beside the status where the surface
    is HTTP, but for two: an `IngestRefusal`'s and an `UploadRefusal`'s is `APIError.init`, with the status too.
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
    the first: the second call runs the first closure's code with no warning (one filter of a test
    answered the rows of the next; the object file held no code of the second). Held by a swift-syntax check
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
    made one, and a time that a caller sent is read as one. `Int(holding:)`
    (Domain) is the one way: the nearest whole number, held at the Int's ends. Held by the compiler: Domain has
    an initializer of the spelling of Swift's own for a Double, deprecated, of each type of up to 64 bits, which stands
    before Swift's in each file that imports Domain, and the package builds with warnings as errors; and by a check of
    the gate that plants such a conversion to each. A file that does not import Domain is not held: none of those under
    Sources but the harness's has a
    Double to convert.
    SQLite fails a sum that passes an Int64, and the pass that asked it with it: a row a caller's own number is added to stays at
    `maxStoredCount`.
    An acceptance test sends each number of the two schemas, whose fields it reads, at the ends of what its field holds,
    then a look and every query read what was stored.

19. **A JSON that ends its decoder's process.** Foundation's JSONDecoder stops the process, with no error to catch, at some
    long numbers with an exponent where an integer of 64 bits goes, or an enum or a time read as one, on Linux and macOS;
    a Double, a Decimal or an Int32 there is read or refused. And it takes stack for each level that a JSON nests and a type
    follows. A report is stored before it is read, so one such would end each start that reads it again, until it is given
    up (6.2). So whatever a stranger wrote is decoded in one of two ways:
    - A request's body by `OneRPCWire.read`, which refuses such a number, and a JSON nested deeper than it takes, before
      Foundation's decoder has the bytes: OneRPC reads a method's own by it, and vigil a tool's call and an MCP request. The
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
    `read` would refuse, a value nested deeper, or a key of more combining marks in a row, than `read` takes, and a refusal
    would end the process where a report's body or an answer is written, and the pass or the request where a column is. No
    caller brings one about: the types written are vigil's own, their keys the names of fields, and each text of a caller's,
    an attribute's key and an operation's name too, is a value, which may hold any. One JSON alone is written of names that are
    not vigil's: a line of Hummingbird's or NIO's log, whose metadata has their keys, and which is told as
    `journal: line not encoded` where `OneRPCWire.json` refuses it. Held by the gate: a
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
- **The rules of what is a problem** (6.8), each by tests of its own in ServiceTests and StoreTests, and all together by the made
  days (MadeDaysTests), of which the gate runs a shop of a part of the traffic. Four runs are by hand, in the release build,
  after a change to a rule, to the test of chance or to what a look reads. The `…` in each stands for
  `swift test -c release -Xswiftc -enable-testing --package-path server --build-system native --filter`:
  - `VIGIL_MADE_PER_DAY=18000 … madeDaysOpenNoProblemButThoseThatArePlanted`, the whole shop with each fault;
  - `VIGIL_MADE_PER_DAY=18000 VIGIL_MADE_MONTHS=20 … aMonthWithNothingWrongOpensOneProblemAtTheMost`, a month of the whole shop
    for each of so many seeds, as what one look opens by chance is not what a month of them does;
  - `VIGIL_MADE_PER_DAY=18000 VIGIL_MADE_FIXES=10 … aRiseThatIsMendedIsNotBackByChance`, two rises of it for each of so many seeds,
    each mended, and the usual days with their deploys after that (`VIGIL_MADE_DAYS`, 14), as each release that holds a fix is asked of hour by hour;
  - `VIGIL_MADE_PER_DAY=180000 VIGIL_MADE_MONTHS=1 …` of the month's test, for what the looks cost over a store of ten times the traffic.

  Each prints what opened and when, how long the looks took, and the longest transaction of the hour's looks and that of the minute's, on the lines that begin `made`.
- **The API**: GenerateAPITests holds the generated files to the schemas of sdk/swift/Schema, and OneRPC's own tests
  hold its wire format on Linux's and Apple's Foundation and in Kotlin; `Ingest.plan`'s unit tests hold what ingest
  refuses, skips and counts; MacAcceptanceTests (the SDK is Apple's alone) runs the Swift SDK's real queue and
  sender against a harness server of its own: what it stores, what it refuses, and the recorded iPhone payload passed
  through the subscriber's path, a crash whose report names the frames of the fixture dSYM and has the lines before it.
- **The status**: the `status` tool through the CLI and MCP (AcceptanceTests), the words of its lines from values
  (AgentAnswersTests). No page is served, so no test opens a browser, and every test of the server is
  Swift.
- **The servers' SDK**: what it records, holds, masks and sends as unit tests of its package, and its batches against
  the harness server as acceptance tests (a flow's by `aFlowIsStoredWithItsEndItsCallerItsRequestAndItsRule`), which run `TracedServer`: a server as a user's is, with Hummingbird and
  the SDK, a target of server/Package.swift that is no part of vigil. What came of a batch is asked of the tables that
  the method fills, as no agent's answer shows a run yet.
- **A trace end to end** on Linux, AcceptanceTests' `anAppsFailedRequestAndTheServersErrorAreOneTrace`, run when
  `ANDROID_HOME` is set: the Kotlin SDK runs on the JVM, its sources and those of e2e/trace built and run as a module
  of e2e/android's Gradle build, and opens a launch as `Vigil.start` does, but for Android's `Context`, which no JVM
  has. Two operations each make a request to a `TracedServer`, which answers one and fails the other: the app's
  operation, the server's request under it, the work inside that and the error it logged, with the line before it, are read back from the
  tables as one trace, of each, as no answer shows them yet.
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
  `VIGIL_SIMULATOR` names, launches it twice, and reads the counts back: each launch and each operation that ended, the error it logged as a group of its `#fileID` and
  `#function` with the line before it, that crashed no launch, and the lines that the app sent. The gate's `tests-on-macos` step makes that simulator for the
  run and deletes it after (one-gate.json's `simulator`); run by hand with none, the test fails with the command that
  gives it one, and it says on standard output how long each of its stages took; the recorded iPhone payload goes through the SDK's subscriber path in
  `aMetricKitCrashSentByTheSwiftSDKIsReportedWithItsFramesAndLines`. A person checks a real device's crash after each SDK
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
    declarations' keywords) has the same name on both, letter case apart, and both have the severities info, warn,
    error and fatal; and the Swift SDK's queue holds a batch to VigilWire's limit unless a test gives another: each
    argument `batch:` in that SDK is `batchLimitBytes`.
  - The servers' SDK shows a server the declarations of its set-up and of its flows alone, a type's members and what an extension adds to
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
    lines an SDK writes of its own (`vigil.send status=refused`) have the same words in both of the apps'; the servers' SDK writes none,
    as what it threw away is a count.
  - No document gives the value of a constant of the server or the SDKs beside its name: the code alone says it. Nor does the doc comment
    of what an app or a server calls in an SDK give a number, but a version after its system's or tool's name or in code.
  - RUNBOOK.md lists each journal line with its level and fields as the `JournalEvent` types have them, and the
    settings, the port and the unit's values as the binary and deploy/vigil.service do.
  - The hazards of section 7 are numbered from 1, each number once and in order, as the sources and one-gate.json name a
    hazard by its number; the number of one that is gone is left out and given to no other (`goneHazards`).
  - Texts point at what exists: in the root's documents, this file, scripts/, deploy/
    and the whole-line comments of the root Package.swift and of the Swift under server/, sdk/swift and sdk/swift-server, a path under one of the repository's folders is a
    file or folder git lists and a document named in capitals is one of the root's; a test named in a `Tests:` list
    of section 10 is a Swift `@Test` function or a Kotlin test `fun`. A glob, a path with a placeholder and a build
    product name no one file and are not read; what a stage not built yet will make is listed, and leaves the list
    once it exists.

## 9. Not in this server

- Metrics (OpenTelemetry's, swift-metrics', MetricKit's metric payload, none of which has been seen): an operation's
  runs, their ends and their durations are counted of its records.
- OpenTelemetry and OTLP. In the apps it has no report a frame of which vigil can symbolicate (a binary's id and an
  offset), keeps less across launches than the SDKs do, and would bring a dependency the SDKs refuse (5.1). In the
  servers it has no word for how a piece of the business ended and no rule of a flow, and holds no lines for the error that they led to (5.4). A server in another
  language would need OTLP ingest or an SDK of its own, added when one exists.
- A server process's own crash: Swift's backtrace goes to its journal, and no record of it reaches vigil; its
  lines before it do, as any problem's.
- Health checks, outages, jobs and check-ins.
- Any page, any message pushed to a person (a chat bot, mail) and a record of who was told, a scheduled agent, a list
  of what waits on a person: an agent in a session the developer opens is the one reader (1).
- The schedule table, the in-memory symbolication queue and its 503, `pending` copies of reports: the domain rows say
  what is due, and `reports` is the queue.
- The Go server's data, its batch formats and stored formats: the server starts on an empty database and an old
  build's batches are not received. `POST /v1/batches` is answered 400 before any key is read, its body unused, which
  is not support for the old format: an SDK of the Go server drops a batch on 400 alone and sends it again for good
  on any other answer, so the 400 tells the builds still installed to stop (`ingest: old format refused`, a line a
  second at most with how many were answered since the line before).

## 10. Build order

Stages 1 to 26 are built; 27 and 28 are not. A number that is missing was of a stage of whose parts none stands, and is
given to no other. Each stage is gated (`one-gate test`) and committed alone. A stage names the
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

1. **The readers kept.** Take the readers ported from the Go server. Remove Histogram, Counts, ReleaseStep and Verify. Move internal/*/testdata to server/testdata/<package>/, repointing the record scripts, the Swift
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
   the Android SDK's `Api.generated.kt`; `Domain` (Timestamp, the ids) in server/. Tests: `theGeneratedFilesAreWhatTheSchemaGenerates`.
8. **Storage.** OneSQLite, the schema of section 4, `Store` (the only target importing OneSQLite, `WriteTx` and `ReadTx`),
   `Blobs` (bodies under keys that no row names yet, dated keys, a symbol file's new key). Depends on 6, 7. Tests: Store tests on SQLite files of their own;
   the TEXT-column allow-list; the planted `await` inside `Store.write` fails to build;
   `aBatchsBodiesThatCannotAllBeWrittenLeaveNoFile`, `theSymbolFilesThatNoRowNamesAreDeletedAndNoOther`,
   `theSweepLeavesNoEmptyMonthOrYearThatIsOver`.
9. **Ingest and admin.** Hummingbird 2 in the HTTP target alone (held by the gate's import and manifest checks),
   `Outbound` (AsyncHTTPClient), the `Ingest` decision target (a batch's plan, the rate window), `Service` (the calls
   the surfaces make), the `vigil` executable (`init`, `serve`, `project`, `key`, `token`, `version`),
   the apps' batch route through OneRPC's `oneRPCAnswer` (auth, rate limit, body limit, gzip, one transaction a batch, reports waiting), `/health`, the tool table with MCP and the CLI, the tool-call count and
   `tool-calls`. Also `VigilHarness` and `AcceptanceTests`. Depends on 8.
   Tests: `aBurstPastTheRateLimitIsAnswered429`, `anOldSDKsBatchIsAnswered400SoItsBuildDropsIt`,
    `aBatchPastTheBodyLimitIsRefused`, `aBatchIsStoredAtOnceWhileItsProjectsPartOfTheRoomIsFull`,
    `aThirdProjectsBatchIsStoredWhileTwoProjectsBodiesFillTheShare`, `aSteadyUploadOutlastsTheCallsThatFillTheRoom`,
    `wholeBodiesThatWaitForTheWriterGiveWayToNone`, `slowBodiesOfTheGreatestDeclaredLengthLeaveABatchItsRoom`,
    `bodiesOfTheOldFormatInAnyNumberLeaveTheOthersTheirRoom`, `aBodyThatIsCutOffIsANoticeAndNoFailure`,
    `aStopEndsThoughBodiesStall`, `aCallFindsAPlaceWhileSilentConnectionsHoldThemAll`,
    `aCallFindsAPlaceWhileAnswersAreNotTaken`, `aCallFindsAPlaceWhileConnectionsAskOften`,
    `aSlowCallerGetsItsWholeAnswerWhilePlacesAreFree`, `aCallerHasTheIdleTimeoutToTakeItsAnswerIn`,
    `theConnectionsAreLookedOverNoOftenerThanEveryRound`, `theMemoryOfAFloodOfBatchesIsItsShares`,
    `theWriterIsAskedOnceForAllTheCallsOfASecond`, `healthAnswers429WhileAsManyCallsAsMayWaitForTheWriter`,
    `strangersRefusalsAreALineASecond`, `cliMistakesAreAnsweredInTheirWords`,
    `aToolsCallThatIsRedirectedIsFollowedNowhere`, `aSettingServeCannotStartOnIsRefusedNamingItAndItsFix`,
    `aPathWrittenWrongIsRefusedAndNeverMadeAnEmptyDatabase`, `initNamesWhatStandsWhereTheDatabaseIsWanted`,
    `projectCreateNeedsAPublicURLAppsCanReach`, `whatVigilCreatesOnlyItsUserAndGroupRead`,
    `serveDeletesWhatAKilledUploadLeftAtItsStart`, `tokensAreShownOnce`, `everyRouteAnswersTheErrorShape`,
    `aMissingParameterIsRequiredOnEveryPath`, `mcpKeepsNumbersAsWritten`, `everyToolCallIsCounted`,
    `anMCPRequestThatDoesNotReadIsAnsweredWhereItWentWrong`,
    `aRegistrationAtTheLimitIsTakenAndOnePastItIsToldWhatToSend`, `aProjectsAndATokensNameAreLettersDigitsAndHyphens`,
    `aRefusalInTheJournalNamesItsProjectAndItsToken`, `healthAnswers503WhileTheWriterFailsThoughReadersAnswer`,
    `aDatabaseLeverThatIsNoAbsolutePathIsRefused`, `aFloodOfBatchesHasItsLinesUpToTheBoundAndOneThatSumsTheRest`,
    `eachKindOfLineThatACallHasWrittenHasTheBound`, `aStopSaysTheCallsThatNoLineHasSaid`,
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
    `readingsHaveTheirTurnOneAtATimeInTheOrderTheyAsked`, `aQueueOfReportsAndUploadsAreReadInTurns`,
    `aReportOfNoStoredFileWaitsForNoTurnAndAnotherReadsTheFileThatStandsAtItsTurn`,
    `anUploadWaitsNoLongerThanItsBoundAndLeavesNoFile`, `anUploadIsToldOfTheLimitPastItsShareAlone`,
    `anUploadThatWaitedToItsBoundIsToldToComeAgainAndLeavesNothing`,
    `anUploadNearTheLimitIsToldSoInItsAnswerAndInTheJournalAndOneBelowItIsNot`,
    `eachUploadThatFindsNoPlaceHasItsOwnLineUpToTheBound`,
    `anUploadPastTheMostIsToldToComeAgainAndThoseWhoseCallersGoLeaveTheirPlaces`,
    `aStopEndsTheWaitsOfTheUploadsAndStoresTheOneThatIsRead`,
    `anUploadIsOnTheDiskAndNotInMemoryWhileItComes`, `uploadsSentAtOnceTakeTheMemoryOfOne`,
    `readingsAndBatchesTogetherStayWithinTheSumAndGiveTheirMemoryBack`,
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
12. **Grouping and counts.** `Grouping`, the counts and debug ids in the worker's transaction, crashed launches,
    and the `groups` tool. Depends on 11. Tests: `anANRIsAHangGroupedByItsMainThread`,
    `anExitRecordWithAJavaStackIsACrashGroupedByIt`, `aQuestionSaysNoDataAndRefusesWhatIsNotKept`,
    `answersAndRowIdsAreTheSameInTwoProcesses`, `aJavaCrashBeforeItsMappingArrivesIsNoGroupOfItsOwn`,
    `aSymbolFileUnderTheIdOfABinaryTheAppDoesNotShipRenamesNoFrame`,
    `aDiagnosticALaterBuildSendsIsGroupedByItsOwnBuildsBinaries`; with the server's status lines (19),
    `anErrorNoSymbolFileNamesIsAStatusLineForAWeek`; with the admin commands,
    `aBinaryIsDeclaredListedAndUndeclaredByTheAdminAlone`, and the units
    `aCrashInADeclaredSymbollessBinaryIsGroupedByItsNameAndOffsets`,
    `aDeclaredBinaryBesideOneThatLacksItsFileStillMakesNoGroup`.
15. **The sweep.** With its journal lines. Depends on 12. Tests: `eachPageOfTheSweepTakesWholeBatches`,
    `theSweepDeletesAReportPastRetention`, `aBatchIsStoredBetweenTwoPagesOfTheSweep`,
    `aSweepEndedMidwayIsEndedByTheNextPass`, `rowsOfAClockSetBackGoByTheirOwnTime`,
    `workThatRunsLongIsSaidOnceWhileItRunsAndQuickWorkNever`.
17. **The Android SDK** (Linux). The generated `Api.generated.kt` (kotlinx-serialization-json and the serialization
    compiler plugin, the SDK's one dependency; no org.json, no JSON text assembled by hand) and its client over
    HttpURLConnection, `launchStart`, the planted version and build; e2e/android/release.sh registers with `version=`
    and `build=`, read from the APK; the e2e driver is AndroidEndToEndTests'. Depends on 7, 12. Tests: `theLargestRecordsAreABatchUnderTheLimit`, `aJavaStackJoinsTheExitRecordOfItsPid`; the emulator test of section 8,
    `anAndroidAppsRunsAndCrashesAreStoredWithTheirFramesAndLines`.
18. **The Swift SDK** (macOS). The SDK compiles `VigilWire` and calls its generated client, `launchStart` and
    plain JSON; the iOS e2e app (e2e/ios) and its release step are made. Depends on 7, 12. Tests: `swift test` in
    sdk/swift, the real sender to a harness server, the iOS e2e of section 8.
19. **The server's status lines and no page.** What keeps errors from being read or stored, decided by `standingLines` and `backlogLines`, and no
    page. Depends on 15. Tests: `noPageIsServed`, `aHeadIsAnsweredAsItsGetWithoutTheBody`,
    `reportsNobodyReadAreStatusLines`.
20. **The repository's tests in Swift.** What the root Go tests held is checks/'s repository checks
    (section 8): no text marks whose decision a sentence is, a symbol file has one name, texts
    point at what exists (paths, the root's documents, and the tests this section names), every ported Swift file is
    in the notices, the SDKs' dependencies are the allowed list and one surface, no fixture names an account, no
    build file names Sentry; that symbolication runs in process is hazard 5's (a decision target's imports, its
    dependencies, and no program run or network call in its sources), and the server's packages are this section's
    list, held by the manifest check. Depends on the stages before it. Tests: a planted case of each, among
    them `aMarkOfWhoseDecisionASentenceIsIsRefused`, `theOtherNameOfASymbolFileIsRefused`,
    `aDanglingPathDocumentAndTestAreRefused`, `aPortedSwiftFileTheNoticesDoNotNameIsRefused`,
    `theAndroidSDKTakesKotlinsSerializationAlone`, `theSwiftSDKTakesNoPackage`, `aNameOneSDKAloneOffersIsRefused`,
    `aFixtureThatNamesAnAccountIsRefused`, `aBuildFileThatNamesSentryIsRefused`, `aDecisionTargetRunsNoProgram`,
    `aDecisionTargetCallsNoService`, `theServerTakesOnlyThePackagesItsBuildOrderLists`; and the repository as it
    is passes each when the gate runs.
21. **Logged errors.** An error the app logs is a report with its site, grouped as a crash is (5.1, 6.2),
    before the API is frozen, as a field added after it is refused. `Report.loggedError` in the schema; ingest's
    `loggedError` reports; a group's `outcome`; the Swift SDK's `log` with `#fileID`, `#function` and `#line`, the
    Kotlin SDK's with the caller's stack past its own; each sends a site once a launch. Depends on 17, 18, 20. Tests:
    `aLoggedErrorIsGroupedByItsSiteAloneAndEndsNoSession`,
    `aLoggedErrorsJVMSiteIsGroupedByItsRetracedFramesAndLacksItsMapping`,
    `aLoggedErrorsSiteIsPastTheKotlinSDKsFrames`, `aLoggedErrorIsOneExceptionOfItsSeverityWhoseFramesAreItsSite`,
    `aSiteLoggedManyTimesInOneLaunchIsOneErrorWithItsCount`, `anErrorsSiteIsTheCallersStackPastTheSDK`; the two
    end-to-end tests of section 8.
23. **The apps' wire.** `SendBatch` (6.7): the launch, `platform` `ios` and `android`, and `records`; the
    `services` table and `service list`; ingest keys of kind `app` and `server`, each taken for its own platforms.
    The apps' SDKs: `Vigil.operation` with its `traceparent` and `end`. Depends on 21.
    Tests: `anErrorIsInTheTraceOfTheOperationThatRuns`, `anOperationNotEndedIsAFailureAtTheNextStart`,
    `anAppsBatchWithAServerKeyIsRefused`, `aServicesKindIsToldByItsName`; the two end-to-end tests of section 8, each
    also sending an operation.
25. **The servers' SDK.** `VigilServer` in sdk/swift-server, which takes
    `serverSDKPackages` alone (the gate's dependency check holding it to that list, and its gate part on Linux and on macOS) and which a
    server takes by this repository's git URL with the trait `Server`, an app pinning none of those packages: its `LogHandler`, `Tracer` and `Instrument`, a flow's call, the
    bounded in-memory queue and the lines held for an error, the mask, and sends that make no record of their own (5.4). `SendServerBatch`, whose key's kind the path tells before the body is read: services of kind `server`, their processes,
    the registration's `service=`, their runs, and a server's logged errors, whose reports have no launch (`reports.launch_id` takes null) and which
    ingest groups as it stores them. An end-to-end test on Linux: a harness server, a
    Hummingbird server with the SDK, and a request made inside an app SDK's operation (the Kotlin SDK's, on the JVM),
    read back as one trace. Depends on 23. Tests: `anAppsFailedRequestAndTheServersErrorAreOneTrace`,
    `theServerQueueDropsItsOldestPastItsBound`, `theSDKsOwnSendsMakeNoSpanOrLine`,
    `nothingStoredHoldsARequestsQueryOrItsCallersAddress`, `aRequestsLoggedHeadersAreSentWithoutThoseThatSignAUserIn`,
    `aRequestsLoggedHeadersThatAreNoDictionaryAreNotSent`, `nothingStoredHoldsAHeaderThatSignsAUserIn`,
    `aRequestIsNamedByItsMethodAndItsRoute`, `aRequestsOperationIsStoredUnderItsMethodAndItsRoute`,
    `anAppThatTakesThisRepositoryPinsItAlone`, `aServerThatForgotTheTraitIsToldTheLineToWrite`,
    `aTraceGoesOnFromOneServerToTheNext`, `everyRequestOfTenThousandIsCountedOnce`,
    `anErrorHasTheLastTwentyLinesOfItsRequestWhileOthersRunBesideIt`, `theSixthErrorOfASiteInAMinuteIsCounted`,
    `memoryDoesNotFollowWhatAServerRecords`, `whereNothingIsSentForFiveMinutesAnEmptyBatchGoes`,
    `aStopThatWasAskedForIsTheLastRecord`, `aPlainMailAddressAndAPlainPhoneNumberAreMasked`,
    `anOrdersNumberAndALongRunOfDigitsStay`, `noAttributeOfASpanIsSent`, `theNextTryIsAfterTheTimeThatAnAnswerNames`.
26. **The agents' surface compacted.** Every answer as lines under a fields line; three tools read, `status`, `groups` and `report`,
    and RUNBOOK.md's queries the rest; a call's answer bytes counted. Depends on 25.
    Tests: `anAnswerIsOneLineARecordUnderItsFieldsLine`, `clientTextInALineEndsNoFieldAndBeginsNoLine`,
    `theStatusFitsItsBound`, `theReadsThatTheServiceAloneAsksReadNoWholeTable`,
    `aClientsTextEndsNoFieldOfAnyQuerysAnswer`, `anArgumentGivenTwiceIsRefused`, `everyToolCallCountsItsAnswersBytes`,
    `noAnswerBringsBackAnArgumentWholeOrBare`, `howAnAnswerIsReadIsSaidOverMCPAndByTheCLIsHelp`,
    `aToolsDescriptionIsTwoSentencesAtMost`.
27. **The switch.** The first production server of this code, in place of the Go server. Depends on all before it. The Go
    server runs on the box under this project's former name, crashcart (its unit, its user, /var/lib/crashcart and
    its domain): vigil's names differ, so the switch stops and disables the Go server's unit and moves none of its
    files, and going back is starting it again; vigil takes over its domain and port, as the two never run at once.
    - Before it: no scheduled job tells the Go server by a check-in any more, so nothing goes silent at the switch. What
      tells instead is in force: the developer's own daily check of the backups, made from another machine than the one
      they are taken on, and a third machine's, the same day, that this check itself ran, both seen to tell, each by its
      own message; and servers in which a loop that failed ends the server, so that systemd starts it again and its failure
      unit tells.
    - The server starts on an empty database, by RUNBOOK.md's steps, on the developer's word to deploy; the two never
      run side by side. CI and agents take new keys and tokens, apps send only `SendBatch` from their next build,
      their release steps send `service=`, `version=` and `build=`, and the project's servers take `VigilServer`
      and register each release.
    - Before the first app build that sends `SendBatch` goes to review, the API is frozen, since that build stays
      installed for years: `GenerateAPI release` is a step that tagging the SDK runs, and the API.released.txt it writes
      into each folder of sdk/swift/Schema is committed; and `aBatchOfTheKeysInstalledAppsSendIsStillTaken` goes, as
      `GenerateAPI` then refuses every field added to a released method, a `T?` too. From then on a new kind of record is a
      case more of its enum, its server deployed before the SDK that sends it (an older server answers the case 400, and
      the SDK deletes the batch), and any other change is a method of another name or a `v2` beside `v1`. Until then the
      schema changes freely, as no installed app sends it.
    - Tests: `theRunbooksQueriesRunOnADatabaseTheServerMade` (every `sql` block of RUNBOOK.md, run with the sqlite3
      CLI on a database made through the entry points; it fails where the CLI is not installed), and on Linux
      RunbookCommandsTests, which gives the commands of its sections from "A stop" to "Backup" as they stand there.
    - A week after it: Android's launches are compared per release against the exit records of its
      installs, which every process death leaves. Their difference should be the processes still alive or not
      yet reported; a larger one is told to the developer.
28. **Thirty days after the switch.** Depends on 27. `tool-calls` is read; a tool no agent called is removed, and the answers with the most bytes are cut first.
