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
vigil, and `journalctl -u vigil` has systemd's `Failed with result 'oom-kill'`; systemd starts it again after 2 s, and the
new vigil writes `worker: reading did not end` with the report and how many of its readings ended so, and reads it again.
After `maxUnendedReadings` (server/Sources/Service/Worker.swift) of them the report is given up (`worker: not read`, reason
`neverEnded`), its body deleted, and the next is read. That takes seconds where a reading ends vigil at once, so the report is
mostly lost before anybody can act, and more memory later does not bring it back: size the box beforehand, and at such a
line give it more memory or swap for the reports to come, then `systemctl restart vigil`. Where several reports are
too large for the box and their starts come close enough together (`StartLimitBurst` of them in `StartLimitIntervalSec`,
deploy/vigil.service), systemd gives up (`Start request repeated too quickly`) and vigil stays down until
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

#### 2a. Built, and beside the installed one

```
one-gate test --all
# builds bin/vigil-linux-amd64, starts it once here and once alone in bare Debian 13
swift run --package-path checks --build-system native ReleaseSmoke --in-debian
scp bin/vigil-linux-amd64 root@vigil.example.com:/opt/vigil/bin/vigil.new
ssh root@vigil.example.com 'chown root:root /opt/vigil/bin/vigil.new && chmod 0755 /opt/vigil/bin/vigil.new && /opt/vigil/bin/vigil.new version'
```

The last prints the checkout's commit.

- `ReleaseSmoke --in-debian` is required before the copy: `one-gate test` builds the debug configuration alone. It refuses a
  binary that loads a library of a package step 1 does not install, needs a glibc newer than Debian 13's, or whose
  `vigil version` is not the checkout's commit.
- The binary and its folder stay root's, as root runs it at each upgrade: were they the service's user's, whoever took
  over that user would be root by the next one.
- It is copied to `.new` and moved into place: Linux refuses to write a running executable, and scp fails with
  `dest open …: Failure`.
- bin/vigil-linux-amd64.unstripped is the same build with its symbols: keep it on the builder, to name
  the addresses of a crash of that version.

#### 2b. In its place

On the box, as root:

```
mv -T /opt/vigil/bin/vigil.new /opt/vigil/bin/vigil
```

### 3. The unit

```
scp deploy/vigil.service root@vigil.example.com:/etc/systemd/system/
scp deploy/vigil-admin root@vigil.example.com:/usr/local/sbin/
ssh root@vigil.example.com systemctl daemon-reload
```

Copy the two again with any upgrade that changes them, then `systemctl daemon-reload`.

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
- Never `CLOCK_FILE`, `WORKER_OFF`, `DATABASE_FAILS_WHILE` or `READING_HELD_WHILE`: they are the tests' levers,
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
back or away; where a vigil still runs, "A log without its database" comes first.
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
build that carries it: `vigil-admin key revoke` takes the key as a line of its input, not among its words.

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
Its environment keeps it out of every count. It is bash's, whose `printf` starts no program, so that the key stands in
no program's words, which every user of the machine can read.

```
curl -X POST https://vigil.example.com/v1/SendRecords \
  -H 'Content-Type: application/json' -H @<(printf 'Authorization: Bearer <the app ingest key>\n') \
  -d '{"batchID":"<a lowercase UUID>","launch":{"installID":"dec0de00-0000-4000-8000-000000000001","version":"deploy-check","build":"<vigil version>","environment":"deploy-check","osVersion":"0","deviceModel":"curl","platform":{"android":{}},"sampled":false,"rate":1,"threshold":"error"},
       "launchStart":false,
       "records":[{"androidExit":{"reason":10,"status":0,"importance":100,"pssKB":0,"rssKB":0,"at":<now in ms>,"processName":"deploy-check","pid":1}}]}'
```

It answers 200 and `{"batchID":"<the batch's>","settings":{…}}`; a 200 without it is Caddy's, not vigil's: its route to
127.0.0.1:9003 is missing (step 4). `at` or `pid` must differ from an earlier check's (a report is stored once), as must
`batchID`. The body is sdk/swift/Schema/v1's `SendRecords` input: a key left out is answered 400, unless its field is
written `T?` there. Then:

