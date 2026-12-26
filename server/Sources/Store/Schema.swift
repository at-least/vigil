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
    "settings" JSONTEXT NOT NULL,
    "last_batch_at" INTEGER,
    UNIQUE ("project_id", "name")
  )
  """,
  // what the project stored in a day, by which its next batch is stored, when each of its bounds was reached, and how many
  // groups, and rows of `unsymbolicated_minutes` that name files, were made of what came
  """
  CREATE TABLE "project_days" (
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "day" INTEGER NOT NULL,
    "rows" INTEGER NOT NULL,
    "bytes" INTEGER NOT NULL,
    "problems_alone_since" INTEGER,
    "counts_alone_since" INTEGER,
    "new_groups" INTEGER NOT NULL DEFAULT 0,
    "missing_lists" INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY ("project_id", "day")
  )
  """,
  // what a day's batches of the service brought that was stored, a body that is dropped since too, by the service whose rate
  // sampled it, which `status` tells of a full day: `sampled_` what a lower rate would have left out
  """
  CREATE TABLE "service_days" (
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "day" INTEGER NOT NULL,
    "origin_service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "rows" INTEGER NOT NULL,
    "sampled_rows" INTEGER NOT NULL,
    "bytes" INTEGER NOT NULL,
    "sampled_bytes" INTEGER NOT NULL,
    PRIMARY KEY ("service_id", "day", "origin_service_id")
  )
  """,
  """
  CREATE TABLE "releases" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "version" TEXT NOT NULL,
    "build" TEXT NOT NULL,
    "live_at" INTEGER,
    "registered_at" INTEGER,
    "commits" JSONTEXT,
    "app_binaries" JSONTEXT,
    "debug_ids" INTEGER NOT NULL DEFAULT 0,
    "made_day" INTEGER NOT NULL,
    "seen_day" INTEGER NOT NULL,
    UNIQUE ("service_id", "version", "build")
  )
  """,
  // the sweep asks for those that no call named for the kept days, beside every one that did
  """
  CREATE INDEX "releases_unregistered" ON "releases"("seen_day") WHERE \(sql: isUnregistered)
  """,
  // a call that names a new one asks how many were new that day, and `status` of the last two days
  """
  CREATE INDEX "releases_unregistered_by_day" ON "releases"("service_id", "made_day") WHERE \(sql: isUnregistered)
  """,
  // the gaps are read of a service's newest releases that a call named in the kept days, beside every other there ever was, as
  // none of these is swept
  """
  CREATE INDEX "releases_registered" ON "releases"("service_id", "seen_day") WHERE \(sql: isRegisteredOrAServers)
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
  """
  CREATE TABLE "release_installs" (
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "install" INTEGER NOT NULL,
    PRIMARY KEY ("release_id", "install")
  )
  """,
  // a server's processes alone, each once: the host its SDK named. Never swept, as a process may outlive the kept days,
  // and its row is one a start. What stands after `first_seen` a timed batch alone says, and is NULL of a process that sent
  // none: `last_at` is its last sign of life by the server's clock
  """
  CREATE TABLE "instances" (
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "instance" TEXT NOT NULL,
    "host" TEXT NOT NULL,
    "first_seen" INTEGER NOT NULL,
    "release_id" INTEGER REFERENCES "releases"("id") ON DELETE CASCADE,
    "started_at" INTEGER,
    "last_at" INTEGER,
    "stopped_at" INTEGER,
    "counts" INTEGER,
    PRIMARY KEY ("service_id", "instance")
  )
  """,
  """
  CREATE INDEX "instances_by_release" ON "instances"("release_id") WHERE "release_id" IS NOT NULL
  """,
  """
  CREATE TABLE "deploys" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "release_id" INTEGER NOT NULL UNIQUE REFERENCES "releases"("id") ON DELETE CASCADE,
    "at" INTEGER NOT NULL,
    "previous_id" INTEGER REFERENCES "deploys"("id") ON DELETE SET NULL,
    "range" JSONTEXT NOT NULL,
    "verification" JSONTEXT NOT NULL
  )
  """,
  // each second asks for the deploys whose look is due, and the status and the daily pass for those that watch, beside every
  // deploy there ever was, as none is swept
  """
  CREATE INDEX "deploys_watching" ON "deploys"(\(sql: nextLookAt)) WHERE \(sql: isWatching)
  """,
  // a look reads when the deploy after its own was made
  """
  CREATE INDEX "deploys_by_previous" ON "deploys"("previous_id")
  """,
  """
  CREATE TABLE "batches" (
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "batch_id" TEXT NOT NULL,
    "received_at" INTEGER NOT NULL,
    "is_timed" INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY ("project_id", "batch_id")
  )
  """,
  // each page of the sweep asks which of the kept days' rows came first, here and in the tables of what a batch brought
  """
  CREATE INDEX "batches_by_arrival" ON "batches"("received_at")
  """,
  // the sweep takes the ids of timed batches sooner (`timedBatchDays`)
  """
  CREATE INDEX "batches_timed" ON "batches"("received_at") WHERE "is_timed"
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
  // first is no longer kept, so that it is new in no release; `seen_day` is the last day on which an event of it was counted,
  // and `has_hours` whether a row of `group_hours` is of it
  """
  CREATE TABLE "groups" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "fingerprint" TEXT NOT NULL,
    "title" TEXT NOT NULL,
    "outcome" TEXT NOT NULL,
    "first_release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "first_release_is_swept" INTEGER NOT NULL DEFAULT 0,
    "made_at" INTEGER NOT NULL,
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
  // `at` is when it happened by its sender's corrected clock, and what stands after it is of one that a timed batch brought:
  // `logged` an app's error that the worker reads, whose texts no file holds, and `before` the lines that came before it
  """
  CREATE TABLE "reports" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "instance" TEXT NOT NULL,
    "received_at" INTEGER NOT NULL,
    "kind" TEXT NOT NULL,
    "dedupe_key" TEXT NOT NULL,
    "logged_at" INTEGER,
    "trace_id" TEXT,
    "blob_key" TEXT,
    "symbolication" JSONTEXT NOT NULL,
    "next_try_at" INTEGER,
    "is_being_read" INTEGER NOT NULL DEFAULT 0,
    "unended_readings" INTEGER NOT NULL DEFAULT 0,
    "counts" INTEGER NOT NULL,
    "launch_id" INTEGER REFERENCES "batch_launches"("id"),
    "group_id" INTEGER REFERENCES "groups"("id") ON DELETE SET NULL,
    "at" INTEGER,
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
  // the worker counts a group's kept bodies an hour for each report it settles
  """
  CREATE INDEX "reports_by_group" ON "reports"("group_id", "received_at")
  """,
  // a setup item's brief reads a service's newest that made no group, beside every report in one; the row's id, which
  // ends each entry, gives their order
  """
  CREATE INDEX "reports_ungrouped" ON "reports"("service_id") WHERE \(sql: isKeptUngrouped)
  """,
  // the worker counts the bodies that a release's unsymbolicated errors keep in an hour, for each such error it settles
  """
  CREATE INDEX "reports_ungrouped_by_release" ON "reports"("release_id", "received_at")
  WHERE \(sql: isKeptUngrouped)
  """,
  // the status asks for a service's newest whose symbol file could not be read, of which there mostly is none, so the
  // index holds those alone and no other report's JSON is read to find that out
  """
  CREATE INDEX "reports_unreadable" ON "reports"("service_id") WHERE \(sql: hasAnUnreadableFile)
  """,
  """
  CREATE INDEX "reports_by_trace" ON "reports"("trace_id", "service_id") WHERE "trace_id" IS NOT NULL
  """,
  // the sweep deletes a launch once its reports are gone, which SQLite looks for by this
  """
  CREATE INDEX "reports_by_launch" ON "reports"("launch_id") WHERE "launch_id" IS NOT NULL
  """,
  """
  CREATE TABLE "exposure_minutes" (
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "minute" INTEGER NOT NULL,
    "units_sampled" INTEGER NOT NULL,
    "units_estimated" REAL NOT NULL,
    "crashed_sampled" INTEGER NOT NULL,
    "crashed_estimated" REAL NOT NULL,
    PRIMARY KEY ("service_id", "release_id", "minute")
  )
  """,
  // the sweep takes the minutes before its bound release by release, as it does `error_minutes`
  """
  CREATE INDEX "exposure_minutes_by_time" ON "exposure_minutes"("release_id", "minute")
  """,
  """
  CREATE TABLE "error_minutes" (
    "group_id" INTEGER NOT NULL REFERENCES "groups"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "minute" INTEGER NOT NULL,
    "count" INTEGER NOT NULL,
    PRIMARY KEY ("group_id", "release_id", "minute")
  )
  """,
  // a window's errors of a service are read by its releases, as the table's key begins with the group
  """
  CREATE INDEX "error_minutes_by_time" ON "error_minutes"("release_id", "minute")
  """,
  // `missing` holds the first `maxMissingListed` of the files that an error lacked, and how many it did
  """
  CREATE TABLE "unsymbolicated_minutes" (
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "minute" INTEGER NOT NULL,
    "missing" JSONTEXT NOT NULL,
    "count" INTEGER NOT NULL,
    PRIMARY KEY ("release_id", "minute", "missing")
  )
  """,
  """
  CREATE TABLE "group_releases" (
    "group_id" INTEGER NOT NULL REFERENCES "groups"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "events" INTEGER NOT NULL,
    PRIMARY KEY ("group_id", "release_id")
  )
  """,
  """
  CREATE INDEX "group_releases_by_release" ON "group_releases"("release_id")
  """,
  """
  CREATE TABLE "group_installs" (
    "group_id" INTEGER NOT NULL REFERENCES "groups"("id") ON DELETE CASCADE,
    "hour" INTEGER NOT NULL,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "instance" TEXT NOT NULL,
    PRIMARY KEY ("group_id", "hour", "release_id", "instance")
  )
  """,
  // the sweep takes the hours before its bound release by release
  """
  CREATE INDEX "group_installs_by_time" ON "group_installs"("release_id", "hour")
  """,
  // at most `maxShareValues` values of a dimension of a group, and `otherShares`
  """
  CREATE TABLE "group_shares" (
    "group_id" INTEGER NOT NULL REFERENCES "groups"("id") ON DELETE CASCADE,
    "dimension" TEXT NOT NULL,
    "value" TEXT NOT NULL,
    "count" INTEGER NOT NULL,
    PRIMARY KEY ("group_id", "dimension", "value")
  )
  """,
  // `origin_service_id` is the service whose rate sampled it: an app's own, and of a server's
  // the one its trace began at; `counts` is whether its sender was in production, and `problem` whether it failed, passed
  // its budget or is an app's from outside the sample, which sends problems alone
  """
  CREATE TABLE "operations" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "instance" TEXT NOT NULL,
    "trace_id" TEXT NOT NULL,
    "span_id" TEXT NOT NULL,
    "parent_span_id" TEXT,
    "name" TEXT NOT NULL,
    "started_at" INTEGER NOT NULL,
    "received_at" INTEGER NOT NULL,
    "duration_us" INTEGER NOT NULL,
    "outcome" TEXT NOT NULL,
    "reason" TEXT,
    "attributes" JSONTEXT NOT NULL,
    "count" INTEGER NOT NULL,
    "weight" REAL NOT NULL,
    "sampled" INTEGER NOT NULL,
    "origin_service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "is_root" INTEGER NOT NULL,
    "counts" INTEGER NOT NULL,
    "problem" INTEGER NOT NULL,
    UNIQUE ("service_id", "trace_id", "span_id")
  )
  """,
  """
  CREATE INDEX "operations_by_arrival" ON "operations"("received_at")
  """,
  """
  CREATE INDEX "operations_by_release" ON "operations"("release_id")
  """,
  """
  CREATE INDEX "operations_by_origin" ON "operations"("origin_service_id")
  """,
  // a brief reads a name's samples, and `status` the newest names past `maxOperationNames`
  """
  CREATE INDEX "operations_by_name" ON "operations"("service_id", "name")
  """,
  """
  CREATE INDEX "operations_by_trace" ON "operations"("trace_id", "service_id")
  """,
  // the keep rule counts a name's problems of a release and an hour, for each from outside the sample; a brief reads the
  // reasons of a name's failures, and the `operations` tool those of its problems
  """
  CREATE INDEX "operations_problems" ON "operations"("service_id", "name", "release_id", "received_at")
  WHERE "problem" AND "counts"
  """,
  // the names a service's operations are counted under, at most `maxOperationNames`
  """
  CREATE TABLE "operation_names" (
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "name" TEXT NOT NULL,
    PRIMARY KEY ("service_id", "name")
  )
  """,
  // `count`, `failed`, `over_budget` (of those that ended ok) and `durations` (weight by `durationBuckets`' index) are
  // the sampled operations' alone; `problems` is every problem, from outside the sample too. The rows are kept in the
  // key's order, as every read adds up a name's minutes in a window: beside a rowid each would be a page of its own
  """
  CREATE TABLE "operation_minutes" (
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "name" TEXT NOT NULL,
    "minute" INTEGER NOT NULL,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "origin_service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "count" INTEGER NOT NULL,
    "failed" INTEGER NOT NULL,
    "over_budget" INTEGER NOT NULL,
    "durations" JSONTEXT NOT NULL,
    "problems" INTEGER NOT NULL,
    PRIMARY KEY ("service_id", "name", "minute", "release_id", "origin_service_id")
  ) WITHOUT ROWID
  """,
  """
  CREATE INDEX "operation_minutes_by_release" ON "operation_minutes"("release_id")
  """,
  """
  CREATE INDEX "operation_minutes_by_origin" ON "operation_minutes"("origin_service_id")
  """,
  """
  CREATE TABLE "lines" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL REFERENCES "releases"("id") ON DELETE CASCADE,
    "instance" TEXT NOT NULL,
    "at" INTEGER NOT NULL,
    "received_at" INTEGER NOT NULL,
    "severity" TEXT NOT NULL,
    "message" TEXT NOT NULL,
    "attributes" JSONTEXT NOT NULL,
    "trace_id" TEXT,
    "span_id" TEXT,
    "weight" REAL NOT NULL,
    "counts" INTEGER NOT NULL,
    "context_of_report" INTEGER REFERENCES "reports"("id") ON DELETE CASCADE,
    "context_of_operation" INTEGER REFERENCES "operations"("id") ON DELETE CASCADE
  )
  """,
  """
  CREATE INDEX "lines_by_arrival" ON "lines"("received_at")
  """,
  """
  CREATE INDEX "lines_by_release" ON "lines"("release_id")
  """,
  """
  CREATE INDEX "lines_by_time" ON "lines"("service_id", "at")
  """,
  // a service's few errors are read past its many lines of no fault
  """
  CREATE INDEX "lines_by_severity" ON "lines"("service_id", "severity", "at")
  """,
  """
  CREATE INDEX "lines_by_trace" ON "lines"("trace_id", "service_id") WHERE "trace_id" IS NOT NULL
  """,
  // a report's context lines go with its body (`dropBodyAndContext`), and with the report or operation itself
  """
  CREATE INDEX "lines_by_report" ON "lines"("context_of_report") WHERE "context_of_report" IS NOT NULL
  """,
  """
  CREATE INDEX "lines_by_operation" ON "lines"("context_of_operation")
  WHERE "context_of_operation" IS NOT NULL
  """,
  """
  CREATE TABLE "findings" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "project_id" INTEGER NOT NULL REFERENCES "projects"("id") ON DELETE CASCADE,
    "subject" JSONTEXT NOT NULL,
    "state" JSONTEXT NOT NULL,
    "opened_at" INTEGER NOT NULL,
    "evidence" JSONTEXT NOT NULL
  )
  """,
  """
  CREATE INDEX "findings_by_project" ON "findings"("project_id")
  """,
  // the status counts a project's open findings at each session's start, beside every one ever closed
  """
  CREATE INDEX "findings_open" ON "findings"("project_id") WHERE \(sql: isOpen)
  """,
  // a look reads the fixes its deploy may judge, and the status each of them, beside every finding ever closed
  """
  CREATE INDEX "findings_fixed" ON "findings"("id") WHERE \(sql: isFixed)
  """,
  // a look asks for the newest finding of each group it finds a regression of, inside its write, beside every finding
  // ever closed
  """
  CREATE INDEX "findings_by_group" ON "findings"(json_extract("subject", '$.group.id'))
  """,
  """
  CREATE TABLE "finding_log" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "finding_id" INTEGER NOT NULL REFERENCES "findings"("id") ON DELETE CASCADE,
    "at" INTEGER NOT NULL,
    "author" TEXT NOT NULL,
    "entry" JSONTEXT NOT NULL
  )
  """,
  // a look reads the log of each group's verified finding, and of the newest finding of each of its regressions
  // (`hasSettled`), and a brief its finding's own
  """
  CREATE INDEX "finding_log_by_finding" ON "finding_log"("finding_id")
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
  // the names of a service's operations that the timed batches bring: at most `maxRunNames` that production ran or gave a rule
  // (`counts`), as many that debug builds alone did, and `otherRuns`. `rule` is what the code of the process that started at
  // `rule_from` says of a flow
  """
  CREATE TABLE "run_names" (
    "id" INTEGER PRIMARY KEY AUTOINCREMENT,
    "service_id" INTEGER NOT NULL REFERENCES "services"("id") ON DELETE CASCADE,
    "name" TEXT NOT NULL,
    "kind" TEXT NOT NULL,
    "rule" JSONTEXT,
    "rule_from" INTEGER,
    "last_ok_at" INTEGER,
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
  // `release_id` refers to a release without a foreign key, which would want an index of its own on the largest table: a run
  // is swept before its release, which stays until no call has named it for the days that a run is kept, and a project's deletion
  // takes the runs first
  """
  CREATE TABLE "runs" (
    "id" INTEGER PRIMARY KEY,
    "end_id" INTEGER NOT NULL REFERENCES "run_ends"("id") ON DELETE CASCADE,
    "release_id" INTEGER NOT NULL,
    "instance" TEXT NOT NULL,
    "at" INTEGER NOT NULL,
    "duration_us" INTEGER NOT NULL,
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
  CREATE INDEX "runs_by_caller" ON "runs"("caller", "at") WHERE "caller" IS NOT NULL
  """,
  """
  CREATE INDEX "runs_by_subject" ON "runs"("subject", "at") WHERE "subject" IS NOT NULL
  """,
  """
  CREATE INDEX "runs_by_request" ON "runs"("request_id") WHERE "request_id" IS NOT NULL
  """,
  """
  CREATE INDEX "runs_by_trace" ON "runs"("trace_id")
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
  CREATE INDEX "group_hours_by_release" ON "group_hours"("release_id")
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
  // what a project's apps, or its servers, stored in a day by timed batches (`SenderDay`), how many groups they made and how many
  // rows of counts by the hour (`maxNewCountsPerDay`), and when a batch first found those that the runs may make made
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
    "new_counts" INTEGER NOT NULL DEFAULT 0,
    "counts_full_since" INTEGER,
    PRIMARY KEY ("project_id", "day", "sender")
  )
  """,
]
