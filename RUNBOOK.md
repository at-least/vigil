# Runbook

For agents operating a vigil server. The server is server/'s, built from server/SPEC.md. What is checked from here
is in deploy/, scripts/ and checks/; what lives on the box alone is marked *unchecked from here* and must be verified there
before relying on it.

## The deployment

- **The box** is the one machine vigil runs on: Debian 13, systemd, Caddy in front, SQLite and the bodies' files in
  /var/lib/vigil. No Docker: vigil is one binary; its unit is deploy/vigil.service.
- The names here are examples: the box is vigil.example.com, the service's user `vigil`, the binary
  /opt/vigil/bin/vigil and the settings file /etc/vigil/vigil.env. A box with others puts its own in
  their place in every command here, and tells the unit of them in a drop-in (Install step 3).

```
Caddy :443 ─► vigil 127.0.0.1:9003 ─┬─► SQLite /var/lib/vigil/vigil.db
   (vigil.service)                  └─► files /var/lib/vigil/blobs/
```

- vigil serves no page and tells no one by itself: an agent in a Claude Code session the developer opens pulls
  from it, `vigil status` first.

## Install

### 1. What the box needs

From the checkout the binary is built in:

```
ssh root@vigil.example.com apt-get install --no-install-recommends --no-upgrade $(debian/section.sh run server)
```

`--no-upgrade` leaves an installed package as it is: a newer one would restart the box's other services that use it.
debian/packages.txt says why each package is there: the run section is what the binary loads or reads (the release
check holds the binary to it), the server section what this runbook's commands use. Swift's runtime is inside the
binary.

Memory: 4 GiB free for vigil, beside what the box's other services take, read a crash and an upload at once whatever
their sizes. A symbol file is read whole for each report that names it, and let go with it. A report with a mapping of
65 MB takes some 200 MiB while it is read, the file itself counted, and one with a native file of 156 MB some 800 MiB.
The most is `maxBytes` (server/Sources/Budget/WorkBudget.swift), 1.5 GiB, for the files of the one report read at a time with what
is made of them, and as much again for each symbol file being uploaded, its body counted; uploads sent at once are not
bounded in number, so a release step sends its files one after another. A box with less serves until a file needs it. Then Linux kills
vigil, and `journalctl -u vigil` has systemd's `Failed with result 'oom-kill'`; systemd starts it again after 2 s, and it
reads the same report again, as nothing of it was stored. Where the starts come close enough together
(`StartLimitBurst` of them in `StartLimitIntervalSec`, deploy/vigil.service), systemd gives up (`Start request repeated too
quickly`) and vigil stays down. Where a read takes longer than that before it is killed, vigil is started again without
end: the journal has `oom-kill` again and again and no `worker:` line of that report between them, `systemctl show vigil -p
NRestarts` counts up, and `status` says reports are waiting. Either way give the box more memory or swap, then
`systemctl reset-failed vigil && systemctl restart vigil`.

On the box, as root, once: the service's user, and the folders of the binary and the settings, both root's.

```
useradd --system --user-group --home-dir /nonexistent --no-create-home --shell /usr/sbin/nologin vigil
install -d -o root -g root -m 0755 /opt/vigil /opt/vigil/bin
install -d -o root -g root -m 0700 /etc/vigil
```

The user has no home, as a program reads files of its user's home before anything else (`sqlite3` its `.sqliterc`, whose
`.shell` lines it runs, with `-safe` too): in a home the service writes, /var/lib/vigil, whoever took over the service
could leave a command there for the next `sudo -u vigil` or `runuser -u vigil`, which runs outside the unit's sandbox.

### 2. The binary (built in a checkout on a Debian 13 machine)

The builder is Debian 13 as the box is: the binary takes the builder's glibc, so it is built on no other system.

```
one-gate test --all
# builds bin/vigil-linux-amd64, starts it once here and once alone in bare Debian 13
swift run --package-path checks --build-system native ReleaseSmoke --in-debian
scp bin/vigil-linux-amd64 root@vigil.example.com:/opt/vigil/bin/vigil.new
ssh root@vigil.example.com 'chown root:root /opt/vigil/bin/vigil.new && chmod 0755 /opt/vigil/bin/vigil.new && mv /opt/vigil/bin/vigil.new /opt/vigil/bin/vigil'
```

- `ReleaseSmoke --in-debian` is required before the copy: `one-gate test` builds the debug configuration alone. It refuses a
  binary that loads a library of a package step 1 does not install, needs a glibc newer than Debian 13's, or whose
  `vigil version` is not the checkout's commit.
- The binary and its folder stay root's, as root runs it at each upgrade: were they the service's user's, whoever took
  over that user would be root by the next one.
- Copy to `.new` and move it into place: Linux refuses to write a running executable, and scp fails with
  `dest open …: Failure`.
- bin/vigil-linux-amd64.unstripped is the same build with its symbols: keep it on the builder, to name
  the addresses of a crash of that version.

### 3. The unit

```
scp deploy/vigil.service root@vigil.example.com:/etc/systemd/system/
scp deploy/vigil-admin root@vigil.example.com:/usr/local/sbin/
ssh root@vigil.example.com systemctl daemon-reload
```

Copy both again with any upgrade that changes them, then `systemctl daemon-reload`.

A box whose user, settings file or binary is another, or that wants more of systemd, says so in a drop-in, never in a
changed copy of the unit: an upgrade's copy would take the change away. It is
/etc/systemd/system/vigil.service.d/<any name>.conf, there before the unit is copied, and the lines that are empty
take the unit's own value away (without them systemd reads both settings files, and refuses a second `ExecStart=`):

```
[Unit]
OnFailure=<a unit of the box's own that tells someone; without one a failure reaches only the journal>

[Service]
User=<user>
Group=<group>
EnvironmentFile=
EnvironmentFile=<settings file>
ExecStart=
ExecStart=<binary> serve
```

`vigil-admin` takes the user and group, the settings file, the binary and the state directory with its mode from the
unit as systemd has it, so they are written in the drop-in alone. `systemctl cat vigil` prints the unit with its drop-ins.

### 4. Settings: /etc/vigil/vigil.env (root, 0600)

```
DATABASE_PATH=/var/lib/vigil/vigil.db
PUBLIC_URL=https://vigil.example.com
```

