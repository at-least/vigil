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
   there is no rate, weight, estimate, budget, nor a setting that a phone or a server fetches. Each run of an operation is kept
   as a row for some days, and counted by the hour.
2. **An operation of an app ends as `ok`, `refused` or `failed`, with a word, as a server's flow does** (server/SPEC.md 5.4).
3. **An app's lines are sent before a problem, and where the person writes to support**, and no others.
4. **One command, `vigil`, is the agents' way in; MCP goes.** One way in is less to hold than two, and a command costs an
   agent nothing until it is run.
5. **A lost database is an error:** vigil ends, and the last copy goes back (server/SPEC.md section 4).
6. **The door stays**, with its bounds on slow and unended bodies: a proxy that took bodies whole would hold a flood in its
   own memory, beside every other site that it serves.
7. **Symbol files are read on the server**, one at a time in one bound of memory. Read where a build is made, they would ask
    for a program on every such machine, for a table format with versions, and for each build's archive at every mended reader.

## The records on the wire

`SendBatch`, the apps', stands in `sdk/swift/Schema/v1`, and `SendServerBatch`, the servers', in `sdk/swift/Schema/server-v1`; every SDK
sends by its own (server/SPEC.md 5.1 and 5.4).

What the server does with them, and why, is server/SPEC.md 6.7.

## The tables

The server has the tables that the two methods fill (server/Sources/Store/Schema.swift; server/SPEC.md 6.7 says why). No
database of this schema holds anybody's data yet, so no migration is written: the schema is changed where it stands.

| Table | What becomes of it |
|---|---|
| `releases` | each commit gets its subject line; one that a symbol file names stays as long as that does |
| `runs` | an index by the request's id, with the statement that first asks by it |

- **An answer says where `(other)` stands in it**, and that a day stored counts alone.
- **How many people** a problem touched is counted of the rows (`caller`, `instance`), so of the last 30 days.

## The order

By the numbers of the plan; what comes before 5 is built, what opens a problem and what becomes of one among it (server/SPEC.md 6.8). Each stage takes out what it makes needless.

- **5.** The five words `problems`, `problem`, `operations`, `show`, `mark`. The tools `status`, `groups` and `report` go, and MCP.
- **6.** The copy and the restore. What served a lost database is gone.
- **7.** server/SPEC.md and RUNBOOK.md say what stands, and this file is gone.
