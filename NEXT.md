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
2. **A thing to do is a problem, one for each cause.** A verdict on each deploy, findings and a pass a day told one
   fault in several places.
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

`SendBatch`, the apps', stands in `sdk/swift/Schema/v1`, and `SendServerBatch`, the servers', in `sdk/swift/Schema/server-v1`; every SDK
sends by its own (server/SPEC.md 5.1 and 5.4). `SendRecords`, `GetSettings`, `SendServerRecords` and `GetServerSettings`, which no
SDK of today calls, go with all types that they alone hold.

What the server does with them, and why, is server/SPEC.md 6.7.

## The tables

The server has the tables that the two methods fill (server/Sources/Store/Schema.swift; server/SPEC.md 6.7 says why). No
database of this schema holds anybody's data yet, so no migration is written: the schema is changed where it stands, and a new
table has a name that none of today's has, as both stand until today's methods go.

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
| `silent` | a process sent nothing for 15 minutes and never said `stopped`; a flow passed its `longestSilenceSeconds`; a run was not followed as its rule says |

A fix is marked with a commit. Counted from then on are the runs of releases that hold it, and no others, as old versions
of an app go on for months. It is `gone` when the test shows a fall and the share is under a fifth; it is `back` when it is met
again in such a release; it is `quiet` after 30 days with none and too few runs to tell. A dismissed one opens again at twice
the rate at which it was dismissed.

## The order

By the numbers of the plan; 0 and 1 are mends of parts that stay, and 2, the apps' SDKs, and the servers' SDK of 3 are built. Each stage takes out what it makes
needless.

- **3.** Today's methods, settings, sampling and the tables of both go.
- **4.** What opens a problem, and a fix; and when a release of an app is live, decided of what comes by the new method, as these
  rules are the first to ask it. An app's key is in every copy of the app, so anyone makes up installs of any version, but no
  registration, which takes a `ci` token; and a tester's launch says `production` as a user's does (server/SPEC.md 6.1). A
  release that is live needs both, then, and more than one install, as the developer's own device runs a build before it is out.
- **5.** The five words `problems`, `problem`, `operations`, `show`, `mark`. Today's tools and MCP go.
- **6.** The sweep and a project's deletion for `problems`, the copy and the restore. What served a lost database goes.
- **7.** server/SPEC.md and RUNBOOK.md say what stands, and this file is gone.