- *Unchecked from here*: the box's Caddyfile forwards vigil.example.com to 127.0.0.1:9003.
- A proxy in front of vigil may take smaller bodies than vigil does, and then answers a large symbol file with a 413
  before vigil has seen it: curl prints the proxy's page, and the journal says nothing. Cloudflare's limit is 100 MB on
  its Free and Pro plans, 200 MB on Business
  (https://developers.cloudflare.com/support/troubleshooting/http-status-codes/4xx-client-error/error-413/). vigil's own
  refusal is a 400 that names its limit. A machine that has ssh to the box sends the file past the proxy: while `ssh -N
  -o ExitOnForwardFailure=yes -L 9003:127.0.0.1:9003 root@vigil.example.com` runs there, the call that `project create`
  printed goes to `http://127.0.0.1:9003/api/v1/symbols?project=<project>`. Where the proxy hides the box's address, ssh
  is given that address and not the name.
- Optional: `BLOB_DIR` (default blobs/ beside the database; elsewhere it needs `ReadWritePaths=` in step 3's drop-in),
  `LISTEN_ADDR` (default 127.0.0.1:9003), `LOG_LEVEL` (the libraries' records: trace, debug, info, notice, warning,
  error or critical; default notice).
- Never `CLOCK_FILE`, `WORKER_OFF` or `DATABASE_FAILS_WHILE`: they are the tests' levers,
  and serve writes `serve: test levers set` (warning) when one is set.
- A setting vigil cannot work with stops the start with one line on stderr, exit 2:
  `journalctl -u vigil | grep 'vigil: '` names the setting, its value and the fix.

### 5. Start

```
vigil-admin init                               # once: the database and blobs/
systemctl enable --now vigil
curl -fsS http://127.0.0.1:9003/health            # ok, 0 reports waiting
journalctl -u vigil -o cat | tail
```

vigil-admin's run makes /var/lib/vigil (0750), as the unit does; `init` makes the SQLite file there (0640), its schema,
and blobs/. No other command makes them: every command that opens the database refuses a `DATABASE_PATH` where no
database is, or a `BLOB_DIR` that does not exist, so a path written wrong in vigil.env never starts an empty database.
Every command that opens the database, and `init`, refuses a path where the database's file is missing and its -wal or
-journal, with bytes in it, is still there. Every such command but `init` refuses an emptied file beside such a -wal in
the same words, and `init` refuses any path that holds a file. Nothing is changed, and the refusal says how they are put
back or away; what is done first where a vigil still runs is "A log without its database".
The journal of a first start, each line one JSON object:

```
{"batches":0,"days":0,"level":"info","lines":0,"minutes":0,"msg":"sweep","operations":0,"reports":0,"time":"2026-12-11T10:18:29.172Z"}
{"level":"info","msg":"serve: caught up","time":"2026-12-11T10:18:29.173Z"}
{"host":"127.0.0.1","level":"info","msg":"serve: listening","port":9003,"time":"2026-12-11T10:18:29.220Z","version":"03fc2c40"}
```

`version` is the commit the binary was built from, as `vigil version` prints it.

### 6. Seed

`vigil-admin <command>` (as root) runs the CLI with the service's settings and user; `vigil-admin help`
lists the commands. A project's and a token's name is a lower-case letter, then lower-case letters, digits and
hyphens, at most `maxNameLength`; no token is named `vigil`, the author of what vigil itself writes in a finding's log.

```
vigil-admin project create shop                   # prints its app key, the SDKs' calls, CI's two curl calls and a server's deploy step's
vigil-admin key create shop --kind server         # a server's key, for its environment; key list prints the configuration that reads it
vigil-admin token create shop-ci --scope ci       # the release steps: an app's registers service=ios or android, a server's deploy step its server's name
vigil-admin token create claude                   # agents: VIGIL_TOKEN, and MCP
```

A project is one codebase: its iOS and Android apps are its services `ios` and `android`, and each of its servers is one
by the name its SDK is configured with. A service is made by the first batch, settings call or registration that names
it, and `vigil-admin service list shop` shows them with their settings. Each token is shown once: keep it where the CI
and the agents read theirs. Revoking a shipped app's ingest key stops every installed
build that carries it.

A binary the app ships that has no symbol file and never will (a vendor's library shipped stripped) is declared
symbol-less, by the file name the project's setup gap shows (`vigil brief --id setup-<project>` writes the
command out; ASCII letters, digits and `._+-`). Until then each of its crashes is an unsymbolicated error, which
keeps its release's deploy from passing and from verifying a fix; from then on its crashes are groups, told by the
binary's name and offset. Errors already read stay as they were read, so a deploy watching at the declaration
stays inconclusive and the next one is clean.

```
vigil-admin binary declare android libvendor.so --reason 'the vendor ships it stripped'
vigil-admin binary list android
vigil-admin binary undeclare android libvendor.so   # errors read from now on need its file again
```

A key put back by hand (a database rebuilt with no copy, while builds holding the key are installed), as the
service's user, while serve runs; ingest answers the key at once and `vigil-admin key list android` then names
it as the newest:

```sql
INSERT INTO ingest_keys (key, project_id, kind, created_at)
SELECT '<key>', id, 'app', CAST(strftime('%s','now') AS INTEGER) * 1000000 FROM projects WHERE slug = 'android';
```

It is given to this, as root:

```
runuser -u vigil -- sh -c 'test -s /var/lib/vigil/vigil.db && exec sqlite3 -init /dev/null -cmd ".timeout 30000" /var/lib/vigil/vigil.db'
```

Where it ends at once and says nothing, vigil.db is missing or empty, and `sqlite3` would delete its log: "A log without
its database".

### 7. The deploy check

After an install or upgrade, one batch through the public URL proves the route, the key, the store and the worker.
Its environment keeps it out of every count.

```
curl -X POST https://vigil.example.com/v1/SendRecords \
  -H 'Content-Type: application/json' -H 'Authorization: Bearer <the app ingest key>' \
  -d '{"batchID":"<a lowercase UUID>","launch":{"installID":"dec0de00-0000-4000-8000-000000000001","version":"deploy-check","build":"<vigil version>","environment":"deploy-check","osVersion":"0","deviceModel":"curl","platform":{"android":{}},"sampled":false,"rate":1,"threshold":"error"},
       "launchStart":false,
       "records":[{"androidExit":{"reason":10,"status":0,"importance":100,"pssKB":0,"rssKB":0,"at":<now in ms>,"processName":"deploy-check","pid":1}}]}'
```

It answers 200 and `{"batchID":"<the batch's>","settings":{…}}`; a 200 without it is Caddy's, not vigil's: its route to
127.0.0.1:9003 is missing (step 4). `at` or `pid` must differ from an earlier check's (a report is stored once), as must
`batchID`. The body is sdk/swift/Schema/v1's `SendRecords` input: a key left out is answered 400, unless its field is
written `T?` there. Then:

```sql
SELECT id, kind, symbolication, counts, launch FROM reports WHERE instance = 'dec0de00-0000-4000-8000-000000000001';
```

```
1|androidExit|{"done":{"_0":{"exceptions":[],"outcome":"other"}}}|0|{"appBinaries":[],"deviceModel":"curl","osVersion":"0"}
```

and the journal has `ingest: stored` with `"reports":1,"session":false`, then `worker: symbolicated`. Each check
leaves a `releases` row `deploy-check` of its build, which nothing sweeps.

## Upgrade

On the box, as root, in a shell of bash, before installing:

```
from=/var/lib/vigil/vigil.db
(
  set -euo pipefail
  umask 077
  v=$(/opt/vigil/bin/vigil version | cut -d' ' -f2)
  v=$v-$(date +%Y%m%dT%H%M%S)
  copy=/root/vigil-predeploy-$v.db
  binary=/root/vigil-$v.bin
  runuser -u vigil -- bash -s "$from" > "$copy.unchecked" << 'as-vigil'
set -euo pipefail
test -s "$1" || {
  echo "$1 is missing or empty: stop nothing, copy nothing and go to \"A log without its database\"" >&2
  exit 1
}
folder=$(mktemp -d /var/lib/vigil/copy-XXXXXXXXXX)
trap 'rm -rf "$folder"' EXIT
sqlite3 -init /dev/null -readonly -cmd '.timeout 30000' "$1" "VACUUM INTO '$folder/copy'" >&2 || {
  echo "$1 was not copied, for what sqlite3 says above. Where that is \"malformed\" or \"not a database\", the file itself is" >&2
  echo "damaged: Restore puts an earlier copy in the place of vigil.db, and keeps the damaged one" >&2
  exit 1
}
cat "$folder/copy"
as-vigil
  look() { sqlite3 -init /dev/null -safe -readonly "$copy.unchecked" "$1"; }
  [ "$(look 'PRAGMA integrity_check')" = ok ] || {
    echo "$copy.unchecked is damaged: give this block again. Where it is damaged again, so is $from:" >&2
    echo "Restore puts an earlier copy in the place of vigil.db, and keeps the damaged one" >&2
    exit 1
  }
  [ "$(look 'SELECT count(*) > 0 FROM projects')" = 1 ] || {
    echo "$copy.unchecked holds no project: where vigil had one, stop nothing and go to \"A log without its database\"" >&2
    echo "where it never had one, there is nothing to copy" >&2
    exit 1
  }
  cp /opt/vigil/bin/vigil "$binary.unchecked"
  mv "$binary.unchecked" "$binary"
  mv "$copy.unchecked" "$copy"
  echo "copied: $copy and $binary"
)
```

- Nothing after it is done, `systemctl stop vigil` least of all, until its last line is `copied:` with both files. It stops
  at the first step that fails: a file whose name ends in `.unchecked` is what that step left, is no copy, and is deleted
  before the next try, as it takes the room of one. Where
  it says that vigil.db is missing or empty, a vigil that still runs may hold the only whole database, which is gone
  once it ends: "A log without its database" comes first.
- The user `vigil` makes the copy, in a new folder of its own under /var/lib/vigil, which goes with the shell that made
  it (one that a kill -9 left is /var/lib/vigil/copy-…, and is deleted), and root's shell writes it to a file that root
  alone reads: root opens no path there which that user could have made a link of. The disk of /var/lib/vigil needs as
  much free room as the database takes, beside what vigil writes meanwhile, and /root's as much again: both at once where
  they are one disk, as the folder goes only once root's file is written.
- An emptied file and a new database are whole to `PRAGMA integrity_check`, so a copy that holds no project is refused.
- A copy holds each event that vigil held as it was made, up to `keptDays` old, and vigil deletes nothing from it: one
  that is kept n days holds them n days longer than vigil does. How long copies are kept is yours to decide, by what your
  apps' users were told. That goes for each file that a block of this runbook leaves, a replaced database's and a held
  one's too.
- `vigil version` prints the commit the installed binary was built from, so both files are named by the version being
  left, and by the time, so that no copy takes the place of an earlier one.
- `VACUUM INTO` copies one consistent snapshot of the live WAL database in a single read transaction while vigil
  keeps writing; the CLI's `.backup` starts over each time another connection writes, which ingest does all the time.
- Going back needs no copy of blobs/: a body is written under a new key and never changed, so a file the restored
  database does not name is swept with its day. A row that it does name may lack its file, as vigil may have deleted that
  since: the body of a report that waited when the copy was made, was read after and is not kept, the bodies of a day it
  swept. Backup says what vigil does with such a row.
- The schema is version 1 (`PRAGMA user_version`), edited in place until the switch (server/SPEC.md section 10, stage
  27): until then an upgrade that changes it starts on a new database: the old file and the -wal, -shm and -journal
  beside it put away by Restore's first block, then `vigil-admin init`, which refuses while a -wal or a -journal that
  holds anything is left there. After the switch the first schema change brings version 2 and
  the step that upgrades a database to it, not written yet. A binary refuses a database of a version it does not know,
  so going back needs both the database copy and the old binary.

Once it said `copied:`: `systemctl stop vigil`, Install's step 2 (and 3 when the unit changed), `systemctl start vigil`,
and the deploy check.

## Restore (going back)

What arrived after the copy is lost. As root, in a shell of bash, first what stands at vigil.db's path is put away:

```
(
  set -euo pipefail
  trap 'echo "not put away: once what is said above is mended, give this block again" >&2' ERR
  runs=$(systemctl show --property=MainPID --value vigil)
  [ "$runs" = 0 ] || {
    [ -s /var/lib/vigil/vigil.db ] &&
      [ "$(find -L "/proc/$runs/fd" -maxdepth 1 -samefile /var/lib/vigil/vigil.db 2> /dev/null)" ]
  } || {
    echo "vigil runs, and its file is not at /var/lib/vigil/vigil.db any more, or was emptied: its stop may lose the only" >&2
    echo "whole database, so stop nothing and go to \"A log without its database\"" >&2
    exit 1
  }
  systemctl stop vigil
  runuser -u vigil -- bash -s << 'as-vigil'
set -euo pipefail
shopt -s nullglob
there=(/var/lib/vigil/vigil.db*)
[ "${#there[@]}" -gt 0 ] || { echo "nothing stands at vigil.db's path: the next block puts the copy there"; exit; }
folder=$(mktemp -d "/var/lib/vigil/replaced-$(date +%Y%m%dT%H%M%S)-XXXXXX")
mv -t "$folder" -- "${there[@]}"
echo "put away in $folder: ${there[*]##*/}. The next block puts the copy there"
as-vigil
)
```

Then the copy is put there, and the binary that was copied with it:

```
v=<version>-<time>
(
  set -euo pipefail
  trap 'echo "not restored: once what is said above is mended, give this block again" >&2' ERR
  copy=/root/vigil-predeploy-$v.db
  binary=/root/vigil-$v.bin
  [ -s "$copy" ] && [ -s "$binary" ] || {
    echo "nothing was done, as $copy or $binary is missing or empty. Give this block again, its" >&2
    echo "first line with the <version>-<time> of a copy that is there:" >&2
    ls /root/vigil-*.db /root/vigil-*.bin >&2 || true
    exit 1
  }
  there=$(find /var/lib/vigil -maxdepth 1 -name 'vigil.db*')
  [ -z "$there" ] && [ "$(systemctl show --property=MainPID --value vigil)" = 0 ] || {
    echo "nothing was done, as vigil runs or something stands at vigil.db's path: the block before this one comes first" >&2
    exit 1
  }
  install -o root -g root -m 0755 $binary /opt/vigil/bin/vigil
  install -T -o vigil -g vigil -m 0640 $copy /var/lib/vigil/restored
  mv -T /var/lib/vigil/restored /var/lib/vigil/vigil.db
  systemctl start vigil
  curl -fsS http://127.0.0.1:9003/health
  echo "restored: vigil runs on $copy"
)
```

- Either block may be given again at any time, in any shell: the first moves what it finds to a new folder each time, on
  the same disk, and the second puts nothing over a file. So the first one, given after the second, puts the copy away, and
  the database that it replaced stays in the folder it was put in.
- vigil.db is put away with the -wal, -shm and -journal that stand beside it: the log may hold the last writes, and it fits
  only the very file it was written beside. Left beside the copy, its pages would be read into the copy.
- With `-T` a link that stands at the path is replaced: without it, a link to a folder has root put the copy into that
  folder.
- To go back to a replaced database, the first block is given, then the files of its folder are moved back together, by
  `runuser -u vigil -- sh -c 'mv -t /var/lib/vigil /var/lib/vigil/replaced-<time>-<letters>/vigil.db*'`, and vigil is
  started.

*What nobody ran: the box, systemd's own stop, and root beside a user `vigil`.*

## A log without its database

A command refuses vigil.db as missing or emptied, or the block of Upgrade or of Backup stops for that, and
`pgrep -af 'vigil serve'` names a vigil that still runs. Until that is looked into, nothing stops or restarts it: a
deleted file lives as long as a process holds it open, and is gone with the last. Nor is `sqlite3` given vigil.db's path
by any command but this runbook's own, which look first whether the file is there and holds anything (`test -s`):
beside a file that is missing or empty, SQLite deletes the log, vigil.db-wal, at the first statement that reads the
database, a `SELECT` or a `VACUUM INTO` too, and leaves an empty vigil.db; `VACUUM INTO` then writes a copy with nothing
in it and ends as if it had gone well. `-readonly` keeps the log beside a missing file alone, as it cannot open that, and
not beside an empty one. Where `sqlite3` was given it already, all below holds as well: vigil holds the log that was
deleted as it holds the file.

The paths here are step 4's; where `DATABASE_PATH` is another, or a link, the refusal names the file and the log. As root,
all of it in one shell of bash, first for each number that pgrep names:

```
pid=<the number>
ls -l "/proc/$pid/fd"
```

One of the numbers there leads to `/var/lib/vigil/vigil.db-wal`, with `(deleted)` after it or not: this is the log, and
its number is `<m>` below. This vigil runs on the database that the log belongs to. Where none does, this prints the
path that it was started with:

```
grep -z '^DATABASE_PATH=' "/proc/$pid/environ" | tr '\0' '\n'
```

Where that is another than /var/lib/vigil/vigil.db, it runs on another database (it was started by hand on one of its own,
or `DATABASE_PATH` was changed since): it is left alone, and its file is never put beside this log, by which SQLite would
cut it and put this database's pages into it, with no error, and then delete the log.

Where it is /var/lib/vigil/vigil.db, and one number leads to a vigil.db-wal in another folder, or two lead to `/`, the
file and its log were moved together, and a stop loses nothing: every vigil that holds them is stopped, and both are moved
back to /var/lib/vigil, by `mv -T` each, before vigil is started. For a number that leads to `/`,
`find -H / -samefile "/proc/$pid/fd/<number>" 2> /dev/null` names the file, while vigil runs.

Where no vigil holds the log, nothing below is done, and the refusal of a command (`vigil-admin token list`) says the
rest.

More than one may hold it: `serve` keeps a second vigil from its `BLOB_DIR`, not from its database, so one started with
another `BLOB_DIR` runs on the same file. `pid` is any one of them.

The database's own file is, of the numbers that lead to `/var/lib/vigil/vigil.db`, to another file or to `/`, with
`(deleted)` after it or not, the one by which `head -c 15 "/proc/$pid/fd/<n>"` prints `SQLite format 3`: this is `<n>`
below. Where the one of vigil.db prints nothing, the file was emptied, and this section's last part is done in place of
the next.

**The file is whole: it was deleted or moved, and vigil writes on to it.** `ls` shows its number leading to a path that
ends in `(deleted)`, to another path, or to `/` alone, a place that vigil does not see. What lies on another disk is a
copy that lacks what vigil wrote since. The file and its log are held, vigil is stopped, and both are copied:

```
kept=/root/vigil-kept-$(date +%Y%m%dT%H%M%S); mkdir "$kept"
held=; exec 9< "/proc/$pid/fd/<n>" 8< "/proc/$pid/fd/<m>"
[ "$(head -c 15 /proc/$$/fd/9)" = 'SQLite format 3' ] &&
  [[ "$(readlink /proc/$$/fd/8)" = /var/lib/vigil/vigil.db-wal* ]] && held=yes; echo "held: $held"
[ "$held" ] && [ -z "$holder" ] && { nohup sleep infinity > /dev/null 2>&1 & holder=$!; }
[ "$held" ] && systemctl stop vigil
[ "$held" ] && ! find /proc/[0-9]*/fd -lname '/var/lib/vigil/vigil.db-wal*' -perm -u=w 2> /dev/null | grep . &&
  cp /proc/$$/fd/9 "$kept/vigil.db" && cp /proc/$$/fd/8 "$kept/vigil.db-wal" && ls -l "$kept"
```

- This shell and a `sleep` it leaves behind hold the file and the log too, so both outlive vigil, whatever deletes or
  moves them. Where `held:` has no `yes`, a number is wrong, and no line after it does anything: the block is given again
  with the right ones.
- Nothing below is done until both copies are listed. Where paths `/proc/<number>/fd/…` are printed in their place, that
  process still writes to the log: a vigil that is not the unit's (`systemctl show --property=MainPID --value vigil`
  prints another number) is stopped by `kill <its number>`. Then, or once what else failed is mended (a full disk), the
  last command, from `[ "$held" ] && ! find` on, is given again alone.
- The whole block may be given again too, in the same shell, before Restore's `mv` below: its `exec` then finds no such
  file, the shell holds on to the two it has, and the copies go to a new folder.
- The copies are made after the stop, so what vigil answered until its end is in them.

Where the session is lost, a new shell of root's finds the `sleep` that holds both, the number whose 8 leads to a
vigil.db-wal; where none is printed, vigil was not stopped, and the section is begun again:

```
for each in $(pgrep -x sleep); do ls -l "/proc/$each/fd/8" "/proc/$each/fd/9" 2> /dev/null; done
```

That `sleep` is not killed before it is known whether a vigil still runs on the file that it holds:

```
holder=<the number of that sleep>
for each in $(pgrep -x vigil); do for fd in "/proc/$each/fd/"*; do
  [ "$fd" -ef "/proc/$holder/fd/9" ] && { echo "$each still runs on the held file"; break; }
done; done
```

Each that it names was never stopped, and is stopped as above, the unit's by `systemctl stop vigil`. Where it names none
and `systemctl is-active vigil` says `active`, vigil was started on the copies already: only the `sleep` is left to end, by
`kill "$holder"`, and nothing below is done, as it would take away what vigil stored since. Else what follows is done in
this shell, after the copies are made once more, from that `sleep`, wherever the log lies now:

```
kept=/root/vigil-kept-$(date +%Y%m%dT%H%M%S); mkdir "$kept"
! find /proc/[0-9]*/fd -lname '/var/lib/vigil/vigil.db-wal*' -perm -u=w 2> /dev/null | grep . &&
  cp "/proc/$holder/fd/9" "$kept/vigil.db" && cp "/proc/$holder/fd/8" "$kept/vigil.db-wal" && ls -l "$kept"
```

A path that it prints in place of the copies is a vigil that still writes: it is stopped, and the last command is given
again.

The two copies are one database: the log fits this copy of the file and no other, and the file without it may lack the
last writes. They go back together, under names that fit. First Restore's first
block, then what follows, which installs nothing where it prints a path.

```
! ls -d /var/lib/vigil/vigil.db* 2> /dev/null | grep . &&
  install -T -o vigil -g vigil -m 0640 "$kept/vigil.db" /var/lib/vigil/vigil.db &&
  install -T -o vigil -g vigil -m 0640 "$kept/vigil.db-wal" /var/lib/vigil/vigil.db-wal &&
  systemctl start vigil
curl -fsS http://127.0.0.1:9003/health
```

Where a step fails, vigil is not started, and `$kept` still holds both. Once vigil runs on them, `kill "$holder"; holder=;
exec 9<&- 8<&-` lets the old file and its log go. A file that was moved is left where it lies, without what is in the
log: it is no copy to go back to.

**The file is empty: it was emptied in place, or before it was deleted.** What was not in the log is gone. The log is
held, and copied before the stop, as vigil may write it into the emptied file as it ends, and delete it:

```
kept=/root/vigil-kept-$(date +%Y%m%dT%H%M%S); mkdir "$kept"
exec 8< "/proc/$pid/fd/<m>"
[[ "$(readlink /proc/$$/fd/8)" = /var/lib/vigil/vigil.db-wal* ]] &&
  cp /proc/$$/fd/8 "$kept/vigil.db-wal" && ls -l "$kept" && systemctl stop vigil
```

Another vigil that holds the log is stopped too. Then, in the same shell, the log is copied as it was at the end, with
what vigil answered since the first copy:

```
cp /proc/$$/fd/8 "$kept/vigil.db-wal-at-the-end" && ls -l "$kept" && exec 8<&-
```

What the stop leaves at vigil.db's path is made of the log alone:
nothing, for a deleted file, or a file still empty, or no database, or a damaged one, or one that opens. vigil is never
started on it, not where it opens either. Restore moves it away and puts a copy or a backup there; the kept logs fit
neither, and are for reading by hand what came after it.

*Tried on Linux with the release binary: the file deleted, moved and emptied, each with its log there and with the log
deleted by `sqlite3` (3.46.1; what it does to a log was seen of 3.53.4 too); the file moved together with its log; two
vigils on one database; the block with a wrong number, and given twice; a new shell, before vigil's stop, before
Restore's `mv`, after it, and once vigil runs on the copies; a full disk at the `mv`; and a vigil in a mount namespace of
its own, whose file was deleted and moved out of what it sees. Not on the box, nor with systemd's own stop, the unit's own namespace, or
a user `vigil` beside root: `/proc` shows a unit's files by the paths of its namespace, which should be those above
where the unit is deploy/vigil.service's.*

## Backup

The database first, then blobs/: a row is written after its file and deleted before it, so every file that a row of
the copy names was there when the copy was made. `project delete` takes a project's files before its rows, so none is
run beside a backup, and one that stopped midway is ended first, by the same command. Upgrade's block copies the
database, and the binary that reads it. Once it said `copied:`, as root, in a shell of bash:

```
(
  set -euo pipefail
  umask 077
  files=/root/vigil-blobs-$(date +%Y%m%dT%H%M%S).tar.gz
  # tar ends with 1 where a file changed or went while it was read, as vigil deletes some meanwhile
  runuser -u vigil -- bash -c 'tar -C /var/lib/vigil -czf - blobs || [ $? = 1 ]' > "$files.unchecked"
  mv "$files.unchecked" "$files"
  echo "copied: $files"
)
```

The archive that belongs to a copy is the first one made after it. The two go back by Restore's first block, then this
command, which may be given again where it fails, and then Restore's second block, which starts vigil: a report whose file
is not there by then is never read.

```
runuser -u vigil -- tar -C /var/lib/vigil -xzf - < /root/vigil-blobs-<time>.tar.gz
```

Root writes through no path which the service's user could have made a link of: `-T` replaces a link at vigil.db's path,
and blobs/ is unpacked by that user, from what root's shell opens. What is unpacked is then that user's too.

A row of the copy may name a file that is not in the archive, as vigil deleted it between the database's copy and the
archive: the body of a report it read then and does not keep, the bodies of a day it swept. With vigil stopped while both
blocks run there is no such row, but for those of a project whose deletion ran beside the backup or had stopped midway
before it. After a restore, vigil does this with such a row:

- A report that was not read yet when the database was copied: it is never read, and is in no group and no count. The
  journal says `worker: not read`, with the reason `bodyMissing`.
- A report that was read, and whose body was kept: its group and its counts stand. Only the `event` tool, which shows
  the body, fails for it, with a 500 and `api: unexpected` in the journal.
- A symbol file: a report that needs it waits and is tried again, each wait longer than the last (at most a day), with
  `worker: failed` in the journal each time. Once the file is uploaded again, the next try reads the report.

## What a stop and a kill lose

- `systemctl stop` (SIGTERM): nothing. serve exits 0 within a second, or once the write under way has ended
  (the daily sweep's is the longest); reports still waiting are read at the next
  start.
- A kill -9, a power loss, a watchdog kill: nothing that was answered 2xx, but for a power loss soon after a kill that
  came between the making of a folder and its flush, or after a flush of it that failed (server/SPEC.md, section 4). A
  batch, its session, its counts and its reports are one transaction, and a waiting report is read at the next start.
  What can stay behind is a body file whose transaction never committed, which its day's sweep deletes, a whole symbol
  file whose upload was not answered, which the same upload sent again replaces, and the temporary file of one cut
  midway, which the next start deletes (`serve: interrupted uploads deleted`).
- A `project delete` killed, or stopped by a file or the database: the project, its rows and its keys are there, and
  some or all of its files may be gone. The same command run again ends it.
- A full disk: ingest answers 500 (the SDK keeps its batch and sends it again), reads go on, and with
  space back it goes on without a restart.

## Diagnosis: the journal

`journalctl -u vigil -o cat` prints each line as the JSON alone: `time` (UTC, milliseconds), `level`, `msg`,
then the line's own fields. Start with what went wrong:

```
journalctl -u vigil -o cat | grep -E '"level":"(error|warning)"'
```

Then whether the server stopped itself. Where it finds broken what its code takes for certain, it ends there, and writes
one line that is not JSON and has no `level`, so the command above does not find it: `<module>/<file>.swift:<line>: Fatal
error: <what was broken>`, on stderr, with no backtrace after it (deploy/vigil.service turns it off). systemd then starts
the server again.

```
journalctl -u vigil -o cat | grep 'Fatal error: '
```

A fault that Swift itself stops at (an index past an array's end, an integer's overflow) writes no such line in the
release build: the journal then has systemd's line of the end alone, `status=4/ILL`, which follows a `Fatal error` too.

The other lines that are not JSON are a start's refusal (`vigil: …`, stderr) and systemd's own. A line with a `label` is
a library's, at `LOG_LEVEL` or above, its fields in `metadata`.

Each line of vigil's own is below, under its level, as `msg` (its keys; `?` after one a line may leave out). The gate
compares them with the server's events.

**error**: the server or what it depends on failed. An `api: refused` or `ingest: refused` (**notice**, below) with a
`status` of 500 or more is of this level too.

- `api: unexpected` (`method`, `path`, `error`, `project`?, `token`?): a request answered 500, with no `api: refused`
  line beside it; `token` once it was read, `project` when the key or the request named one. With `error` beginning
  `not counted`, a tool call whose count could not be written, whatever it was answered: while the database's writer
  fails and its readers answer, a tool call answered 200 or refused (a read tool's, or a verb's refused before its
  write) writes this line alone, and a call answered 500 writes it second. With path `/health` it is the 503: the
  database's writer does not answer.
- `worker: failed` (`report`, `file`, `attempts`, `next_try_at_ms`, `error`): a report's body or symbol file could
  not be read; it is tried again by itself.
- `worker: stopped` (`error`): the database failed under the worker; the report stays due.
- `verify: failed` (`deploy`, `error`): one deploy's look failed and is made again an hour later.
- `verify: stopped` (`error`): the database failed under that pass; the next tick runs it again. Where it is a deploy's
  look that failed and the time of its next look could not be written either, `error` names the deploy and both errors,
  the look's and the write's: a deploy whose row takes no write stops the pass so each second. What the looks before it
  opened or decided has its line (`verify: found`, `verdict`), and so has one that failed; a look that found nothing has
  none, and no `verify: pass` counts any of them.
- `daily: stopped` (`error`): the database or the disk failed under the daily pass; it runs again an hour later. What it
  did before has its lines, `untracked` and `sweep`.
- `systemd: notify failed` (`state`, `socket`, `error`): serve could not reach systemd's socket; the watchdog will
  restart it.

**warning**: what a person should look at.

- `serve: pass running long` (`pass`, `started_at_ms`): a pass of the tick (daily or verify) has run past
  `passRunsLongAfter`. When systemd then writes `Watchdog timeout` (after 180 s without a tick) and kills serve, this
  line names the pass that did not return.
- `serve: test levers set` (`levers`): vigil.env holds a setting only tests give; remove it.

**notice**: a client or a person was refused.

- `ingest: refused` (`method`, `path`, `status`, `code`, `detail`, `project`?, `token`?): a batch or a settings call
  refused; `project` once the key named one. A 400 is a batch the SDK then drops for good.
- `ingest: refused` (`project`, `key`, `limit`, `detail`): a 429, past the requests a second with the project's keys of
  that kind (`key`, `app` or `server`). A second's first is written, the rest of that second are not.
- `ingest: old format refused` (`path`, `status`, `answered`): installed builds of an SDK from before `SendRecords`
  are sending to `/v1/batches`; each is answered 400 so the build drops the batch and stops. At most one line a
  second, `answered` the calls since the line before. Expected for months after an app moved to `SendRecords`, and
  nothing to fix on the box.
- `api: refused` (`method`, `path`, `status`, `code`, `detail`, `project`?, `token`?): an agent's or CI's call
  refused; `token` once it was read, `project` when the request named one. A release step's missing part that vigil
  refused is one of these lines, or an `api: unexpected` one where the server failed; with neither, it never reached
  vigil: it was not sent, or a proxy in front of vigil answered it (a 413: Install, step 4).

**info**: what was stored and decided.

- `ingest: stored` (`project`, `batch`, `lines`, `operations`, `past_keep`, `reports`, `duplicate_reports`, `unreadable`,
  `session`, `deploy`?): an app's batch; `deploy` when it made one. `past_keep` counts the problem operations from
  outside the sample that the keep rule (server/SPEC.md 6.3) counts and stores no row of.
- `ingest: stored` (`project`, `service`, `batch`, `lines`, `operations`, `reports`, `counted`, `past_keep`, `roots`,
  `rate_not_held`, `left_out`, `unreadable`, `deploy`?): a server's batch; `reports` its logged errors, `counted` the
  problems it only said the number of, `past_keep` the trace parts and lines whose problems are all past the keep rule
  (counted, and of them the logged errors' rows alone stored), and `roots` its sampled root operations, which are its exposure.
  `left_out` counts the trace parts and lines outside the sample that held no problem, which are not stored, and
  `rate_not_held` those sampled at a rate, or by a service, vigil does not hold, taken as outside it. That is above 0 for a
  process cut off from vigil for longer than `rateHeldFor` while `service set` changed a rate, until its next batch is answered.
- `ingest: already stored` (`project`, `batch`): a batch sent again.
- `settings: answered` (`project`, `service`, `version`, `build`, `counts`, `deploy`?): an install's
  settings, or a server's process's (its `build` empty); `counts` whether it was a production call, `deploy` when it
  made one.
- `symbols: stored` (`project`, `symbol_files`): an upload, with the id of each symbol file it held.
- `releases: registered` (`project`, `service`, `version`, `build`, `commits`): CI's registration, with how many
  commits.
- `worker: symbolicated` (`report`, `outcome`, `named`, `unnamed`, `unreadable`, `no_symbol_file`, `unread_trace`?,
  `unreadable_files`?, `more_unreadable_files`?, `refused_names`?, `more_refused_names`?): a report read. The two lists
  hold the first `maxListedFiles` (server/Sources/vigil/Worker.swift) files each, and the `more_` counts how many are
  left out; `event` has every file that could not be read, as far as its answer has room. `unread_trace` when a native
  crash's exit record gave no frames (why, a case of `UnreadTrace` in server/Sources/Domain/Report.swift);
  `unreadable_files` each a kind and debug id of an uploaded file that names no frame, or none from some frame on, then a
  colon and why, cut with `…` where it is long. The report is stored and not read again, so what is done of it is for the
  reports after it; `event` and a brief say of each such file `does_not_parse`, `has_no_slice_of_its_id` or
  `past_its_budget`, which are these three in their order:
  - `malformed symbol file`, with what was found: the file is not what the build made. Upload the build's own again, from
    the release step (DESIGN.md).
  - `no slice with the debug id`: a universal file that holds no architecture of that id. Upload the file whose
    id it is.
  - `past its budget`: uploading the file again changes nothing. What passed is one of these:
    - `pass the` number of `bytes a report's symbol files share`: the file is right where the build wrote it. The
      number is `maxBytes` (server/Sources/Budget/WorkBudget.swift), which says beside it how large a file it lets be
      read. Where `the others hold` little of it, this file is too large by itself, and only a raised `maxBytes` lets
      it be read; where they hold much, the report's files are too large together, and each may be read in a report
      that names it alone. A release build's files come to this bound before the steps: of those measured, four of 107 MB
      did and three of 165 MB, and by the memory a native file was measured to take for its size, one alone does from
      some 225 to 300 MB. Raising `maxBytes` costs as much memory for the worker's read, and as much again for an
      upload's beside it.
    - `passes the` number of `steps a report's symbol files share`: the file is right where the build wrote it, and `the
      others took` says how much of the steps was theirs. The number is what one file as large as all of them may take,
      `maxSteps` (beside `maxBytes`) at the most, and grows with the files where it is less. Where `the others took` much,
      the report's files take too many together, and each may be read in a report that names it alone; where they took
      little, this file takes them by itself, which no build's file was measured to. `maxSteps` says beside it when a
      report's files come to it before `maxBytes`. Raising it lets a crafted file hold the worker as much longer.
    - `more than an input of its size needs`: no build tool makes such a file, or a real one costs more than the numbers
      beside `maxBytes` were measured to: where the file is the build's own, measure it before they are raised.
    - `looking up the report's frames`: the report's frames took more, and not the file, which is right where the build
      wrote it: a report's lookups share one budget, and an exception's mappings are said together, as which of them
      spent it is not told.

  `refused_names` each a kind and debug id of a file that was read, then how many of the mangled names the report's
  frames asked of it were past what is read of one, the first of them, cut with `…` where it is long, and why. Their
  frames show the name as the file holds it and count as `named`; uploading the file again changes nothing, and it is
  right where the build wrote it. Of a name that `takes more work than a name's budget`, `stepsPerName` and
  `bytesPerName` in server/Sources/Budget/WorkBudget.swift are the bounds, with what the names they were measured on
  took beside them.
- `worker: not read` (`report`, `reason`): a report that will not be read, and why.
- `worker: deleted meanwhile` (`report`): its project was deleted, or the sweep took it, before its read.
- `verify: found` (`deploy`, `findings`): a look opened findings before its verdict.
- `verdict` (`deploy`, `verdict`, `before_sessions_sampled`?, `after_sessions_sampled`?,
  `before_root_operations_sampled`?, `after_root_operations_sampled`?, `holds_a_whole_day`?, `regressions`,
  `unsymbolicated`, `pending_reports`, `findings`): a deploy decided, on the sessions sampled of an app or the root
  operations sampled of a server. A server's says whether its window was a whole day its release served, as an
  operation's volume is judged on such a day alone;
  `pending_reports` the window's production reports still to be read at the verdict (waiting, or a failed read due
  again; none the worker gave up on, `worker: not read`), whose crashes are in none of its counts,
  so it verifies no fix.
- `verify: pass` (`looked`): the looks a tick made.
- `untracked` (`project`, `finding`, `group`?, `operation`?): one for each finding the daily pass opened, of a group or
  of an operation's name.
- `sweep` (`reports`, `operations`, `lines`, `batches`, `minutes`, `days`): what the daily pass deleted, once a day: rows,
  and `days`, how many days' folders of bodies. Where a day's folder cannot be deleted the pass runs again each hour, and
  each writes a `sweep`, its `days` those it deleted before that one, and then `daily: stopped`.
- `tool` (`tool`, `token`, `duration_ms`, `outcome`, `bytes`): a tool call of an agent; `outcome` is ok or the error
  code, and `bytes` the answer's, a refusal's too.
- `binary: declared` (`project`, `binary`, `reason`?): serve saw `vigil-admin binary declare`.
- `binary: undeclared` (`project`, `binary`, `reason`?): serve saw a declaration taken back, which has no `reason`.
- `service: set` (`project`, `service`, `old`, `new`): serve saw `vigil-admin service set` change a service's settings.
  These three are written within a second; a change made while serve is stopped has systemd-run's line alone.
- `serve: listening` (`host`, `port`?, `version`): serve takes calls from here on, with the commit the binary was built from.
- `serve: caught up`: the start's passes ran.
- `serve: interrupted uploads deleted` (`files`): temporary files of uploads a kill cut midway, deleted at the start.

An admin command leaves no line of vigil's: `journalctl -g 'Started \[systemd-run\] /opt/vigil/bin/vigil '`
names each run, outside `-u vigil`, for as long as the journal is kept.

`/health` answers `ok, N reports waiting` (and `, M failed` when reads failed): near 0 is healthy.
`vigil status` says so (`reportsWaiting`) once reports wait longer than `backlogStaleAfter`.

## Diagnosis: the database

As root:

```
runuser -u vigil -- sh -c 'test -s /var/lib/vigil/vigil.db && exec sqlite3 -init /dev/null -readonly /var/lib/vigil/vigil.db'
```

Where it ends at once and says nothing, vigil.db is missing or empty, and `sqlite3` would delete its log, beside an empty
file with `-readonly` too: "A log without its database". A time is unix microseconds
(`datetime(col/1000000,'unixepoch')`), a count's `minute` is minutes (`datetime(minute*60,'unixepoch')`),
`tool_days.day` is days. A `?` is the project's id, or its service's where the query says so (query 1). Every query below is run against a database a test
makes through the server's entry points (AcceptanceTests' `theRunbooksQueriesRunOnADatabaseTheServerMade`), so each
names tables and columns as they are; *unchecked on the box*.

1. A project shows nothing, and the ids; its services with what they are sampled and judged by (`vigil-admin
   service list <project>` says the same):

```sql
SELECT p.id, p.slug, datetime(max(b.received_at)/1000000,'unixepoch') AS last_batch
FROM projects p LEFT JOIN batches b ON b.project_id = p.id GROUP BY p.id;
SELECT s.id, p.slug, s.name, s.kind, s.settings FROM services s JOIN projects p ON p.id = s.project_id;
```

2. Keys and tokens:

```sql
SELECT p.slug, k.key, k.kind, datetime(k.created_at/1000000,'unixepoch') FROM ingest_keys k
JOIN projects p ON p.id = k.project_id ORDER BY k.created_at;
SELECT name, scope, datetime(created_at/1000000,'unixepoch') FROM api_tokens;
```

3. What was counted, by release of one service (`?` the service's id):

```sql
SELECT r.version, r.build, sum(s.units_estimated) AS units, sum(s.units_sampled) AS units_sampled,
  sum(s.crashed_estimated) AS crashed, sum(s.crashed_sampled) AS crashed_sampled,
  datetime(min(s.minute)*60,'unixepoch') AS first, datetime(max(s.minute)*60,'unixepoch') AS last
FROM exposure_minutes s JOIN releases r ON r.id = s.release_id WHERE s.service_id = ? GROUP BY r.id;
```

4. Why an app's release is no deploy yet (it needs `liveInstalls` production installs; `?` the service's id; a server's
   is one at its first production record or settings call, so one that is none sent nothing from production):

```sql
SELECT r.version, r.build, count(*) FROM release_installs i JOIN releases r ON r.id = i.release_id
WHERE r.service_id = ? GROUP BY r.id;
```

5. Every deploy of a project, as `vigil status` has each service's newest alone: why it got its verdict, or when its
   next look is, its commit range and the findings its looks opened (`verification` holds
   `decided.verdict` and `decided.evidence`: service, before, after, regressions, unitsToDecide, unsymbolicated, pendingReports); the
   journal's `verdict` line says the same:

```sql
SELECT d.id, s.name AS service, r.version, r.build, datetime(d.at/1000000,'unixepoch') AS at, d.previous_id, d.range,
  datetime(json_extract(d.verification,'$.watching.nextLookAt')/1000000,'unixepoch') AS next_look, d.verification,
  (SELECT json_group_array(finding_id) FROM finding_log WHERE json_extract(entry,'$.opened.deploy') = d.id) AS findings
FROM deploys d JOIN releases r ON r.id = d.release_id JOIN services s ON s.id = r.service_id
WHERE s.project_id = ? ORDER BY d.id;
```

6. What CI registered:

```sql
SELECT service_id, version, build, datetime(registered_at/1000000,'unixepoch'), json_array_length(commits),
  json_extract(commits,'$[0]') AS newest, debug_ids
FROM releases WHERE service_id IN (SELECT id FROM services WHERE project_id = ?);
```

7. Who moved a finding, with which words (`author` is a token's name, or `vigil`):

```sql
SELECT id, project_id, subject, state, datetime(opened_at/1000000,'unixepoch') FROM findings;
SELECT finding_id, datetime(at/1000000,'unixepoch'), author, entry FROM finding_log ORDER BY id;
```

8. Reports waiting or failed:

```sql
SELECT id, service_id, kind, datetime(received_at/1000000,'unixepoch'), datetime(next_try_at/1000000,'unixepoch'),
  substr(symbolication,1,120)
FROM reports WHERE symbolication = '{"waiting":{}}' OR next_try_at IS NOT NULL;
```

9. Unsymbolicated errors with the files they lacked, the binaries declared symbol-less, and reports not read:

```sql
SELECT p.slug, b.name, b.reason, datetime(b.declared_at/1000000,'unixepoch')
FROM symbolless_binaries b JOIN projects p ON p.id = b.project_id;
SELECT r.version, r.build, datetime(u.minute*60,'unixepoch'), u.count, u.missing
FROM unsymbolicated_minutes u JOIN releases r ON r.id = u.release_id;
SELECT id, kind, substr(symbolication,1,100) FROM reports
WHERE json_type(symbolication,'$.raw') IS NOT NULL OR json_type(symbolication,'$.failed') IS NOT NULL;
```

10. What was uploaded (its size: `ls -l /var/lib/vigil/blobs/<blob_key>`):

```sql
SELECT kind, debug_id, datetime(uploaded_at/1000000,'unixepoch'), blob_key FROM symbol_files WHERE project_id = ?;
```

11. Events counted against bodies kept (a row's events stop at `maxStoredCount`, so a row that shows that number may have
    had more):

```sql
SELECT g.id, substr(g.title,1,50), r.version, gr.events,
  (SELECT count(*) FROM reports e
   WHERE e.group_id = gr.group_id AND e.release_id = gr.release_id AND e.blob_key IS NOT NULL)
FROM group_releases gr JOIN groups g ON g.id = gr.group_id JOIN releases r ON r.id = gr.release_id
WHERE g.service_id IN (SELECT id FROM services WHERE project_id = ?);
```

12. Tool calls (also `vigil-admin tool-calls`):

```sql
SELECT date(day*86400,'unixepoch'), tool, token, calls, bytes FROM tool_days ORDER BY day, tool;
```

13. Reports by kind and outcome:

```sql
SELECT kind, json_extract(symbolication,'$.done._0.outcome'), count(*), sum(blob_key IS NOT NULL),
  sum(group_id IS NOT NULL)
FROM reports GROUP BY 1, 2;
```

14. Size:

```sql
SELECT (SELECT count(*) FROM batches), (SELECT count(*) FROM reports), (SELECT count(*) FROM lines),
  (SELECT page_count*page_size FROM pragma_page_count, pragma_page_size);
```

15. How a project's trace was sampled (`?` the project's id, `<trace id>` the trace's; `vigil trace` reads the trace
    itself): each operation with the service whose rate decided it, then each line. Another project may hold a trace of
    the same id, as its caller chose it. One of weight 0 came only as a problem's context:

```sql
SELECT s.name AS service, o.name, o.sampled, o.weight, origin.name AS origin
FROM operations o JOIN services s ON s.id = o.service_id JOIN services origin ON origin.id = o.origin_service_id
WHERE s.project_id = ? AND o.trace_id = '<trace id>' ORDER BY o.started_at, o.id;
SELECT s.name AS service, l.severity, l.message, l.weight
FROM lines l JOIN services s ON s.id = l.service_id
WHERE s.project_id = ? AND l.trace_id = '<trace id>' ORDER BY l.at, l.id;
```

Not answerable from the box: why a group opened no untracked finding (the `untracked` line is written only for one
that opened; server/SPEC.md section 6.5 says which groups wait: a deploy still watching is yet to judge them, or the project
holds `untrackedPerProject` open).

## Agents

vigil runs no agent and keeps no schedule: the developer opens a Claude Code session, and its agent pulls
`vigil status` (each service's newest deploy beside the time before it with its open findings, and what only the server
knows: reports stuck, a service silent or never deployed, a fix no deploy settled, a release step's gaps), then `vigil
findings`, each finding's brief, and the verbs. What a brief lacks is read further by the queries, each answer naming
the calls that go on from it: `vigil groups`, `operations`, `logs` of a service, `trace` of one request across the app
and the servers, `event` of one report. What an answer does not say of the past (every deploy, every release's exposure)
the queries above read here. A finding no agent took waits in the work list until one does.