```sql
SELECT r.id, r.kind, r.symbolication, r.counts, l.launch FROM reports r JOIN batch_launches l ON l.id = r.launch_id
WHERE r.instance = 'dec0de00-0000-4000-8000-000000000001';
```

```
1|androidExit|{"done":{"_0":{"exceptions":[],"outcome":"other"}}}|0|{"appBinaries":[],"deviceModel":"curl","osVersion":"0"}
```

and the journal has `ingest: stored` with `"reports":1,"session":false`, then `worker: symbolicated`. Each check
leaves a `releases` row `deploy-check` of its build, which nothing sweeps.

## A stop

Upgrade and Restore stop vigil by these three commands. All that follows is given as root on the box, and is for the
default folder, /var/lib/vigil: where `DATABASE_PATH` or `BLOB_DIR` is elsewhere, the database's folder and that of the
bodies are copied, put aside and put back by the same steps, the two together.

First, the files that the running vigil has open, each after its size:

```
find -L /proc/$(systemctl show --property=MainPID --value vigil)/fd -maxdepth 1 -type f -printf '%s ' -exec readlink {} \; | sort -u
```

It prints /var/lib/vigil/vigil.db, vigil.db-shm and vigil.db-wal, and at times a file of blobs/. Where one of the three is
missing, it is given again first, as a vigil that was just started may have none of them open yet. Where one is still missing,
has another path or `(deleted)` after it, or vigil.db is of 0 bytes, vigil may hold the only whole copy: it is not stopped, and
"A log without its database" comes first. `/proc/0/fd: No such file or directory` says that vigil does not run.

```
systemctl stop vigil
```

Then whether it is stopped:

```
systemctl show --property=ActiveState,MainPID vigil
```

It prints `MainPID=0` and `ActiveState=inactive`, or `failed`, where vigil had failed before or was killed as its stop took
too long. While it prints anything else, nothing below is done, and the stop is given again.

The commands that copy the folder or put it aside look first whether any process has a file of the database open: vigil,
started again by a loss of power, a `vigil-admin` command, or a `sqlite3` given by hand. Where one has, they print its
`/proc/<its number>/fd/<n>` and do nothing: vigil is stopped again, any other is ended or waited for (`ps -p <its number>`), and
the command is given again.

## Upgrade

1. While vigil runs, Install's step 2a: the new binary is built, tried, and beside the installed one as vigil.new. In the
   same checkout, whether it changes the database's schema, from the commit that `/opt/vigil/bin/vigil version` prints:

   ```
   git diff --stat <the old commit> <the new one> -- server/Sources/Store/Schema.swift
   ```

   Where it prints anything, "An upgrade that changes the schema" is read before the stop.
2. A stop, its three commands.
3. The copy, of the whole folder and of the binary that ran on it:

   ```
   ! find /proc/[0-9]*/fd -lname '/var/lib/vigil/vigil.db*' 2>/dev/null | grep . &&
     copy=/root/vigil-copy-$(date +%Y%m%dT%H%M%S) && mkdir -m 0700 "$copy" &&
     runuser -u vigil -- tar -C /var/lib/vigil --exclude=./lost+found --exclude='./aside-*' --exclude='./ready-*' -cf - . > "$copy/vigil.tar" &&
     cp -p /opt/vigil/bin/vigil "$copy/vigil" && sync "$copy"/* "$copy" /root &&
     echo "copied: $copy with $("$copy/vigil" version)"
   ```

   It prints `copied: /root/vigil-copy-<time> with vigil <commit>`, the commit that the copy goes back to: after an upgrade that
   failed and is given again, that is the failed one, and the copy made before it has the old binary. It needs the room that
   `du -sh /var/lib/vigil` prints, and vigil is away while it is made: the SDKs keep what they could not send, each up to its own limit, and send it again. Where it prints no
   `copied:`, what it says is mended and it is given again, or vigil is started as it was; the folder it began is deleted.
