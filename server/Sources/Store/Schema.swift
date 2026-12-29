import OneSQLite

/// `Symbolication.waiting` as `storedJSON` writes it, a literal in each statement: the queue's partial index serves no
/// query that binds the value.
let waitingLiteral: SQL = "'{\"waiting\":{}}'"

/// A failed read's attempts, as `storedJSON` writes `Symbolication.failed`.
let failedAttempts: SQL = "json_extract(symbolication, '$.failed._0.attempts')"

/// What `PRAGMA user_version` says of a database this code made.
public let schemaVersion = 1

/// The tables of server/SPEC.md section 4, version 1. A column holding a Codable value's JSON is declared JSONTEXT: TEXT
/// affinity, told apart from client text by its declared type.
let schema: [SQL] = [
  """
  CREATE TABLE "projects" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "slug" TEXT NOT NULL UNIQUE
  )
  """,
  """
  CREATE TABLE "ingest_keys" (
    "key" TEXT PRIMARY KEY NOT NULL,
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "kind" TEXT NOT NULL,
    "created_at" INTEGER NOT NULL
  )
  """,
  """
  CREATE TABLE "api_tokens" (
    "name" TEXT PRIMARY KEY NOT NULL,
    "hash" BLOB NOT NULL UNIQUE,
    "scope" TEXT NOT NULL,
    "created_at" INTEGER NOT NULL
  )
  """,
  """
  CREATE TABLE "services" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "name" TEXT NOT NULL,
    "kind" TEXT NOT NULL,
    "last_batch_at" INTEGER,
    UNIQUE ("project_id", "name")
  )
  """,
  """
  CREATE TABLE "releases" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "version" TEXT NOT NULL,
    "build" TEXT NOT NULL,
    "registered_at" INTEGER,
    "commits" JSONTEXT,
    "app_binaries" JSONTEXT,
    "debug_ids" INTEGER NOT NULL DEFAULT 0,
    "made_day" INTEGER NOT NULL,
    "seen_day" INTEGER NOT NULL,
    "live_at" INTEGER,
    UNIQUE ("service_id", "version", "build")
  )
  """,
  // the first installs that launched an app's release in production, while it is not live: `installsOfALiveRelease` at the most
  """
  CREATE TABLE "first_installs" (
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "instance" TEXT NOT NULL,
    PRIMARY KEY ("release_id", "instance")
  ) WITHOUT ROWID
  """,
  // the sweep asks for those that no call named for the kept days, beside every one that did
  """
  CREATE INDEX "releases_unregistered" ON "releases"("seen_day") WHERE \(sql: isUnregistered)
  """,
  // a call that names a new one asks how many were new that day, and `status` of the last two days
  """
  CREATE INDEX "releases_unregistered_by_day" ON "releases"("service_id", "made_day") WHERE \(sql: isUnregistered)
  """,
  // `status` reads what a service's newest releases that a call named in the kept days lack, beside every other there ever was,
  // as none of these is swept
  """
  CREATE INDEX "releases_registered" ON "releases"("service_id", "seen_day") WHERE \(sql: isRegisteredOrAServers)
  """,
  // a share is asked of those that are live, beside any number that a release step registered and nobody runs yet
  """
  CREATE INDEX "releases_live" ON "releases"("service_id", "seen_day") WHERE \(sql: isRegisteredOrAServers) AND live_at IS NOT NULL
  """,
  // a release asks for those whose newest commit it lists, as it holds the fixes that they hold
  """
  CREATE INDEX "releases_by_newest_commit" ON "releases"("service_id", \(sql: newestCommit)) WHERE \(sql: isRegisteredOrAServers)
  """,
  // the debug ids of the app's own a release named: a row each, as every report of a release may name one more, and
  // `releases.debug_ids` says how many there are, so that adding one reads no other
  """
  CREATE TABLE "release_debug_ids" (
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "kind" TEXT NOT NULL,
    "debug_id" TEXT NOT NULL,
    "binary" TEXT,
    PRIMARY KEY ("release_id", "kind", "debug_id")
  ) WITHOUT ROWID
  """,
  // a server's processes alone, each once: the host its SDK named. Never swept, as a process may outlive the kept days,
  // and its row is one a start. `last_at` is its last sign of life by the server's clock, and `is_judged` whether a look has told
  // what became of it since. `life_node` is where its life from `started_at` on stands (`lifeNode`)
  """
  CREATE TABLE "instances" (
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "instance" TEXT NOT NULL,
    "host" TEXT NOT NULL,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "started_at" INTEGER NOT NULL,
    "last_at" INTEGER NOT NULL,
    "stopped_at" INTEGER,
    "counts" INTEGER NOT NULL,
    "is_judged" INTEGER NOT NULL DEFAULT 0,
    "life_node" INTEGER NOT NULL,
    PRIMARY KEY ("service_id", "instance")
  )
  """,
  // the looks ask, a page after the other, for the processes that live, or that fell silent since: every other one was stopped or was told of
  """
  CREATE INDEX "instances_living" ON "instances"("service_id", "instance") WHERE \(sql: isLiving)
  """,
  // what started on a host after a process that fell silent
  """
  CREATE INDEX "instances_by_start" ON "instances"("service_id", "host", "started_at") WHERE "counts"
  """,
  // how long of a time a process of the service lived, read from the one that lived last
  """
  CREATE INDEX "instances_by_life" ON "instances"("service_id", \(sql: livedUntil)) WHERE "counts"
  """,
  // whether any lived past a time, asked of each node that a life may stand under which holds it (`lifeNodes`): of one that is after the time, by the
  // first start there, and of any other, by the last end
  """
  CREATE INDEX "instances_by_node_and_start" ON "instances"("service_id", "life_node", "started_at") WHERE "counts"
  """,
  """
  CREATE INDEX "instances_by_node_and_life" ON "instances"("service_id", "life_node", \(sql: livedUntil)) WHERE "counts"
  """,
  // the first that started after a time, on whichever host
  """
  CREATE INDEX "instances_by_start_on_any_host" ON "instances"("service_id", "started_at") WHERE "counts"
  """,
  """
  CREATE INDEX "instances_by_release" ON "instances"("release_id")
  """,
  """
  CREATE TABLE "batches" (
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "batch_id" TEXT NOT NULL,
    "received_at" INTEGER NOT NULL,
    PRIMARY KEY ("project_id", "batch_id")
  )
  """,
  // the sweep takes the ids that arrived before a time
  """
  CREATE INDEX "batches_by_arrival" ON "batches"("received_at")
  """,
  // what the launch of an app's batch said of where it ran, once for all the reports of the batch, however many: a row a
  // batch that sent reports, and not one a launch
  """
  CREATE TABLE "batch_launches" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "received_at" INTEGER NOT NULL,
    "launch" JSONTEXT NOT NULL
  )
  """,
  """
  CREATE INDEX "batch_launches_by_arrival" ON "batch_launches"("received_at")
  """,
  // a project's deletion takes a service's rows here, and in each table SQLite looks for those that refer to the release or the
  // service it deletes, also where none is left: without an index that begins with the reference it reads the whole table
  """
  CREATE INDEX "batch_launches_by_service" ON "batch_launches"("service_id")
  """,
  """
  CREATE INDEX "batch_launches_by_release" ON "batch_launches"("release_id")
  """,
  // `first_release_id` is the first of the kept releases that met it, and `first_release_is_swept` whether the one that met it
  // first is no longer kept, so that no answer says of the later one that it began there; `seen_day` is the last day on which an event of it was counted,
  // `has_hours` whether a row of `group_hours` is of it, and `is_warning` whether it opens a problem only as its share rises
  """
  CREATE TABLE "groups" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "fingerprint" TEXT NOT NULL,
    "title" TEXT NOT NULL,
    "outcome" TEXT NOT NULL,
    "is_warning" INTEGER NOT NULL,
    "first_release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "first_release_is_swept" INTEGER NOT NULL DEFAULT 0,
    "seen_day" INTEGER NOT NULL,
    "has_hours" INTEGER NOT NULL DEFAULT 0,
    UNIQUE ("service_id", "fingerprint")
  )
  """,
  """
  CREATE INDEX "groups_by_first_release" ON "groups"("first_release_id")
  """,
  // the sweep asks for those that no event was counted of for the kept days, beside every one that had some; one with counts by
  // the hour stays as long as those, and there may be a year's of these, which the sweep then does not go through
  """
  CREATE INDEX "groups_by_day" ON "groups"("has_hours", "seen_day")
  """,
  // `at` is when it happened by its sender's corrected clock, `logged` an app's error that the worker reads, whose texts no file
  // holds, and `before` the lines that came before it
  """
  CREATE TABLE "reports" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "instance" TEXT NOT NULL,
    "received_at" INTEGER NOT NULL,
    "kind" TEXT NOT NULL,
    "dedupe_key" TEXT NOT NULL,
    "trace_id" TEXT,
    "blob_key" TEXT,
    "symbolication" JSONTEXT NOT NULL,
    "next_try_at" INTEGER,
    "is_being_read" INTEGER NOT NULL DEFAULT 0,
    "unended_readings" INTEGER NOT NULL DEFAULT 0,
    "counts" INTEGER NOT NULL,
    "launch_id" INTEGER REFERENCES "batch_launches"("id"),
    "group_id" INTEGER REFERENCES "groups"("id") ON DELETE SET NULL,
    "at" INTEGER NOT NULL,
    "logged" JSONTEXT,
    "span_id" TEXT,
    "request_id" TEXT,
    "attributes" JSONTEXT,
    "before" JSONTEXT,
    UNIQUE ("service_id", "dedupe_key")
  )
  """,
  """
  CREATE INDEX "reports_by_arrival" ON "reports"("received_at")
  """,
  // a batch that brings a phone's kept lines asks when its install sent some last, and how many came that day
  """
  CREATE INDEX "reports_of_kept_lines" ON "reports"("service_id", "received_at") WHERE \(sql: isOfKeptLines)
  """,
  """
  CREATE INDEX "reports_by_release" ON "reports"("release_id")
  """,
  // the queue's partial index: SQLite uses it for a query that names the same literal
  """
  CREATE INDEX "reports_waiting" ON "reports"("id") WHERE symbolication = \(sql: waitingLiteral)
  """,
  // a failed read's next try is a column of its own, written with the symbolication by `setSymbolication`, so the
  // queue's query reads this index and parses no report's JSON
  """
  CREATE INDEX "reports_failed" ON "reports"("id") WHERE "next_try_at" IS NOT NULL
  """,
  // a start asks for the reading that the vigil before it did not end, beside every report kept
  """
  CREATE INDEX "reports_being_read" ON "reports"("id") WHERE "is_being_read"
  """,
  // a group's newest are read by when they happened
  """
  CREATE INDEX "reports_by_group" ON "reports"("group_id", "at")
  """,
  // `status` counts a service's errors that lack a symbol file, beside every report kept, whose JSON it does not read
  """
  CREATE INDEX "reports_lacking_a_file" ON "reports"("service_id", "received_at") WHERE \(sql: isAnErrorLackingAFile)
  """,
  // RUNBOOK.md's query of a trace asks by it, and a rule asks which groups a service's errors of a trace are of, each once
  """
  CREATE INDEX "reports_by_trace" ON "reports"("trace_id", "service_id", "group_id") WHERE "trace_id" IS NOT NULL
  """,
  // the sweep deletes a launch once its reports are gone, which SQLite looks for by this
  """
  CREATE INDEX "reports_by_launch" ON "reports"("launch_id") WHERE "launch_id" IS NOT NULL
  """,
  """
  CREATE TABLE "symbol_files" (
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "debug_id" TEXT NOT NULL,
    "kind" TEXT NOT NULL,
    "blob_key" TEXT NOT NULL,
    "uploaded_at" INTEGER NOT NULL,
    PRIMARY KEY ("project_id", "kind", "debug_id")
  )
  """,
  // an upload asks of each file it took an id from, and a start of each file on the disk, whether a row names it
  """
  CREATE INDEX "symbol_files_by_blob_key" ON "symbol_files"("blob_key")
  """,
  """
  CREATE TABLE "tool_days" (
    "day" INTEGER NOT NULL,
    "tool" TEXT NOT NULL,
    "token" TEXT NOT NULL,
    "calls" INTEGER NOT NULL,
    "bytes" INTEGER NOT NULL,
    PRIMARY KEY ("day", "tool", "token")
  )
  """,
  """
  CREATE TABLE "symbolless_binaries" (
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "name" TEXT NOT NULL,
    "reason" TEXT NOT NULL,
    "declared_at" INTEGER NOT NULL,
    PRIMARY KEY ("project_id", "name")
  )
  """,
  // the names of a service's operations that the batches bring: at most `maxRunNames` that production ran or gave a rule
  // (`counts`), as many that debug builds alone did, and `otherRuns`. `rule` is what the code of the process that started at
  // `rule_from` says of a flow, and `silent_from` since when a rule says how long it may be silent
  """
  CREATE TABLE "run_names" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "name" TEXT NOT NULL,
    "kind" TEXT NOT NULL,
    "rule" JSONTEXT,
    "rule_from" INTEGER,
    "last_ok_at" INTEGER,
    "silent_from" INTEGER,
    "counts" INTEGER NOT NULL,
    UNIQUE ("service_id", "name")
  )
  """,
  // each way in which a name ended: its part and its word are empty where it has none, as a unique key takes each NULL for
  // another. `counts` is as a name's
  """
  CREATE TABLE "run_ends" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "name_id" INTEGER NOT NULL REFERENCES "run_names"("id") ON DELETE CASCADE,
    "part" TEXT NOT NULL,
    "outcome" TEXT NOT NULL,
    "word" TEXT NOT NULL,
    "counts" INTEGER NOT NULL,
    UNIQUE ("name_id", "part", "outcome", "word")
  )
  """,
  // whether an awaited run was followed asks for the ends that its follower came to in production, beside as many that debug builds alone made
  """
  CREATE INDEX "run_ends_that_count" ON "run_ends"("name_id", "outcome") WHERE "counts"
  """,
  // an id is never given again, as the minute's look goes on after the last that it looked at (`looks`).
  // `service_id` is its name's, held here too as a rule asks a trace for a service's runs alone, beside any number of others'.
  // `release_id` refers to a release without a foreign key, and `service_id` to a service, as each would want an index of its own on
  // the largest table: a run is swept before its release, which stays until no call has named it for the days that a run is kept, and a project's deletion
  // takes the runs first.
  // `ok_duration_bucket` is the place in `durationBuckets` of a run that ended `ok`, and null of any other, whose duration no rise asks for
  """
  CREATE TABLE "runs" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "end_id" INTEGER NOT NULL REFERENCES "run_ends"("id") ON DELETE CASCADE,
    "service_id" INTEGER NOT NULL,
    "release_id" INTEGER NOT NULL,
    "instance" TEXT NOT NULL,
    "at" INTEGER NOT NULL,
    "duration_us" INTEGER NOT NULL,
    "ok_duration_bucket" INTEGER,
    "database_us" INTEGER NOT NULL,
    "outside_us" INTEGER NOT NULL,
    "calls" JSONTEXT,
    "detail" TEXT,
    "caller" TEXT,
    "subject" TEXT,
    "request_id" TEXT,
    "trace_id" BLOB NOT NULL,
    "span_id" BLOB NOT NULL,
    "parent_span_id" BLOB,
    "before" JSONTEXT,
    "counts" INTEGER NOT NULL
  )
  """,
  """
  CREATE INDEX "runs_by_time" ON "runs"("at")
  """,
  """
  CREATE INDEX "runs_by_end" ON "runs"("end_id", "at")
  """,
  """
  CREATE INDEX "runs_by_trace" ON "runs"("trace_id", "service_id", "counts")
  """,
  // a rise asks for the newest runs of an end in each release that it is counted in, and a slowness for those of an `ok` in each bucket past a
  // p95, so that no question reads the fast ones, which are the most
  """
  CREATE INDEX "runs_by_end_release_and_bucket" ON "runs"("end_id", "release_id", "ok_duration_bucket", "at") WHERE counts
  """,
  // a refusal asks how often its caller had it lately in production
  """
  CREATE INDEX "runs_refused_by_caller" ON "runs"("caller", "end_id", "at") WHERE \(sql: countsForACaller)
  """,
  // a flow that is to be followed asks for a run of its subject that came to an `ok` of the other flow, beside any number that did not
  """
  CREATE INDEX "runs_by_subject" ON "runs"("subject", "end_id", "at") WHERE \(sql: countsForASubject)
  """,
  // counts by the hour in which a thing happened. Once a day is older than `keptDays` its first hour's row holds the whole of it
  """
  CREATE TABLE "run_hours" (
    "end_id" INTEGER NOT NULL REFERENCES "run_ends"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "hour" INTEGER NOT NULL,
    "runs" INTEGER NOT NULL,
    "durations" JSONTEXT NOT NULL,
    PRIMARY KEY ("end_id", "release_id", "hour")
  ) WITHOUT ROWID
  """,
  """
  CREATE INDEX "run_hours_by_release" ON "run_hours"("release_id")
  """,
  // the sweep adds the first hours before its bound to their days', and takes the days before a later one, beside every other
  """
  CREATE INDEX "run_hours_of_no_day" ON "run_hours"("hour", "end_id", "release_id") WHERE \(sql: isNoDays)
  """,
  """
  CREATE INDEX "run_hours_of_a_day" ON "run_hours"("hour") WHERE \(sql: isADays)
  """,
  """
  CREATE TABLE "group_hours" (
    "group_id" INTEGER NOT NULL REFERENCES "groups"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "hour" INTEGER NOT NULL,
    "events" INTEGER NOT NULL,
    PRIMARY KEY ("group_id", "release_id", "hour")
  ) WITHOUT ROWID
  """,
  """
  CREATE INDEX "group_hours_by_release" ON "group_hours"("release_id", "hour")
  """,
  """
  CREATE INDEX "group_hours_of_no_day" ON "group_hours"("hour", "group_id", "release_id") WHERE \(sql: isNoDays)
  """,
  """
  CREATE INDEX "group_hours_of_a_day" ON "group_hours"("hour") WHERE \(sql: isADays)
  """,
  """
  CREATE TABLE "launch_hours" (
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "hour" INTEGER NOT NULL,
    "launches" INTEGER NOT NULL,
    "crashed" INTEGER NOT NULL,
    PRIMARY KEY ("release_id", "hour")
  ) WITHOUT ROWID
  """,
  """
  CREATE INDEX "launch_hours_of_no_day" ON "launch_hours"("hour", "release_id") WHERE \(sql: isNoDays)
  """,
  """
  CREATE INDEX "launch_hours_of_a_day" ON "launch_hours"("hour") WHERE \(sql: isADays)
  """,
  // what a project's apps, or its servers, stored in a day by batches (`SenderDay`), how many groups they made and how many
  // rows of counts by the hour (`maxNewCountsPerDay`), and when a batch first found those that the runs may make made; and how many
  // problems the apps opened, and when one more was first left out (`maxNewAppProblemsPerDay`)
  """
  CREATE TABLE "sender_days" (
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "day" INTEGER NOT NULL,
    "sender" TEXT NOT NULL,
    "rows" INTEGER NOT NULL,
    "bytes" INTEGER NOT NULL,
    "problems_alone_since" INTEGER,
    "counts_alone_since" INTEGER,
    "new_groups" INTEGER NOT NULL DEFAULT 0,
    "new_problems" INTEGER NOT NULL DEFAULT 0,
    "problems_full_since" INTEGER,
    "new_counts" INTEGER NOT NULL DEFAULT 0,
    "counts_full_since" INTEGER,
    PRIMARY KEY ("project_id", "day", "sender")
  )
  """,
  // a cause has one row for good (server/SPEC.md 6.8). `title` tells what it is of where the group or the name is gone. `rules` are
  // those that found it since it was opened last, the one that opened it first, `found` how often a rule did that counts what it finds, since `found_from`,
  // and `found_at` when one did last
  """
  CREATE TABLE "problems" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "cause" JSONTEXT NOT NULL,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "release_id" INTEGER REFERENCES "releases"("id") ON DELETE SET NULL,
    "group_id" INTEGER REFERENCES "groups"("id") ON DELETE SET NULL,
    "name_id" INTEGER REFERENCES "run_names"("id") ON DELETE SET NULL,
    "title" TEXT NOT NULL,
    "rules" JSONTEXT NOT NULL,
    "facts" JSONTEXT NOT NULL,
    "opened_at" INTEGER NOT NULL,
    "state" TEXT NOT NULL,
    "state_since" INTEGER NOT NULL,
    "mark" JSONTEXT,
    "found" INTEGER NOT NULL,
    "found_from" INTEGER NOT NULL,
    "found_at" INTEGER NOT NULL,
    UNIQUE ("project_id", "cause")
  )
  """,
  """
  CREATE INDEX "problems_by_service" ON "problems"("service_id")
  """,
  """
  CREATE INDEX "problems_by_release" ON "problems"("release_id")
  """,
  // an error asks of each group of its trace whether it has a problem, and the sweep of each group and name that would go
  """
  CREATE INDEX "problems_by_group" ON "problems"("group_id")
  """,
  """
  CREATE INDEX "problems_by_name" ON "problems"("name_id")
  """,
  // the hourly look asks for those that somebody marked, and each registration whether there is one, beside every one there ever was
  """
  CREATE INDEX "problems_marked" ON "problems"("service_id", "id") WHERE "mark" IS NOT NULL
  """,
  // a new release asks for those that a commit of its own fixes
  """
  CREATE INDEX "problems_by_fix" ON "problems"("service_id", \(sql: commitOfTheFix)) WHERE "mark" IS NOT NULL
  """,
  // each change of a problem, written with it. `who` is NULL of vigil's own
  """
  CREATE TABLE "problem_log" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "problem_id" INTEGER NOT NULL REFERENCES "problems"("id") ON DELETE CASCADE,
    "at" INTEGER NOT NULL,
    "who" TEXT,
    "change" JSONTEXT NOT NULL
  )
  """,
  """
  CREATE INDEX "problem_log_by_problem" ON "problem_log"("problem_id", "id")
  """,
  // each commit that a problem of the service was ever marked fixed by. It stays as the mark goes, whose log has it for good too: which releases hold
  // a commit is no fact of the mark, so none that goes has their rows to delete, of which there are any number
  """
  CREATE TABLE "fixes" (
    "id" INTEGER PRIMARY KEY,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "commit_sha" TEXT NOT NULL,
    UNIQUE ("service_id", "commit_sha")
  )
  """,
  // the releases that hold a fix: written as a problem is marked with it and as a release is registered, so that no look reads the commits of any
  """
  CREATE TABLE "fix_releases" (
    "fix_id" INTEGER NOT NULL REFERENCES "fixes"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    PRIMARY KEY ("fix_id", "release_id")
  ) WITHOUT ROWID
  """,
  """
  CREATE INDEX "fix_releases_by_release" ON "fix_releases"("release_id")
  """,
  // the one row of what the looks have done: up to which run the minute's has looked, up to which it does next and since when it
  // knows that one, and when each was made last
  """
  CREATE TABLE "looks" (
    "id" INTEGER PRIMARY KEY CHECK ("id" = 1),
    "minute_at" INTEGER NOT NULL,
    "runs_through" INTEGER NOT NULL,
    "runs_next" INTEGER NOT NULL,
    "runs_next_at" INTEGER NOT NULL,
    "hour_at" INTEGER
  )
  """,
  // when vigil could not hear the servers of a project, NULL for those of every one
  """
  CREATE TABLE "absences" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "project_id" INTEGER REFERENCES "projects"("id") ON DELETE CASCADE,
    "from_at" INTEGER NOT NULL,
    "to_at" INTEGER NOT NULL
  )
  """,
  """
  CREATE INDEX "absences_by_end" ON "absences"("project_id", "to_at")
  """,
  // when no process of a server's service sent, as a look tells of one that was killed or fell silent: from the last sign of any on, until
  // the next one started or sent again, NULL while none did
  """
  CREATE TABLE "silences" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "from_at" INTEGER NOT NULL,
    "to_at" INTEGER
  )
  """,
  """
  CREATE INDEX "silences_by_start" ON "silences"("service_id", "from_at")
  """,
  // each batch of a server's ends those that go on
  """
  CREATE INDEX "silences_going_on" ON "silences"("service_id") WHERE "to_at" IS NULL
  """,
  // an `ok` run whose flow's rule wants an `ok` of another flow after it, until it is known whether that came
  """
  CREATE TABLE "awaited" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "name_id" INTEGER NOT NULL REFERENCES "run_names"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "flow" TEXT NOT NULL,
    "subject" TEXT NOT NULL,
    "at" INTEGER NOT NULL,
    "within_seconds" INTEGER NOT NULL,
    "due_at" INTEGER NOT NULL
  )
  """,
  """
  CREATE INDEX "awaited_by_name" ON "awaited"("name_id")
  """,
  """
  CREATE INDEX "awaited_by_release" ON "awaited"("release_id")
  """,
  """
  CREATE INDEX "awaited_by_time" ON "awaited"("due_at")
  """,
]

/// A process that lives as far as is known, or that fell silent and no look has told of yet. The partial index
/// `instances_living` says it in the same words.
let isLiving: SQL = "stopped_at IS NULL AND counts AND NOT is_judged"

/// Until when a process lived as far as is known: its last sign, or its stop where a batch of it came later. One that says that it stopped
/// before it started, by a clock that was set back, lived at its start alone: no life is of less than nothing. The indexes `instances_by_life` and
/// `instances_by_node_and_life` say it in the same words.
let livedUntil: SQL = "MAX(started_at, MIN(last_at, COALESCE(stopped_at, last_at)))"

/// A run of production of which its caller is known. The partial index `runs_refused_by_caller` says it in the same words.
let countsForACaller: SQL = "caller IS NOT NULL AND counts"
/// A run of production that has a subject. The partial index `runs_by_subject` says it in the same words.
let countsForASubject: SQL = "subject IS NOT NULL AND counts"