4. Install's step 2b, and step 3 where the unit or vigil-admin changed. Then the start, a `restart` as a loss of power may have
   started the old binary meanwhile, and the deploy check:

   ```
   systemctl restart vigil
   ```

A copy holds each event that vigil held as it was made, up to `keptDays` old, and vigil deletes nothing from it: one that
is kept n days holds them n days longer than vigil does. How long copies are kept is yours to decide, by what your apps'
users were told. That goes for a backup, and for a folder that Restore put aside, too.

### The way back

First the old binary, out of the copy, on the present database, which loses nothing where the new one left the schema as it
was. After a stop, its three commands:

```
ln /opt/vigil/bin/vigil /opt/vigil/bin/vigil-replaced-$(date +%Y%m%dT%H%M%S) &&
  cp -p /root/vigil-copy-<time>/vigil /opt/vigil/bin/vigil.new && mv -T /opt/vigil/bin/vigil.new /opt/vigil/bin/vigil
```

Where the upgrade changed the unit or vigil-admin, those of the old binary's commit (`/opt/vigil/bin/vigil version` prints it)
go back by Install's step 3, with its `systemctl daemon-reload`. Then the start, whose first half may say `Unit vigil.service
not loaded`, which is no fault:

```
systemctl reset-failed vigil; systemctl restart vigil
```

Where the new binary had changed the database's schema, the old one refuses the start and changes nothing: `journalctl -u
vigil | grep 'vigil: '` has `a database of schema <n>, and this vigil reads schema <m> alone`. The database's own version,
after `-- Loading resources from /dev/null`, which `sqlite3` says at a terminal:

```
runuser -u vigil -- sh -c 'test -s "$1" && exec sqlite3 -init /dev/null -readonly "$@"' sh \
  /var/lib/vigil/vigil.db 'PRAGMA user_version'
```

Then the copy goes back by Restore. That loses what vigil stored since the upgrade's stop, which stays in the folder that is
put aside.

### An upgrade that changes the schema

Until the switch (server/SPEC.md section 10, stage 27) the schema is edited in place and stays version 1, so no version tells
that it changed, and such an upgrade starts on a new database: after Upgrade's step 3, Restore's step 3 puts the old one aside,
and in Upgrade's step 4 `vigil-admin init` comes before the start, and Install's step 6 after it. Its way back is Restore, and
not the old binary on the new database. The step that upgrades a database to version 2 is not written yet.

## Restore

What vigil stored after the copy is lost to it, and stays in the folder that is put aside. On a new box, Install's steps 1 to
4 and `systemctl enable vigil` come first, without `vigil-admin init`, and nothing is there to stop or to put aside.

1. Where a fuller database may be: the folder's own disk is not mounted, an earlier restore put a folder aside, or somebody
   moved the file.

   ```
   findmnt --target /var/lib/vigil
   ```

   It prints the disk that the folder is on, or nothing where there is no folder. Where it should be another, that disk has the
   database, and what vigil stored since, in a folder that somebody gave to `vigil-admin init`, is beneath it: steps 2 and 3
   come first, then this, which mounts the disk by its line of /etc/fstab, and step 5's start.

   ```
   mkdir /var/lib/vigil && mount /var/lib/vigil
   ```

   Then each database file and log there is, with its size and time; an upgrade's copy is in a vigil.tar, and is not among them:

   ```
   find / -path /proc -prune -o -name 'vigil.db*' -size +0 -ls
   ```

   Which is the fullest, step 4's look tells, with the path of one under /var/lib in place of its own; one elsewhere is made
   ready first, as a backup is, which changes nothing else. A folder under /var/lib goes back by step 7.
2. A stop, its three commands.
3. What is there is put aside:

   ```
   ! find /proc/[0-9]*/fd -lname '/var/lib/vigil/vigil.db*' 2>/dev/null | grep . &&
     aside=/var/lib/vigil-aside-$(date +%Y%m%dT%H%M%S) &&
     mv -T --update=none-fail --no-copy /var/lib/vigil "$aside" && echo "put aside: $aside"
   ```

   It prints `put aside: /var/lib/vigil-aside-<time>`. After `Device or resource busy` the folder is a disk's own, nothing was
   changed, and "A folder that is a disk's own" has this step and the last command of step 5.
4. The copy is made ready beside it. Of an upgrade's copy:

   ```
   ready=/var/lib/vigil-ready-$(date +%Y%m%dT%H%M%S) && install -d -o vigil -g vigil -m 0750 "$ready" &&
     runuser -u vigil -- tar -C "$ready" -xpf - < /root/vigil-copy-<time>/vigil.tar && echo "ready: $ready"
   ```

   Of a backup, whose file of the database may have any name, and any place but under /var/lib, where vigil's user could have
   made it a link to what root alone reads:

   ```
   file=<the database's file> && test ! -s "$file-wal" && test ! -s "$file-journal" &&
     ready=/var/lib/vigil-ready-$(date +%Y%m%dT%H%M%S) && install -d -o vigil -g vigil -m 0750 "$ready" &&
     runuser -u vigil -- sh -c 'umask 0027 && mkdir "$1/blobs" && cat > "$1/vigil.db"' sh "$ready" < "$file" &&
     echo "ready: $ready"
   ```

   Where it prints nothing at all, a log or a journal with bytes in it lies beside the file, which lacks the last writes without
   it. The two go together, once no process has them open, from a place that is not under /var/lib either:

   ```
   file=<the database's file> && log=<-wal or -journal> &&
     ready=/var/lib/vigil-ready-$(date +%Y%m%dT%H%M%S) && install -d -o vigil -g vigil -m 0750 "$ready" &&
     runuser -u vigil -- sh -c 'umask 0027 && mkdir "$1/blobs" && cat > "$1/vigil.db"' sh "$ready" < "$file" &&
     runuser -u vigil -- sh -c 'umask 0027 && cat > "$1"' sh "$ready/vigil.db$log" < "$file$log" && echo "ready: $ready"
   ```

   Each prints `ready: /var/lib/vigil-ready-<time>`. Where it does not, what it says is mended, the folder it began is
   deleted and it is given again. A backup's blobs/ is empty then, and is filled from its archive, which does not lie under
   /var/lib either:

   ```
   runuser -u vigil -- tar -C /var/lib/vigil-ready-<time> -xzpf - < <the archive of blobs/>
   ```

   or, with no archive, from the folder that was put aside, once step 3 has done so and where that has one:

   ```
   runuser -u vigil -- cp -aT /var/lib/vigil-aside-<time>/blobs /var/lib/vigil-ready-<time>/blobs
   ```

   or stays empty, as vigil does not start without the folder. A body is written under a new key and never changed, so a
   file that the database does not name is swept with its day; what vigil does with a row whose file is missing, Backup says.

   Then it is looked at:

   ```
   runuser -u vigil -- sh -c 'test -s "$1" && exec sqlite3 -init /dev/null -readonly "$@"' sh \
     /var/lib/vigil-ready-<time>/vigil.db "PRAGMA integrity_check; SELECT count(*) FROM projects;
     SELECT count(*), (SELECT datetime(max(received_at) / 1000000.0, 'unixepoch', 'subsec') FROM batches) FROM releases"
   ```

   It prints `ok`, how many projects there are, and `<releases>|<the newest batch's time>`, which step 6 is held to; at a
   terminal Debian's `sqlite3` prints `-- Loading resources from /dev/null` first, which is no fault of the copy. After `attempt
   to write a readonly database` a -journal lies beside it, and the same without `-readonly` takes that in. Where its
   first line is not `ok`, or it prints `0` projects or nothing at all, this is no copy to go back to, and another is made ready.
5. The binary that the copy goes with, and its unit, before the copy has its name, so that no start in between has another
   binary run on it. Those of an upgrade's copy go back by Upgrade's way back, but for its stop and its start, and not where
   that way was tried and they are in place. A backup has none. The installed one refuses a database of another version;
   until the switch, Upgrade's step 1 tells, from the commit that vigil ran as the backup was made, whether the schema changed.
   Then the name:

   ```
   sync && mv -T --no-copy /var/lib/vigil-ready-<time> /var/lib/vigil
   ```

   It prints nothing. It takes the place of an empty folder, which systemd makes where vigil was started meanwhile, and not of
   one that holds anything: after `Directory not empty`, steps 2 and 3 are given again, and then this. Then the start:

   ```
   systemctl reset-failed vigil; systemctl start vigil
   ```
6. What vigil runs on: the first command of A stop, and then

   ```
   runuser -u vigil -- sh -c 'test -s "$1" && exec sqlite3 -init /dev/null -readonly "$@"' sh \
     /var/lib/vigil/vigil.db "SELECT count(*), (SELECT datetime(max(received_at) / 1000000.0, 'unixepoch', 'subsec')
     FROM batches) FROM releases"
   ```

   It prints step 4's last line, or more releases and a later time by what came since. Where the copy is older than
   `keptDays`, the start's sweep took its batches, and there is no time until one comes.
7. The folder that was put aside goes back by steps 2 and 3, and then from step 4's look on, with its name in place of
   vigil-ready-<time> and the binary that it ran on, whose `version` prints its commit, in place of the copy's: the installed
   one where no other took its place since, a /opt/vigil/bin/vigil-replaced-<time> where the way back did that, and the upgrade's
   copy's after "An upgrade that changes the schema". It holds users' data, and is deleted by hand once nobody goes back to it,
   as are a vigil-replaced-<time> that it ran on and a vigil-ready-<time> that was not taken.

### A folder that is a disk's own

Its files are moved one by one, by vigil's user, into a folder inside it and out of one, and vigil.db is the first to leave and
the last to come: cut short in between, a vigil that starts finds no database and refuses, where it would run on a vigil.db
without its log. In place of step 3's command:

```
! find /proc/[0-9]*/fd -lname '/var/lib/vigil/vigil.db*' 2>/dev/null | grep . &&
  runuser -u vigil -- sh -c 'cd "$1" && aside=aside-$(date +%Y%m%dT%H%M%S) && mkdir -m 0750 "$aside" &&
    mv --update=none-fail vigil.db* blobs "$aside" && echo "put aside: $1/$aside"' sh /var/lib/vigil
```

Where it was cut short, what is left of vigil.db-wal, vigil.db-shm and blobs/ is moved into that same aside-<time>, and not
into a second. Step 4 then makes /var/lib/vigil/ready-<time> (`runuser -u vigil -- mkdir -m 0750` for the `install`), and looks at
it there. In place of the `mv` of step 5, which is given again where it was cut short:

```
sync && runuser -u vigil -- sh -c 'cd "$1" && find "$2" -mindepth 1 -maxdepth 1 ! -name vigil.db \
  -exec mv --update=none-fail -t . {} + && mv --update=none-fail "$2/vigil.db" .' sh /var/lib/vigil ready-<time>
```

AcceptanceTests' RunbookCommandsTests give the commands from "A stop" to "Backup" on Linux, with stand-ins for `systemctl`,
`runuser`, `mount`, `sync` and the owners of `install`. What nobody ran: the box, systemd's own stop and folder, the unit's own mount
namespace, root beside a user `vigil`, and a disk that is mounted at the folder.

## A log without its database

The look before a stop finds that vigil runs on another file than /var/lib/vigil/vigil.db, on an emptied one, or with
another log than the one beside it; or a command of vigil's refuses vigil.db as missing or emptied while its log is there.
What vigil stored may then be whole in that one running vigil alone, which answers from the lost file until it ends, with
some 500s among its answers.

- Nobody stops or restarts vigil, nor the box: a deleted file lives as long as a process has it open, and is gone with the
  last.
- Nobody moves a file back to the path: without its log it lacks the last writes, and a log that lies there may be another
  file's.
- Nobody gives `sqlite3` the path, but by this runbook's own commands, which look first whether the file is there and holds
  anything (`test -s`): beside a file that is missing or empty, SQLite deletes the log at the first statement that reads.
- Whoever mends it looks, before anything else, at the files that vigil has open, by the first command of A stop. No way to
  put a database together from them is given here, as nobody tried one.
- Without that, `systemctl stop vigil` gives up what that vigil alone has: at worst everything since the last backup. How
  often one is made is yours to set. After that stop, Restore's step 4's look, on /var/lib/vigil/vigil.db, tells how much is
  there, before an earlier copy goes back by Restore. A database whose log alone was deleted or replaced is whole as a rule, as
  SQLite writes the log that it holds into the file as the last connection closes. One that was moved within its disk is
  whole again once it is moved back beside the log that was left at the path.

## Backup

The database first, then blobs/: a row is written after its file and deleted before it, so every file that a row of
the copy names was there when the copy was made. `project delete` takes a project's files before its rows, so none is
run beside a backup, and one that stopped midway is ended first, by the same command.

As root, while vigil runs, the first command of A stop: where vigil runs and it does not print the three files as it says there,
vigil has another database than the one that would be copied, and no backup is made. Then:

```
backup=/root/vigil-backup-$(date +%Y%m%dT%H%M%S) && mkdir -m 0700 "$backup" &&
  runuser -u vigil -- sh -c 'test -s "$1/vigil.db" && made=$(mktemp -d "$1/backup-XXXXXX") && trap "rm -rf $made" EXIT &&
    sqlite3 -init /dev/null -readonly "$1/vigil.db" "VACUUM INTO \"$made/vigil.db\"" >&2 && cat "$made/vigil.db"' \
    sh /var/lib/vigil > "$backup/vigil.db" && echo "backed up: $backup"
```

It prints `backed up: /root/vigil-backup-<time>`; where it does not, what it says is mended, and the folder it began is
deleted. The disk of /var/lib/vigil and that of /root each need the room of the database. One that was killed leaves a
/var/lib/vigil/backup-…, which vigil's user deletes (`runuser -u vigil -- rm -r`).

```
runuser -u vigil -- tar -C /var/lib/vigil -czf - blobs > /root/vigil-backup-<time>/blobs.tar.gz
```

It prints nothing, or `File removed before we read it` or `file changed as we read it` of what vigil deleted or added
meanwhile, which is no fault. The folder then goes to another machine, and comes back by Restore.

`VACUUM INTO` copies one consistent snapshot of the live WAL database in a single read transaction while vigil keeps
writing; the CLI's `.backup` starts over each time another connection writes, which ingest does all the time. vigil's user
makes it and root's shell alone writes it to root's folder, so root opens no path which that user could have made a link of.

A row of the copy may name a file that is not in the archive, as vigil deleted it between the two commands: the body of
a report it read then and does not keep, the bodies of a day it swept. With vigil stopped for both commands there is no
such row, but for those of a project whose deletion ran beside the backup or had stopped midway before it. A restore with no
archive lacks more of them. After a restore, vigil does this with such a row:

- A report that was not read yet when the database was copied: it is never read, and is in no group and no count. The
  journal says `worker: not read`, with the reason `bodyMissing`.
- A report that was read, and whose body was kept: its group and its counts stand. Only the `event` tool, which shows
  the body, fails for it, with a 500 and `api: unexpected` in the journal.
- A symbol file: a report that needs it waits and is tried again, each wait longer than the last (at most a day), with
  `worker: failed` in the journal each time. Once the file is uploaded again, the next try reads the report.

## What a stop and a kill lose

- `systemctl stop` (SIGTERM): nothing. serve exits 0 once the requests under way, the write
  under way (the daily sweep's is the longest) and the report being read have ended: mostly within a second, and up to
  `TimeoutStopSec` (deploy/vigil.service) where a sender is slow or a report is long to read, past which systemd kills it.
  Reports still waiting are read at the next start, as is one whose reading the stop cut off, and that counts nothing
  against it: serve takes the reading back at the signal. In two cases it counts as one that ended vigil. Where the
  database takes no write then, a full disk's, the journal says `worker: reading not taken back`. Where a write under way
  lasts past `TimeoutStopSec`, taking the reading back waits for it until systemd kills vigil, and vigil writes no line of
  that; the next start counts the reading (`worker: reading did not end`).
- A kill -9, a power loss, a watchdog kill: nothing that was answered 2xx, but for a power loss soon after a kill that
  came between the making of a folder and its flush, or after a flush of it that failed (server/SPEC.md, section 4). A
  batch, its session, its counts and its reports are one transaction, and a waiting report is read at the next start, but
  for one whose reading such ends cut off `maxUnendedReadings` times (server/Sources/Service/Worker.swift): it is given up,
  its body deleted (`worker: not read`, `neverEnded`).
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
- `worker: reading did not end` (`report`, `times`): written before a start's first reading, where the vigil before it was killed or crashed
  while it read this report, for the `times`th time; systemd's own lines before it say how it ended (`oom-kill`,
  `status=4/ILL`). A stop in order writes none. At `maxUnendedReadings` the report is given up (`worker: not read`).
- `worker: reading not taken back` (`error`): the database failed as vigil stopped; where a report was being read, the next
  start counts that reading as one that ended vigil.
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
  refused; `token` once it was read, `project` when the request named one. A body that MCP does not read is answered 200
  with a JSON-RPC error, whatever its `status` here. A release step's missing part that vigil refused is
  one of these lines, or an `api: unexpected` one where the server failed; with neither, it never reached vigil: it was
  not sent, or a proxy in front of vigil answered it (a 413: Install, step 4).

**info**: what was stored and decided.

- `ingest: stored` (`project`, `batch`, `lines`, `operations`, `past_keep`, `reports`, `duplicate_reports`, `unreadable`,
  `app_binaries_left_out`, `device_texts_cut`, `session`, `deploy`?): an app's batch; `deploy` when it made one.
  `app_binaries_left_out` counts the names its launch listed past what one is kept with (`maxAppBinaries` and
  `maxBinaryNameBytes`), whose frames are read as the platform's are, and `device_texts_cut` how many of its OS version
  and device model were cut to `maxDeviceTextBytes`: 0 of both is what an app's own launch has, unless it embeds more
  frameworks than that or its device says itself in hundreds of bytes. `past_keep` counts the problem operations from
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
- `worker: not read` (`report`, `reason`): a report that will not be read, and why (a case of `Unresolved` in
  server/Sources/Domain/Report.swift). `neverEnded` is one whose readings ended vigil, each said by `worker: reading did not end`.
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
  json_extract(commits,'$[0]') AS newest,
  (SELECT json_group_array(kind || ' ' || debug_id || ' ' || COALESCE(binary, '')) FROM release_debug_ids
  WHERE release_id = releases.id) AS debug_ids
FROM releases WHERE service_id IN (SELECT id FROM services WHERE project_id = ?);
```

7. Who moved a finding, with which words (`author` is a token's name, or `vigil`):

```sql
SELECT id, project_id, subject, state, datetime(opened_at/1000000,'unixepoch') FROM findings;
SELECT finding_id, datetime(at/1000000,'unixepoch'), author, entry FROM finding_log ORDER BY id;
```

8. Reports waiting or failed, which of them is being read, and how many readings of each ended vigil. One that is read for
   minutes holds those behind it, and a stop in order counts nothing against it: `systemctl kill -s SIGKILL vigil` ends
   its reading as a crash does, and `maxUnendedReadings` of those give it up:

```sql
SELECT id, service_id, kind, datetime(received_at/1000000,'unixepoch'), datetime(next_try_at/1000000,'unixepoch'),
  substr(symbolication,1,120), is_being_read, unended_readings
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
