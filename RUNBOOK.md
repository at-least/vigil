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

Memory: 2 GiB available for vigil, beside what the box's other services take: `free -m` has it under `available`. vigil holds some
50 MiB while nothing comes and 1.5 GiB at the most whatever comes, to which `MemoryMax=` of deploy/vigil.service holds it, and a
command of `vigil-admin` beside it takes under 100 MiB of the rest and has the same bound for itself. What vigil holds is bounded by its parts, whose sum
`whatServeMayHoldFitsTheMemoryThatTheRunbookAsks` (server/Tests/HTTPTests/MemorySumTests.swift) keeps under that line: it prints each part and how it was
measured. The largest is a symbol file, which is read whole for each report that names it: one report's files, or one upload's, are read at a time, and take `maxBytes`
(server/Sources/Budget/WorkBudget.swift) at the most with what is made of them, themselves counted. What a reading took goes back to the system after it. An upload that is still
coming, or waits for its turn, is on the disk alone, of which `mostUploads`
(server/Sources/HTTP/Symbols.swift) take `symbolFileLimitBytes` each at the most, beside the files that are kept.

At the bound Linux kills vigil and no other program of the box. No input is known that brings it there, so it is a fault of vigil's, or a line of the box's drop-in
that lowers the bound. `journalctl -u vigil` then has systemd's `Failed with result 'oom-kill'`; systemd starts it again after 2 s, and what was answered 2xx is
stored. Where a report was being read, the new vigil writes `worker: reading did not end` with the report and how many of its readings ended so, and reads it again.
After `maxUnendedReadings` (server/Sources/Service/Worker.swift) of them the report is given up (`worker: not read`, reason
`neverEnded`), its body deleted, and the next is read. The same comes of a box that runs out as a whole, where Linux takes vigil before the
other programs (`OOMScoreAdjust=`): then `journalctl -k` names what else was large, and the box needs more memory. `systemctl show -p MemoryCurrent,MemoryPeak vigil`
prints what vigil holds and the most that it held since its start, with the files that Linux keeps in memory for it and gives back.

A box with more memory lets vigil read larger files by a build of its own, in one change: `maxBytes`, by which a native file's crash has its names, and
`symbolFileLimitBytes`, past which an upload is refused, and `MemoryMax=` in deploy/vigil.service by as much as `maxBytes`
grew. For more callers at once it is `appBytesHeld` and `keyedBytesHeld` (server/Sources/HTTP/Bodies.swift, which says how many bytes
each byte of them takes), with as much more in `MemoryMax=`. The test of the sum says where the line is too low for the constants. The line alone, in a drop-in, brings nothing.

Where the starts of vigil come close enough together (`StartLimitBurst` of them in `StartLimitIntervalSec`,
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

`vigil-admin` takes the user and group, the settings file, the binary, the state directory with its mode and the bounds of the memory from the
unit as systemd has it, so they are written in the drop-in alone. `systemctl cat vigil` prints the unit with its drop-ins.

How long vigil's lines are kept is the machine's to say, for every program on it: vigil writes them to its journal, and sets and
checks nothing of it. A server's log is kept 60 days and no more than a size, whichever comes first, by
/etc/systemd/journald.conf.d/retention.conf, where the size is chosen by the box's disk:

```
[Journal]
MaxRetentionSec=60day
MaxFileSec=1day
SystemMaxUse=<size, as 20G>
SystemMaxFiles=1000
```

journald deletes whole files, each once its oldest line is past `MaxRetentionSec=`, and the newer lines in it go with it. A file
takes lines for `MaxFileSec=`, a month by default, with which some lines would go after 30 days: with a day each is kept 59 days at
the least. `SystemMaxFiles=` is 100 by default, which a file a day, and one more for each user who has a journal, may pass before
60 days. Past the size the oldest files go sooner, and so they do where the disk has less free than `SystemKeepFree=`, by
default 15 % of it and 4 GB at the most. As root, the first line applies the file, and the others show what holds: the settings, each
file's own under its name, then the size that journald keeps to and what it uses:

```
systemctl restart systemd-journald
systemd-analyze cat-config systemd/journald.conf
journalctl -u systemd-journald -o cat | grep 'System Journal' | tail -1
journalctl --disk-usage
```

### 4. Settings: /etc/vigil/vigil.env (root, 0600)

```
DATABASE_PATH=/var/lib/vigil/vigil.db
PUBLIC_URL=https://vigil.example.com
CALLER_ADDRESS_HEADER=Vigil-Caller
```

- *Unchecked from here*: the box's Caddyfile forwards vigil.example.com to 127.0.0.1:9003, by one of the two site blocks of
  `CALLER_ADDRESS_HEADER` below.
- `CALLER_ADDRESS_HEADER` names the header in which the proxy in front writes a caller's address. By it one address has
  `callsPerAddressPerSecond` (server/Sources/Domain/Ingest.swift) of the calls that a project's app keys make in a second, so that one machine with a
  key taken out of an app does not use up the calls of all its phones (server/SPEC.md 6.1). Without the setting calls are counted
  by project alone, and each start says so (`serve: calls counted by project alone`). The proxy writes the header on every
  request, in place of what the caller sent under that name. vigil reads it on a connection from 127.0.0.0/8 or ::1 alone, so the proxy
  runs on the box and reaches vigil at 127.0.0.1 or ::1. From a proxy elsewhere, or one on the box that reaches vigil by another address
  of the box, all callers count as the one address that the proxy calls from, and no line of the journal says so: check b below shows it. Change the site block first and
  the setting after it, as calls that come without the header share the part of one address. Both forms change one site, and no
  global option of Caddy's.

  Where callers reach Caddy directly, `header_up` sets the header to the address of the connection:

  ```caddyfile
  vigil.example.com {
  	reverse_proxy 127.0.0.1:9003 {
  		header_up Vigil-Caller {remote_host}
  	}
  }
  ```

  Behind a content network that address is the network's, which many callers share. The network says who called in a header of
  its own (Cloudflare's is `CF-Connecting-IP`), which is taken on connections from the network's published addresses alone:
  whoever reaches Caddy past the network could write that header, and counts by `{remote_host}`. With Cloudflare's addresses of
  2026-12-26; https://www.cloudflare.com/ips/ has today's, and a caller through one that is missing here counts as that address:

  ```caddyfile
  vigil.example.com {
  	@network remote_ip 173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22 2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32 2a06:98c0::/29 2c0f:f248::/32
  	handle @network {
  		reverse_proxy 127.0.0.1:9003 {
  			header_up Vigil-Caller {header.CF-Connecting-IP}
  		}
  	}
  	handle {
  		reverse_proxy 127.0.0.1:9003 {
  			header_up Vigil-Caller {remote_host}
  		}
  	}
  }
  ```

  Once vigil runs and has a project (step 6), two checks show that the setting is in force and that a value sent from outside does not
  count. Each sends calls that store nothing, with a value that is no address, in bash.

  a. The setting is in force. On the box, as root, past the proxy, to vigil's own port. The cursor is the place in the journal where the
     look begins, so no line of a call before is in it; the first `sleep` lets such a line, which may come a second late, be written:

  ```bash
  sleep 2; seen=$(mktemp); journalctl -u vigil -n 1 --cursor-file="$seen" > /dev/null
  curl -sS -o /dev/null -w '%{http_code}\n' -H 'Vigil-Caller: rubbish' -H @<(printf 'Authorization: Bearer <the app ingest key>\n') -d '{}' http://127.0.0.1:9003/v1/SendBatch
  sleep 2; journalctl -u vigil --cursor-file="$seen" -o cat | grep '"found":"noAddress"'; rm "$seen"
  ```

     It prints 400 and a line with `"found":"noAddress"` and `"header":"Vigil-Caller"`. No line means that the setting is not in force: it is
     not in vigil.env, or vigil was not started again since. Another header in the line is the one that the proxy has to write. A 401 or 403 says
     that the key is no app's key of this vigil, a 429 that the second's calls were used up: neither shows anything, so mend the key or
     give it again.

  b. What the proxy writes. On the box, as root (`tcpdump` is of debian/packages.txt's `# server`), this shows the header as it goes to vigil
     over loopback. It shows the addresses of all callers on the terminal, so its output is kept nowhere, and it is ended (Ctrl-C)
     after the one call:

  ```bash
  tcpdump -l -i lo -A 'tcp dst port 9003 and (src net 127.0.0.0/8 or src host ::1)' | grep --line-buffered -aiE '^(user-agent: header-check|vigil-caller:)'
  ```

     While it runs, one call is sent from another machine whose public address is known (with `-4` or `-6` where that is known of one
     kind alone):

  ```bash
  curl -sS -o /dev/null -w '%{http_code}\n' -A header-check -H 'Vigil-Caller: rubbish' -H @<(printf 'Authorization: Bearer <the app ingest key>\n') -d '{}' https://vigil.example.com/v1/SendBatch
  ```

     curl prints 400, and the box shows `User-Agent: header-check` and beside it `Vigil-Caller:` once, with that machine's address. Else:
     - nothing at all, though curl printed 400: the proxy does not reach vigil from 127.0.0.0/8 or ::1, so all callers count as one. Have its
       `reverse_proxy` name 127.0.0.1:9003;
     - `rubbish`, or no `Vigil-Caller:` beside it: the site block that took the call has no `header_up` of that header;
     - `Vigil-Caller:` twice: the header is added (`+Vigil-Caller`) and not set;
     - an address of the content network: the first site block is used where the second belongs, or the network's addresses in the second are
       not today's;
     - an empty `Vigil-Caller:`: the network does not send the header that the second site block names.

     Behind a content network it is done once more past the network, with `-H 'CF-Connecting-IP: rubbish' --resolve
     vigil.example.com:443:<the box's address>` after `curl`: it shows that machine's address again. `rubbish` there means that the
     network's header is taken from anybody.
- A proxy in front of vigil may take smaller bodies than vigil does, and then answers a large symbol file with a 413
  before vigil has seen it: curl prints the proxy's page, and the journal says nothing. Cloudflare's limit is 100 MB on
  its Free and Pro plans, a little less than vigil's `symbolFileLimitBytes` (server/Sources/HTTP/Symbols.swift), and more on the others
  (https://developers.cloudflare.com/support/troubleshooting/http-status-codes/4xx-client-error/error-413/). vigil's own
  refusal is a 400 that names its limit. A machine that has ssh to the box sends the file past the proxy: while `ssh -N
  -o ExitOnForwardFailure=yes -L 9003:127.0.0.1:9003 root@vigil.example.com` runs there, the call that `project create`
  printed goes to `http://127.0.0.1:9003/api/v1/symbols?project=<project>`. Where the proxy hides the box's address, ssh
  is given that address and not the name.
- A proxy that keeps a connection to vigil open between two requests for longer than `idleTimeout`
  (server/Sources/HTTP/Connections.swift) at times sends a request on one that vigil is closing, and answers it with a 502:
  give it a shorter time. Caddy's default (`keepalive` of `reverse_proxy`) is shorter.
- Optional: `BLOB_DIR` (default blobs/ beside the database; elsewhere it needs `ReadWritePaths=` in step 3's drop-in; it is
  one database's alone, as a start deletes every symbol file in it that its database does not name), `LISTEN_ADDR` (default 127.0.0.1:9003), `LOG_LEVEL` (the libraries' records: trace, debug,
  info, notice, warning, error or critical; default notice).
- Never `CLOCK_FILE`, `WORKER_OFF`, `DATABASE_FAILS_WHILE` or `READING_HELD_WHILE`: they are the tests' levers,
  and serve writes `serve: test levers set` (warning) when one is set.
- A setting vigil cannot work with stops the start with one line on stderr, exit 2:
  `journalctl -u vigil | grep 'vigil: '` names the setting, its value and the fix. systemd starts vigil again after it, until it
  gives up. Where `DATABASE_PATH` has no database file, an empty one or a log alone, or the file or its log may have been
  moved, deleted or replaced as the start opened the database, the start ends with the status that `RestartPreventExitStatus=` of deploy/vigil.service names, and systemd makes no
  other: the next one could open what is there as if nothing was lost. Such a line is read before vigil is started again. A
  vigil that loses its database as it runs ends with that status too ("A log without its database").

### 5. Start

```
vigil-admin init                               # once: the database and blobs/
systemctl enable --now vigil
curl -fsS http://127.0.0.1:9003/health            # ok, 0 reports waiting
journalctl -u vigil -o cat | tail
```

vigil-admin's run makes /var/lib/vigil (0750), as the unit does. It is a folder and never a mount point, as Restore puts it aside by
one rename, which a mount point refuses. A disk for vigil's data is mounted elsewhere, and vigil's folder is `<mount point>/vigil`
inside it, made by hand before each `init` with the user, the group and the mode of /var/lib/vigil: `DATABASE_PATH` in vigil.env and
`ReadWritePaths=` in step 3's drop-in name it, and /var/lib/vigil is still made and stays empty. `init` makes the SQLite file in
vigil's folder (0640), its schema, and blobs/. No other command makes them: every command that opens the database refuses a
`DATABASE_PATH` where no database is, or a `BLOB_DIR` that does not exist, so a path written wrong in vigil.env never starts an
empty database. systemd starts no other vigil after a start that was refused for the missing database. Every command that opens the database, and `init`, refuses a path where the database's file is missing and its -wal
or -journal, with bytes in it, is still there. Every such command but `init` refuses an emptied file beside such a -wal in the same
words, and `init` refuses any path that holds a file. Nothing is changed, and the refusal says what is done, by "A log without
its database". The journal of a first start, each line one JSON object:

```
{"batches":0,"counted_days":0,"days":0,"duration_ms":0,"groups":0,"hours_folded":0,"level":"info","longest_step_ms":0,"msg":"sweep","pages":0,"problems":0,"releases":0,"reports":0,"run_ends":0,"runs":0,"time":"2026-12-11T10:18:29.172Z"}
{"level":"info","msg":"serve: caught up","time":"2026-12-11T10:18:29.173Z"}
{"host":"127.0.0.1","level":"info","msg":"serve: listening","port":9003,"time":"2026-12-11T10:18:29.220Z","version":"03fc2c40"}
```

`version` is the commit the binary was built from, as `vigil version` prints it.

### 6. Seed

`vigil-admin <command>` (as root) runs the CLI with the service's settings and user; `vigil-admin help`
lists the commands. One that is refused as another connection "held this file's write lock", as may be while the daily sweep
deletes a backlog (`sweep` in the journal), is given again. A project's and a token's name is a lower-case letter, then lower-case letters, digits and
hyphens, at most `maxNameLength`.

```
vigil-admin project create shop                   # prints its app key, the SDKs' calls, CI's two curl calls and a server's deploy step's
vigil-admin key create shop --kind server         # a server's key, for its environment; key list prints the configuration that reads it
vigil-admin token create shop-ci --scope ci       # the release steps: an app's registers service=ios or android, a server's deploy step its server's name
vigil-admin token create claude                   # agents: VIGIL_TOKEN, and MCP
```

A project is one codebase: its iOS and Android apps are its services `ios` and `android`, and each of its servers is one
by the name its SDK is configured with. A service is made by the first batch or registration that names
it, and `vigil-admin service list shop` shows them with the kind of each. Each token is shown once: keep it where the CI
and the agents read theirs. Revoking a shipped app's ingest key stops every installed
build that carries it: `vigil-admin key revoke` takes the key as a line of its input, not among its words. From another
machine it is run by `ssh -t`: without `-t` it asks nothing, and a Ctrl-C there ends the input and revokes the key.

A binary the app ships that has no symbol file and never will (a vendor's library shipped stripped) is declared
symbol-less, by the file name that `vigil status` shows (its `noSymbolFile` line has the command; ASCII letters, digits and
`._+-`). Until then each of its crashes is in no group; from then on its crashes are groups, told by the binary's name and
offset. Errors already read stay as they were read.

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
curl -X POST https://vigil.example.com/v1/SendBatch \
  -H 'Content-Type: application/json' -H @<(printf 'Authorization: Bearer <the app ingest key>\n') \
  -d '{"batchID":"<a lowercase UUID>","sentAt":<now in ms>,"launch":{"installID":"dec0de00-0000-4000-8000-000000000001","version":"deploy-check","build":"<vigil version>","environment":"deploy-check","osVersion":"0","deviceModel":"curl","platform":{"android":{}},"startedAt":<now in ms>},
       "launchStart":false,
       "records":[{"androidExit":{"before":[],"exit":{"reason":10,"status":0,"importance":100,"pssKB":0,"rssKB":0,"at":<now in ms>,"processName":"deploy-check","pid":1}}}]}'
```

It answers 200 and `{"batchID":"<the batch's>"}`; a 200 without it is Caddy's, not vigil's: its route to
127.0.0.1:9003 is missing (step 4). `at` or `pid` must differ from an earlier check's (a report is stored once), as must
`batchID`. The body is sdk/swift/Schema/v1's `SendBatch` input: a key left out is answered 400, unless its field is
written `T?` there.

A 429 whose words begin "this call is of a new release" says that vigil works and that nothing is wrong with it: the day's calls
named as many new releases as vigil makes of an app in a day (`maxNewReleasesPerDay`), as anyone who has the app can, and the
check's is one more. The check's release is registered, with a commit that no build is made from, and the batch is sent again:

```
printf '%040d\n' 0 | curl --fail-with-body --data-binary @- -H @<(printf 'Authorization: Bearer <a ci token>\n') \
  "https://vigil.example.com/api/v1/releases?project=<the key's project>&service=android&version=deploy-check&build=<vigil version>"
```

Its row stays, as no sweep takes a registered release.

Once it answered 200:

```sql
SELECT r.id, r.kind, r.symbolication, r.counts, l.launch FROM reports r JOIN batch_launches l ON l.id = r.launch_id
WHERE r.instance = 'dec0de00-0000-4000-8000-000000000001';
```

```
1|androidExit|{"done":{"_0":{"exceptions":[],"outcome":"other"}}}|0|{"appBinaries":[],"deviceModel":"curl","osVersion":"0"}
```

and the journal has `ingest: batch stored` with `"launches":0` and `"reports":1`, then `worker: symbolicated`. Each check
leaves a `releases` row `deploy-check` of its build, which the sweep takes once no call named it for the kept days, where nobody registered it.

## A stop

Upgrade and Restore stop vigil by these two commands. All from here to Backup is given as root, in bash, one command at a time, and
is for the default folder: a box whose folder is `<mount point>/vigil` (Install's step 5) has the mount point for /var/lib, and one
whose `DATABASE_PATH` or `BLOB_DIR` is elsewhere treats that folder, or the two together, the same way. Nobody ran it on a real box:
AcceptanceTests' RunbookCommandsTests run it with stand-ins for systemd and root.

First, the files that the running vigil has open, each after its size:

```
{ find -L /proc/$(systemctl show --property=MainPID --value vigil)/fd -maxdepth 1 -type f -printf '%s ' -exec readlink {} \; || true; } | sort -u
```

It prints /var/lib/vigil/vigil.db, vigil.db-shm and vigil.db-wal, at times a file of blobs/, and one that grew during the look by
both its sizes. Where one of the three is missing, it is given again, as a vigil just started may not have them open yet. Where one
is still missing, has another path or `(deleted)` after it, or vigil.db is of 0 bytes, vigil has lost its database: the stop is
given all the same, which then writes to none of them, leaves a vigil.db-lost beside them and prints `failed`, and "A log without
its database" comes before anything else.

The look does not show a log that somebody emptied while vigil ran (`>`, `truncate`, a clean-up of a full disk). Until vigil's
reads fail of it (`database: lost`), the stop may break vigil.db, and so may vigil as it runs on, once it writes its grown log into
the file: until one of the two, vigil.db is whole but for its last writes. So before any stop
`runuser -u vigil -- cat /var/lib/vigil/vigil.db > /root/vigil-emptied-log-$(date -u +%Y%m%dT%H%M%S).db`
is given at once. Then vigil is stopped, and Restore follows from its step 3 on, with that file as the backup and the blobs/ of the
folder that was put aside. Where step 4's look does not print `ok` of it, the last backup is taken.

`/proc/0/fd: No such file or directory` says that vigil does not run. The same of a `/proc/<number>/fd/<n>` is a file or a connection
that vigil closed during the look, and no fault.

```
systemctl stop vigil; systemctl show --property=ActiveState,MainPID vigil
```

It prints `MainPID=0` and `ActiveState=inactive`, or `failed` where vigil failed before or its stop took too long, and is given
again while it prints anything else.

A command below that does not print what is said of it has not done it: what it says is mended, a vigil-copy-, vigil-ready- or
vigil-backup-<time> that it began is deleted, and it is given again. A vigil-aside-<time> is never deleted for this, as it is the
database itself: where the one that this step began is there and /var/lib/vigil is not, Restore's step 3 was done.
`held by /proc/<number>/fd/<n>` says that this process has the database open: vigil, started again, is stopped again, and a
`vigil-admin` or a `sqlite3` is waited for. `held by /var/lib/vigil/vigil.db-lost` says that vigil lost this database, and
"A log without its database" comes before anything else. After a loss of power systemd starts vigil by itself: whatever was under way begins
again with these two commands, and a vigil-ready-<time> made before it is deleted and made anew.

## Upgrade

1. While vigil runs, Install's step 2a, which puts the new binary beside the installed one. Then whether a binary has the schema
   of a database:

   ```
   binary=/opt/vigil/bin/vigil.new; database=/var/lib/vigil/vigil.db; made=$(mktemp -d) &&
     sql="PRAGMA user_version; SELECT replace(sql, char(10), ' ') FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY name" &&
     DATABASE_PATH="$made/vigil.db" PUBLIC_URL=http://127.0.0.1 "$binary" init > "$made/said" &&
     its=$(sqlite3 -init /dev/null "$made/vigil.db" "$sql") &&
     there=$(runuser -u vigil -- sh -c 'test -s "$1" && exec sqlite3 -init /dev/null -readonly "$@"' sh "$database" "$sql") &&
     rm -r "$made" && { diff -b <(echo "$there") <(echo "$its") && echo 'same schema' ||
       { test $? = 1 && echo 'another schema'; }; }
   ```

   It prints `same schema`, or what differs, `<` the database's and `>` the binary's, and `another schema`. An index on a `<` line
   alone, which the database has and the binary does not, as one that somebody made by hand, is no other schema, and counts as
   `same schema` wherever this look is asked for. One on a `>` line is vigil's own and missing, and a query that names it fails:
   that is another schema. It compares the tables and not the JSON in them: where a commit between the two says that former JSON is
   not read (in the checkout, `git log --grep='former JSON is not read' <commit>...<commit>`, of those that `vigil version` prints),
   that is another schema too. After another schema this upgrade starts on a new database, as nothing upgrades one before the switch
   (server/SPEC.md section 10, stage 27): Restore's step 3 comes after step 3 here, `vigil-admin init` between step 4's binary and
   its `restart`, and Install's step 6 last.
2. A stop, its two commands.
3. The copy, of the whole folder and of the binary that ran on it:

   ```
   held=$(find /proc/[0-9]*/fd -lname '/var/lib/vigil/vigil.db*' 2>/dev/null
     find /var/lib/vigil -maxdepth 1 -name vigil.db-lost 2>/dev/null; true) &&
   { test -z "$held" || ! echo "held by $held"; } && { test -s /var/lib/vigil/vigil.db || ! echo 'nothing to copy'; } &&
     copy=/root/vigil-copy-$(date -u +%Y%m%dT%H%M%S) && mkdir -m 0700 "$copy" &&
     runuser -u vigil -- tar -C /var/lib/vigil -cf - . > "$copy/vigil.tar" &&
     cp -p /opt/vigil/bin/vigil "$copy/vigil" && sync && echo "copied: $copy with $("$copy/vigil" version)"
   ```

   It prints `copied: /root/vigil-copy-<time> with vigil <commit>`, the commit that the copy goes back to. It needs the room that
   `du -sh /var/lib/vigil` prints. Nothing is copied while a vigil.db-lost is there, as what a loss left is no copy to go back to.
   After `nothing to copy`, where no `copied:` was printed before, "A log without its database" comes first; else the database was
   put aside before a loss of power: the copy made then stands, and step 4 follows.
4. Install's step 2b, and step 3 where the unit or vigil-admin changed. Then this, and the deploy check:

   ```
   systemctl restart vigil
   ```

### The way back

Where this upgrade put a folder aside, nothing below is done: that folder, by the name that Restore's step 3 printed, goes back by
Restore's step 7. Else Upgrade's step 1's look again, with `binary=/root/vigil-copy-<time>/vigil`: `another schema` means that
`<time>` is of another copy.

After `same schema` the old binary runs on the present database and nothing is lost. A stop, its two commands, and then:

```
ln /opt/vigil/bin/vigil /opt/vigil/bin/vigil-replaced-$(date -u +%Y%m%dT%H%M%S) &&
  cp -p /root/vigil-copy-<time>/vigil /opt/vigil/bin/vigil.new && sync && mv -T /opt/vigil/bin/vigil.new /opt/vigil/bin/vigil
```

Where the upgrade changed the unit or vigil-admin, those of the commit that `/opt/vigil/bin/vigil version` prints go back by
Install's step 3. Then this, whose first half may say `Unit vigil.service not loaded`, no fault:

```
systemctl reset-failed vigil || true; systemctl restart vigil
```

## Restore

These go back, and nothing else does: a copy that Upgrade made; a backup, a file of the database that is whole by itself, as Backup
makes it, or another job by `VACUUM INTO` or sqlite3's `.backup`, with or without the archive of blobs/; and a folder that step 3 put
aside. On a new box, Install's steps 1 to 4 and
`systemctl enable vigil` come before step 4, and no `vigil-admin init`.

1. What there is already:

   ```
   ls -ld /var/lib/vigil* /var/lib/vigil/*.db*
   ```

   A vigil-aside-<time> may have more than the copy: step 4's look tells, with its name for vigil-ready-<time>, and step 7 has its
   way back. A vigil.db-lost in /var/lib/vigil says that vigil lost that database: "A log without its database" comes first, whose
   way 3 leads back here. A vigil.db-wal or -journal of more than 0 bytes, with no vigil.db or one of 0 bytes, has the last writes
   of a file that was moved or lost: "A log without its database" comes first. On a box where vigil ran, no vigil.db means, but
   where this upgrade or restore put it aside, that it was moved or deleted, or, on a box with a disk of its own for vigil, that
   this is not mounted (`findmnt <mount point>` then prints nothing): that is settled first, and after a deletion this goes on.
2. A stop, its two commands.
3. What is there is put aside:

   ```
   held=$(find /proc/[0-9]*/fd -lname '/var/lib/vigil/vigil.db*' 2>/dev/null
     test -s /var/lib/vigil/vigil.db || find /var/lib/vigil -maxdepth 1 -name 'vigil.db-[wj]*' -size +0 2>/dev/null; true) &&
   { test -z "$held" || ! echo "held by $held"; } && aside=/var/lib/vigil-aside-$(date -u +%Y%m%dT%H%M%S) &&
     mv -T --update=none-fail --no-copy /var/lib/vigil "$aside" && echo "put aside: $aside"
   ```

   It prints `put aside: /var/lib/vigil-aside-<time>`, or `held by` a process or by step 1's log with no database. After `Device or
   resource busy` nothing was changed: the folder is a mount point, against Install's step 5.
4. The copy is made ready beside it. Of an upgrade's copy:

   ```
   ready=/var/lib/vigil-ready-$(date -u +%Y%m%dT%H%M%S) && install -d -o vigil -g vigil -m 0750 "$ready" &&
     runuser -u vigil -- tar -C "$ready" -xpf - < /root/vigil-copy-<time>/vigil.tar && sync && echo "ready: $ready"
   ```

   Of a backup, which was brought to a folder of /root:

   ```
   file="/root/<the database's file>"; test "$(realpath -e "$file")" = "$file" && test ! -s "$file-wal" && test ! -s "$file-journal" &&
     ready=/var/lib/vigil-ready-$(date -u +%Y%m%dT%H%M%S) && install -d -o vigil -g vigil -m 0750 "$ready" &&
     runuser -u vigil -- sh -c 'umask 0027 && mkdir "$1/blobs" && cat > "$1/vigil.db"' sh "$ready" < "$file" &&
     sync && echo "ready: $ready"
   ```

   Either prints `ready: /var/lib/vigil-ready-<time>`. The second refuses in silence a link, and a file with a filled -wal or
   -journal beside it, which is not whole by itself and no backup: another one is taken. Its blobs/ is empty, and is filled from the
   archive, in a folder of /root too:

   ```
   archive="/root/<the archive of blobs/>"; test "$(realpath -e "$archive")" = "$archive" &&
     runuser -u vigil -- tar -C /var/lib/vigil-ready-<time> -xzpf - blobs < "$archive" && echo filled
   ```

   It prints `filled`. Or, with no archive, from the folder that was put aside:

   ```
   runuser -u vigil -- cp -aT /var/lib/vigil-aside-<time>/blobs /var/lib/vigil-ready-<time>/blobs
   ```

   or stays empty. A row whose file is missing keeps its counts: a report not read yet is then never read (`worker: not read`,
   `bodyMissing`), the `report` tool fails for one that was read, and a symbol file is waited for until it is uploaded again.
   So is one that was uploaded anew after the copy was made, where blobs/ is that of the folder put aside: the copy's row names the
   earlier file, which that upload deleted. And the start of step 5 deletes in the new blobs/ each symbol file that the copy's rows do
   not name, which are those uploaded since the copy: the folder put aside keeps them, and vigil has them again once they are uploaded
   again.

   Then the look:

   ```
   runuser -u vigil -- sh -c 'test -s "$1" && exec sqlite3 -init /dev/null -readonly "$@"' sh \
     /var/lib/vigil-ready-<time>/vigil.db "PRAGMA integrity_check; SELECT count(*) FROM projects;
     SELECT count(*), (SELECT datetime(max(received_at) / 1000000, 'unixepoch') FROM batches) FROM releases"
   ```

   It prints `ok`, how many projects there are, and `<releases>|<the newest batch's time>`; `-- Loading resources from /dev/null`
   before them is no fault. Where the first line is not `ok`, or it prints `0` projects or nothing, this is no copy to go back to.
   The newest batch is from shortly before the time in the name of the copy, the backup or the folder put aside, both in UTC: one
   much older says that `<time>` is of another, or that vigil took none for that long.

   Where `ls /var/lib/vigil-ready-<time>/vigil.db-lost` finds that file, this is of a database that vigil had lost, and may lack the
   last writes, whatever the look printed: way 3 of "A log without its database" says what is taken in its place. Where there is
   nothing else, after the look's `ok`, this takes the file away, as vigil starts on nothing beside it, and prints nothing:

   ```
   runuser -u vigil -- rm /var/lib/vigil-ready-<time>/vigil.db-lost
   ```
5. The binary first, so that no start in between runs another one on the copy: that in the copy's or the backup's folder goes back
   by The way back's `ln` command, and the unit as is said there. A backup made elsewhere has none: the installed one stays. Then
   Upgrade's step 1's look, with `binary=/opt/vigil/bin/vigil` and `database=/var/lib/vigil-ready-<time>/vigil.db`, has to print
   `same schema`; after `another schema` the binary that ran on it goes in first: of a copy, of a backup from before an upgrade
   to another schema (/root/vigil-backup-<time>/vigil), or a /opt/vigil/bin/vigil-replaced-<time>.
   Then the name:

   ```
   sync && mv -T --no-copy /var/lib/vigil-ready-<time> /var/lib/vigil
   ```

   It prints nothing. Where the connection broke, nothing is deleted: where the vigil-ready-<time> is gone, it was done. After
   `Directory not empty`, steps 2 and 3 are given again, and then this. The start is The way back's last command.
6. The first command of A stop, and step 4's look on /var/lib/vigil/vigil.db, whose last line is as it was or more by what came
   since. It has no time where the copy is older than `keptDays`, as the start's sweep took its batches.
7. A folder that was put aside goes back by steps 2 and 3, whose `cannot stat` is no fault where a restore was given up before its
   last rename, and then from step 4's look on, with its name for vigil-ready-<time>, also where step 4 takes a vigil.db-lost away, and,
   in step 5, the binary that ran on it:
   - put aside for an upgrade to another schema: that of the upgrade's copy;
   - put aside by a restore that put a binary in place: the /opt/vigil/bin/vigil-replaced-<time> that this left;
   - else the installed one, which stays.

   vigil deletes no users' data from a folder put aside, a copy or a backup: each is deleted by hand once nobody goes back to it,
   and no later than your apps' users were told.

## A log without its database

vigil found a file of its database deleted, moved, replaced, emptied, cut or written over, and ended: its journal has
`database: lost`, whose `found` says what was found. Or a start or a `vigil-admin` command was refused, as no vigil.db, or an empty
one, is where a database was, or as the file, its log or its vigil.db-shm may have been moved, deleted or replaced while it opened the
database. A vigil that ends so writes nothing more to them: every file is as the loss left it, and what the apps' and servers' SDKs send
meanwhile they keep, within their own bounds, and send again.

What saw the loss, vigil or a `vigil-admin` command, leaves one new file, vigil.db-lost, which says when it was found and what.
While it is there vigil does not start, also once the machine started again, and no `vigil-admin` command goes through, `init`
neither: it is a person who takes it away, by the step of ways 1 and 2 below, and no command or setting of vigil's passes it over.
Where the folder was gone or shut, or a disk hung, the file may not be there, and the next start may then go through; where the disk
was full it may be missing too, or be there empty or cut short, which stops a start all the same. A vigil that ran says so in its
journal, by `database: loss not remembered`, and a start or a command in its line that begins with `vigil: `. A start or a command
that says only that a file may have been lost leaves none, as the database may be whole. `sqlite3` knows nothing of the file.

Nothing starts vigil, runs `vigil-admin` or opens a file here with `sqlite3` before one of the three ways below: a start that goes
through opens what is there as if nothing was lost. First the look:

```
journalctl -u vigil -o cat | grep -E '"msg":"(database: lost|database: loss not remembered|serve: listening)"|^vigil: ' | tail -n 5
df /var/lib/vigil; ls -ld /var/lib/vigil; ls -l /var/lib/vigil
```

`runuser -u vigil -- cat /var/lib/vigil/vigil.db-lost` prints what the file says, where the journal has the line no more.

`df` has to name the disk that belongs there: that of the longest folder on the way to it in `findmnt --fstab --evaluate`, or, where
that lists none but `/`, the one that who runs the box says. Where /var/lib/vigil itself is missing, `df` is given the nearest
folder above it that is there. The folder has to be vigil's (`drwxr-x---`, vigil, vigil), and so has each folder above it to let
vigil's user through.

**1. The files are whole: vigil is started.** The disk was not mounted, or the folder was shut to vigil's user, and nothing else
befell the files. The disk is mounted, or the folder given its owner and mode again. Then vigil.db is there with more than 0 bytes, and
beside it each file that `found` names; and the last `database: lost` has no `error`, which would say that the file itself is
damaged. Then Restore's step 4's look, on /var/lib/vigil/vigil.db. Once it printed `ok`, and not before, this takes vigil.db-lost
away, as vigil's user, and prints nothing, also where a folder that was gone or shut took no such file:

```
runuser -u vigil -- rm -f /var/lib/vigil/vigil.db-lost
```

And last The way back's last command, which starts vigil.

**2. The files were only moved: they go back.** They were moved within their disk, nothing has opened the database since (a start that
was refused has not, but for one that lost a file as it opened it), and nothing was put in their place, a vigil.db-journal neither.
All of them go back, vigil.db last: a start before that is refused, and in another order one could, where no vigil.db-lost was
left, open vigil.db without its log, a sound database that lacks the last writes. Then Restore's step 4's look, on
/var/lib/vigil/vigil.db, way 1's `rm`, and The way back's last command.

**3. Else the last backup from before the loss goes back.** A filled log or journal with no vigil.db, or one of 0 bytes, is renamed
first, which this prints:

```
runuser -u vigil -- sh -c 'cd /var/lib/vigil || exit; test -s vigil.db || for log in wal journal; do
  test ! -s vigil.db-$log || mv -v --update=none-fail vigil.db-$log lost-$log-$(date -u +%Y%m%dT%H%M%S) || exit; done'
```

Then Restore, all its steps, with the last backup from before the loss, or an upgrade's copy where that is newer: its step 3 puts
what is there aside in a folder, vigil.db-lost with it, and deletes nothing of it. `found` may tell of the loss late, as of an
emptied log or a file written over, and a backup made between the two is of what the loss left. Restore's step 4's look tells: where
it does not print `ok`, or the newest batch is much older than the time in the backup's name, the backup before that one is taken.
Where there is no backup, Restore ends with that step 3: `vigil-admin init` makes a new database, and Install's steps 5 and 6
follow, with a project, keys and tokens made anew.

What came since that backup is lost: the events that were answered 2xx, which no SDK sends again. What was decided by hand since is
done again: `journalctl -g 'Started \[systemd-run\] /opt/vigil/bin/vigil '` names each run of `vigil-admin`, with its time. A project,
a key, a token or a declared binary made since is made again, with a key that an app already holds put back as Install's step 6
says; and a key or a token revoked since, or a project deleted since, is there again until it is revoked or deleted once more.

The symbol files and the releases sent since are sent again, or the apps' errors of these versions stay unread. This prints each with
its `time`, in UTC, and those later than the backup's `<time>` are meant:

```
journalctl -u vigil -o cat | grep -E '"msg":"(symbols: stored|releases: registered)"'
```

For each `version` and `build` there, the release step of that app is run again, where the build's files are: in CI, by the run of that
release, or by hand, in bash, with a `ci` token as `VIGIL_TOKEN`. First each symbol file of the build, which its upload answers with
the ids that `symbol_files` names:

```
curl --fail-with-body -H @<(printf 'Authorization: Bearer %s\n' "$VIGIL_TOKEN") --data-binary @<symbol file> \
  "https://vigil.example.com/api/v1/symbols?project=<project>"
```

And then the release, in the checkout, with the commit that it was built from; a server's has no `&build=`:

```
git log --format=%H -n 1000 <commit> | curl --fail-with-body \
  -H @<(printf 'Authorization: Bearer %s\n' "$VIGIL_TOKEN") --data-binary @- \
  "https://vigil.example.com/api/v1/releases?project=<project>&service=<service>&version=<version>&build=<build>"
```

Where a build's symbol files are nowhere else, those that vigil had are in the blobs/symbols/ of the folder put aside, each
a file that an upload takes again: a folder there is a project, by its id, and the newest files are those of the uploads since. Nothing of
that folder is deleted before they are sent.

## Backup

While vigil runs, the first command of A stop: where vigil runs and it does not print the three files as it says there, vigil has
another database than the one that would be copied, and no backup is made, but "A log without its database" comes first. Nor is one
made while a vigil.db-lost is there, which the command says by `held by`. A job of your own that makes backups looks for
/var/lib/vigil/vigil.db-lost first, and once more at its end, and makes none and tells you while it is there: systemd's `failed` is
gone once the machine started again, and a backup of what a loss left would take the place of a good one. No `project delete` runs
beside a backup, as it takes files that the copied database still names, and one that stopped midway is ended first, by the same
command. Nor does a release step: an upload of a file that was uploaded before deletes the earlier one, which the copied database
still names. Then:

```
held=$(find /var/lib/vigil -maxdepth 1 -name vigil.db-lost) && { test -z "$held" || ! echo "held by $held"; } &&
  backup=/root/vigil-backup-$(date -u +%Y%m%dT%H%M%S) && mkdir -m 0700 "$backup" &&
  runuser -u vigil -- sh -c 'made=$(mktemp -d "$1/backup-XXXXXX") && trap "rm -rf $made" EXIT && test -s "$1/vigil.db" &&
    sqlite3 -init /dev/null -readonly "$1/vigil.db" "VACUUM INTO \"$made/vigil.db\"" >&2 && cat "$made/vigil.db"' \
    sh /var/lib/vigil > "$backup/vigil.db" && cp -p /opt/vigil/bin/vigil "$backup/vigil" &&
  { runuser -u vigil -- tar -C /var/lib/vigil -czf - blobs > "$backup/blobs.tar.gz" || test $? = 1; } &&
  test -s "$backup/blobs.tar.gz" && sync && held=$(find /var/lib/vigil -maxdepth 1 -name vigil.db-lost) &&
  { test -z "$held" || ! echo "held by $held"; } && echo "backed up: $backup with $("$backup/vigil" version)"
```

It prints `backed up: /root/vigil-backup-<time> with vigil <commit>`; `File removed before we read it` and `file changed as we read
it` before that are no fault. `held by` at its end says that vigil lost the database meanwhile, and what was made is no backup. The
disk of /var/lib/vigil needs the room of the database, and that of /root also that of blobs/. One that was killed leaves a
/var/lib/vigil/backup-…, which vigil's user deletes (`runuser -u vigil -- rm -r`). The folder then goes to another machine.

## What a stop and a kill lose

- `systemctl stop` (SIGTERM): nothing. serve exits 0 once the requests under way, the write
  under way (a page of the daily sweep at the longest), the batches that were read whole and wait for the writer, and the
  report being read have ended: mostly within a second, and up to
  `TimeoutStopSec` (deploy/vigil.service) where a report is long to read, past which systemd kills it: a
  batch that still waits then was not answered, so its SDK sends it again. A body that a caller
  is still sending has `bodyStretch` (server/Sources/HTTP/Connections.swift) from the signal, and is then answered 408: an
  SDK sends its batch again. A symbol file has no longer, and one that came whole and
  waits for others' ids to be read is answered 429 at once: a release step whose upload a stop ended is run again.
  Reports still waiting are read at the next start, as is one whose reading the stop cut off, and that counts nothing
  against it: serve takes the reading back at the signal. In two cases it counts as one that ended vigil. Where the database takes no write then, a full disk's, the
  journal says `worker: reading not taken back`. Where a write under way
  lasts past `TimeoutStopSec`, taking the reading back waits for it until systemd kills vigil, and vigil writes no line of
  that; the next start counts the reading (`worker: reading did not end`).
- A loss of the database itself ("A log without its database"): what the files still have. vigil ends by itself about a second after it
  finds one, with `database: lost`, and so does a stop that finds one. The calls under way are answered 503 or cut, for which an SDK
  sends its batch again; a reading that was cut counts as one that ended vigil, and a release step's upload is run again.
- A kill -9, a power loss, a watchdog kill: nothing that was answered 2xx, but for a power loss soon after a kill that
  came between the making of a folder and its flush, or after a flush of it that failed (server/SPEC.md, section 4). A
  batch, its session, its counts and its reports are one transaction, and a waiting report is read at the next start, but
  for one whose reading such ends cut off `maxUnendedReadings` times (server/Sources/Service/Worker.swift): it is given up,
  its body deleted (`worker: not read`, `neverEnded`).
  What can stay behind is a body file whose transaction never committed, which its day's sweep deletes, and a symbol
  file that the database does not name, of an upload cut midway, one that another replaced or a deleted project's, which the next start deletes
  (`serve: interrupted uploads deleted`). An upload that was not answered is sent again.
- A `project delete` killed, or stopped by a file or the database, ends in one of two ways, and the same command run again tells
  which. The project is there, and some or all of its reports' bodies, keys and rows may be gone, so its apps may be refused
  already: then that command ends the deletion. Until then, and while
  one runs, `vigil status` lists the project and answers from what is left: `noSignal` once its services are gone, and reports whose body is missing (`worker: not read`, `bodyMissing`). Every line of that project is
  the deletion's, and calls for nothing. Or the
  project is gone with its keys and rows, `no project is named` it, and some or all of its symbol files are left, as they go
  last: nobody needs them, no command comes to them again, and the next start deletes them (`serve: interrupted uploads
  deleted`), or says of each that it cannot delete either why (`serve: symbol file not deleted`), and of a folder of them that it cannot read
  (`serve: symbol folder not read`). Their folder stays, empty, which takes nothing and calls for nothing.
- A full disk: ingest answers 500 (the SDK keeps its batch and sends it again), reads go on, and with
  space back it goes on without a restart. What a project can take of the disk is bounded by the day (server/SPEC.md 6.7):
  `rowsPerSenderDay` rows and `bytesPerSenderDay` bytes of texts and bodies for its apps, and as many for its servers, whose comments
  (server/Sources/Domain/SenderDay.swift) say what is counted. Each day is kept `keptDays`: the comment of
  `bytesPerSenderDay` reckons what a project whose every day is full then holds. Beside that stand its symbol files, which
  are never swept, and what is only counted, on a full day too: each batch's id, which has no bound but the calls that are
  answered (the comment of `callsPerProjectPerSecond`, server/Sources/Domain/Ingest.swift, reckons what a day of them
  takes), and the counts by the hour, of which each sender's day makes `maxNewCountsPerDay` new rows and few past them.
  `vigil status` names a project whose day was full (`dayFull`), with whose day it was and what is done. Whoever has an
  app's key, which is in every copy of the app, can fill a day within a minute, the quarter for problems too, and with it end
  the groups of the apps' crashes that need a symbol file until midnight UTC: the project's servers' day and the other projects' days
  go on, and nothing takes the day back.

## Diagnosis: the journal

`journalctl -u vigil -o cat` prints each line as the JSON alone: `time` (UTC, milliseconds), `level`, `msg`,
then the line's own fields. They go back as far as the machine's journal does, for every program on it: 60 days, or less where its
size is reached first, once the box is set so (Install, step 3). `journalctl -u vigil -o cat | head -1` has the oldest line's `time`. Start
with what went wrong:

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
compares them with the server's events. A long version, build, path or project that a caller gave is
cut in any line, and in a line longer than `longLineBytes` (server/Sources/Journal/Journal.swift) each long text is. A text that
was cut ends with `…+<n> bytes`. A line that is longer than journald takes as one entry even so keeps `time`, `level` and `msg`,
with `line_bytes`, how long it was. A `?` in a caller's text may stand for a character that a terminal acts on.

A line with `calls` stands for as many calls of its kind. What calls have written is bounded for each kind of line, so that a flood
pushes no other line out: a call with a key or a token that vigil knows has a line of its own, with no `calls`, up to
`linesOfAKindPerSecond` (server/Sources/HTTP/CallersLines.swift) in a second of its `msg` and project (of a refusal or an
`api: unexpected`, of its `path`, key's project or token, and `status` too; of `tool`, of the tool, the token and the `outcome`);
of callers that vigil does not know, and of the `body:` lines, one line a second is written, with `calls` always. The calls past
that are counted, and one line says them, with the next call of that kind or within two seconds, and at a stop; only a kill loses it. In a line with
`calls` a number that counts what was stored, left out or answered is the sum of theirs, and all else is the newest call's. The lines of the server's own work (`worker:`, `sweep`, `database:` and
the like) have no such bound and wait for none. Should more than `LogRateLimitBurst=` lines in
`LogRateLimitIntervalSec=` (deploy/vigil.service) come all the same, journald drops whichever come, and says so:
`journalctl -u systemd-journald | grep Suppressed`.

**error**: the server or what it depends on failed. An `api: refused` or `ingest: refused` (**notice**, below) with a
`status` of 500 or more is of this level too.

- `api: unexpected` (`method`, `path`, `error`, `project`?, `token`?, `calls`?): a request answered 500, with no `api: refused`
  line beside it; `token` once it was read, `project` when the key or the request named one. With `error` beginning
  `not counted`, a tool call whose count could not be written, whatever it was answered: while the database's writer
  fails and its readers answer, a tool call answered 200 or refused writes this line alone, and a call answered 500 writes it second. With path `/health` it is the 503: the
  database's writer does not answer; one line for all the calls that had that answer, which stands for a second.
- `worker: failed` (`report`, `file`, `attempts`, `next_try_at_ms`, `error`): a report's body or symbol file could
  not be read; it is tried again by itself, a minute later at first. A symbol file of which `error` says that it does not exist
  was mostly replaced by an upload as the worker came to it, with a `symbols: stored` beside this line: the next attempt reads
  the new one. Where the line comes again for the same `file`, the file is missing under `BLOB_DIR` or vigil may not read
  it: mend what `error` names, or run the release step's upload of it again.
- `worker: stopped` (`error`): the database failed under the worker; the report stays due.
- `worker: reading did not end` (`report`, `times`): written before a start's first reading, where the vigil before it was killed or crashed
  while it read this report, for the `times`th time; systemd's own lines before it say how it ended (`oom-kill`,
  `status=4/ILL`). A stop in order leads to it in three cases alone ("What a stop and a kill lose"). At `maxUnendedReadings`
  the report is given up (`worker: not read`).
- `worker: reading not taken back` (`error`): the database failed as vigil stopped; where a report was being read, the next
  start counts that reading as one that ended vigil.
- `journal: line not encoded` (`event`, `error`): a line whose `msg` is `event` held what vigil does not
  write as JSON, and was lost: a number that is none, whose field `error` names, which is a fault of vigil's code; or a
  library's metadata with a key of more combining marks in a row, or nested deeper, than `OneRPCWire.read` takes, for
  which `error` names no field. What the line was to say was done.
- `symbols: replaced file not deleted` (`project`, `file`, `error`, `files`?): an upload is stored, and the file it took the place of, under
  `BLOB_DIR`, could not be deleted: a line for each such file, or, with `files`, one for as many, of which it names the newest. The database names it no more, and nothing waits for it. `error` says what to
  mend, and the next start deletes it; where that cannot either, it says so (`serve: symbol file not deleted`) and goes on.
- `serve: symbol file not deleted` (`file`, `error`, `fix`): the start found a symbol file under `BLOB_DIR` that the database does not
  name, as an upload or a `project delete` left it, and could not delete it: a line for each such file. vigil serves all the
  same, and the file takes its room on the disk until a start after `error` is mended.
- `serve: symbol folder not read` (`folder`, `error`, `fix`): the start could not read the names in a folder of symbol files under
  `BLOB_DIR`, so what the database does not name there stays. vigil serves all the same, but uploads to that project and reports
  that need its symbol files may fail (`api: unexpected`, `worker: failed`).
- `sweep: stopped` (`error`): the database or the disk failed under the daily sweep; it runs again an hour later. What it did
  before has its line, `sweep`.
- `database: lost` (`found`, `error`?, `fix`): a file of the database was deleted, moved, replaced or emptied while vigil had it
  open, or, with SQLite's `error`, a read or a write failed as on one that was written over or cut, or both. It is the one line of
  the loss, and vigil's last but for the next one's: vigil ends within seconds, with the status of a start that found no database, after
  which systemd starts no other. "A log without its database" says what is done.
- `database: loss not remembered` (`mark`, `error`, `fix`): the file `mark`, which keeps vigil from starting on what a loss left once
  the machine started again, could not be made, or not written to its end, for the reason in `error`. `fix` says whether a start would
  go through: until "A log without its database" was followed, the machine is not started again.
- `look: stopped` (`look`, `error`): the database failed under the `minute`'s or the `hour`'s look for problems, or, of the `hour`'s, as it was asked whether
  that look is due. The next minute makes it again: the `minute`'s goes on from where it ended, so no run is left out, and the `hour`'s asks of everything anew.
- `systemd: notify failed` (`state`, `socket`, `error`): serve could not reach systemd's socket; the watchdog will
  restart it.

**warning**: what a person should look at.

- `sweep: running long` (`started_at_ms`): the daily sweep has run past `sweepRunsLongAfter`. When systemd then writes `Watchdog
  timeout` (after 180 s without a tick or a step of the sweep) and kills serve, the sweep is what did not return. One after a
  long stop may run as long with nothing wrong: its `sweep` line then says how long, and that no step was near that time.
- `look: running long` (`look`, `started_at_ms`): the `minute`'s or the `hour`'s look for problems has run past half a minute. After a long stop the first
  one has all that came meanwhile to look at, with nothing wrong. When systemd then writes `Watchdog timeout`, the look is what did not return.
- `serve: connections full` (`connections`, `times`): as many connections are open as vigil takes (`maxConnections`), so a
  caller waits unanswered until one closes, `/health` and the box's own check of it among them. Those that are silent, or whose
  answers are not taken, give way within seconds (`serve: connection gave way`); where none does, each has a call that is being read or
  answered: `sweep: running long` and `/health` say whether they wait for the database's writer. At most one line a second,
  `times` how often it came to that since the line before. `ss -Htnp state established '( sport = :9003 )'` names who holds
  them: Caddy, for its callers, whose addresses are Caddy's to say.
- `ingest: caller's address not named` (`header`, `found`, `fix`, `calls`): calls with an app's key came through the proxy, and
  `header`, which `CALLER_ADDRESS_HEADER` names, did not name their address: it was `missing`, there `moreThanOnce`, or
  `noAddress`, something other than one address alone. The value is not said. All such calls share the part of one address, so phones are answered 429 until
  the proxy writes it as step 4 of Install has it. One line a second at most for each `found`.
- `serve: test levers set` (`levers`): vigil.env holds a setting only tests give; remove it.

**notice**: a client or a person was refused, or a day is full.

- `ingest: sender's day full` (`project`, `sender`, `service`, `batch`, `stores`, `detail`): the first batch that brought the day (UTC) of
  its `sender`, the project's apps (`app`) or its servers (`server`), to a bound of what it stores: `stores` is `problemsAlone` from the next batch on, and at the
  day's whole number `countsAlone`. The one full takes nothing of the other's (server/SPEC.md 6.7). `detail` says what becomes of what comes from then on, which
  differs by the bound and the sender, and what to look at. At `problemsAlone` a run that ended `ok` is counted and gets no row, and
  all else is stored. At `countsAlone` nothing is stored: all of a server's is counted, and all of an app's but for the group of an
  error that a symbol file would tell, and for a phone's kept lines. The day ends at midnight UTC. One line for each bound, sender and day; `status` has the
  line `dayFull`.
- `ingest: sender's counts full` (`project`, `sender`, `service`, `batch`, `detail`): the first batch that found that the day of the
  project's apps, or of its servers, has made the new rows of counts by the hour that its runs may (`maxNewRunCountsPerDay`), which it
  may do on a day that stores everything too. Until midnight UTC a run that would want a new one is counted as `(other)`, by its
  outcome, in its release and hour, and an error, once the errors' part is made too, in no group (`past_counts` and `in_no_group` of
  `ingest: batch stored`). No run and no launch is lost to the counts. Look for an id or a path in a name, a part or a word, which `ingest:
  counted as other` may name, and for versions that nobody released. One line for each sender and day.
- `ingest: counted as other` (`project`, `service`, `names`, `parts`, `words`, `first`, `detail`, `calls`?): so many names of
  operations, parts and words of a batch were past what a service or a name may have, `first` one of them: their runs are
  counted together as `(other)`. A debug build's are not said, as they are counted nowhere. An id or a path in a name does it; the fix is the app's or the server's, whose code
  names the operation. A name or a word that nothing is counted of any more gives its place back with the daily sweep.
- `ingest: refused` (`method`, `path`, `status`, `code`, `detail`, `project`?, `token`?, `calls`?): a batch
  refused; `project` once the key named one. A 400 is a batch the SDK then drops for good. With a `status` of 401 or 403, one with no
  key vigil knows (401) or with the project's key of the other kind (403): of those one line a second at most for each
  `status`, `path` and project of the key. A 403's `project` is the one whose key it is. A 401's line cannot say whose key it
  was, as vigil does not know it: send one call with the key at hand, and a 401 says that it is that one. A 429
  is of an app's calls whose own release is new past the day's `maxNewReleasesPerDay`: `status` has the line
  `tooManyNewReleases` of it. The later batches of an install that is answered so wait behind the refused one, and nothing is
  lost where the real releases are registered.
- `ingest: refused` (`project`, `key`, `limit`, `detail`): a 429, past the requests a second with the project's keys of
  that kind (`key`, `app` or `server`), or past the part of them that one address has, or past that same part of all callers
  together whose address the proxy did not name (`ingest: caller's address not named` says why): `detail` says which, and
  `limit` is that one's number. An address's line does not say whose, as vigil writes no caller's address. A second's
  first of each is written, the rest of that second are not.
- `ingest: old format refused` (`path`, `status`, `answered`): installed builds of an SDK from before `SendBatch`
  are sending to `/v1/batches`; each is answered 400 so the build drops the batch and stops. Where vigil closes the
  connection while the build still writes, as behind a body that stalls, that gave way or that a stop meets, the answer does not reach it, and
  it sends the batch again. At most one line a
  second, `answered` the calls since the line before. Expected for months after an app moved to `SendBatch`, and
  nothing to fix on the box.
- `serve: connection gave way` (`was`, `connections`): fewer than `placesKept` (server/Sources/HTTP/OpenConnections.swift) of the places
  for connections were free, and one was closed for the next caller. `was` is `silent` for one with no request on it, whose answers the
  system had taken, and `answering` for one of whose answer the system took nothing for `stillFor`, or the least: a caller
  that takes little is seen to take some only once a good part of the socket's buffer is free, so one that takes it steadily may be the
  former. An SDK or a
  caller that wanted its answer asks again. At most one line a second, `connections` how many gave way since the line before, `was` the newest's.
  Many of these for long mean that somebody opens many connections: `ss`, as in `serve: connections full`, names who.
- `body: cut off` (`path`, `bytes`, `calls`): a caller went away before its body's end, or went on with what is no
  HTTP, `bytes` of it read, as a phone that loses its network does. An SDK sends its batch again. One line a second at most.
- `body: too slow` (`path`, `bytes`, `calls`): a body brought less than `leastBodyBytesPerSecond` over a
  `bodyStretch` (server/Sources/HTTP/Connections.swift), was not whole within its time (`wholeBodyTime`, a symbol file's
  `wholeUploadTime`; a body of `/v1/batches` has none), or was still coming a stretch after vigil was told to stop. It was
  answered 408 and its connection closed. An SDK sends its batch again; a release step ends with the answer printed and is
  run again, where the file took the whole of `wholeUploadTime`, from a faster line, as the same line ends so again. One line a
  second at most.
- `body: gave way` (`path`, `bytes`, `share`, `project_at_its_part`, `project`?, `token`?, `calls`): the bodies of that
  `share` (`apps`: the apps' keys; `keyed`: a server's key, or a token of an agent's or CI's; `old_format`: `/v1/batches`)
  took all the room there is for them as another came, and this one, the slowest of those that still came, `bytes` of it read, was
  answered 408 and its connection closed. With `project_at_its_part` true the share has room, and the apps of `project` held as
  much of it as one project's may. An SDK sends its batch again; a release step ends with the answer printed and is run
  again. Many of these for long mean many calls whose bodies come slowly: `project` names whose key the newest came with, and
  the proxy, where they came from. The calls that bring their bodies are taken meanwhile. One line a second at most for each
  `share`.
- `body: no room` (`path`, `bytes`, `share`, `project_at_its_part`, `project`?, `token`?, `calls`): bodies that are whole, whose
  calls are being answered, took all the room of that `share`, or of `project`'s part of it, as in `body: gave way`, and one that asked for
  `bytes` more was answered 429; so is a gzipped one, whole itself, that asked for what it inflates to beside bodies that come well. `project` and `token` say whose
  call was refused, not who holds the room. An SDK sends its batch again; a release step ends with
  the answer printed and is run again. Many of these for long, with `ingest: batch stored` lines beside them, are more than the
  box takes. With none of those, look first at the database's writer, as a batch keeps its room while it waits for a write that is
  long, or, `queryTimeLimit` (server/Sources/Service/Queries.swift) at the most, for a reader that is free, as the look at the
  database's files before its bodies are written is a reader's: `sweep: running long` says that the sweep is long, and `/health` waits or answers 429.
  One line a second at most for each `share`.

  Of these four, a body of `/v1/batches` was answered 400 whatever ended it, as that route answers all.
- `api: refused` (`method`, `path`, `status`, `code`, `detail`, `project`?, `token`?, `calls`?): an agent's or CI's call
  refused, or one of nobody's; `token` once it was read, `project` when the request named one. Of nobody's, with no
  token vigil knows (401) or for what vigil has not (404 of a path, 405 of a method), one line a second at most is written
  for each `status` and `path`, and one for all the paths that vigil has not. A 429 of `/health` is such a line too: as many calls as may
  (`mostWaitingForHealth`, server/Sources/HTTP/Health.swift) waited for the database's writer. A 429 of `/api/v1/symbols` is none of these: it has the
  step's `token`, and a line of its own up to the bound of its kind. As many uploads as may be (`mostUploads`,
  server/Sources/HTTP/Symbols.swift) were under way, or this one, whole on the disk, waited for its turn to be read until vigil stopped or for
  `longestWaitToBeRead` (server/Sources/Service/ReadingTurn.swift), and nothing of it is stored: its
  release step is run again. The `detail` says which. The last means that symbol files before it, other uploads' and those of crashes, were read all
  that time: the `worker:` and `symbols: stored` lines of that minute are of these. A 429 of the first kind that goes on for longer than a release step takes to upload its files means that uploads that come
  slowly hold the places: as root, `find /var/lib/vigil/blobs/symbols -type f -mmin -1 -ls` lists the files
  written in the last minute, each with its size and, as its folder, its project's id; the first query under "Diagnosis: the
  database" gives the project of an id. One that has grown when the command is given again, a `bodyStretch` or more later, is
  still coming, and the others came whole. An upload that still comes ends at `wholeUploadTime` at the latest
  (`body: too slow`), and `systemctl restart vigil` ends them within a `bodyStretch`: nothing of them is kept, and what sent them has to stop,
  or it takes the places again. MCP answers a body that it refuses 200 with a JSON-RPC error, and writes this
  line with `status` 400 and the error's words. A 400 of `/api/v1/symbols` whose `detail` says that the R8 mapping is broken, and at which line, is a
  file that was cut or changed between the build and the upload, as a full disk or a step that copies it may: the release
  step ended there and registered no release, and is run again with the build's whole mapping.txt. A release step's missing part
  that vigil refused is one of these lines, a `body:` one, or an `api: unexpected` one where the server failed. Where a line of that
  second or the two after it with `calls`, whatever it counts, has the step's path or is a `body:` one, it may be another's: the step's call may be counted in it,
  and the step's own output says what it was answered. Only
  with none of the three kinds in that second did it never reach vigil: it was
  not sent, or a proxy in front of vigil answered it (a 413: Install, step 4).

- `problem: the apps' day is full` (`problem`?, `project`, `service`, `rule`): the project's apps opened `maxNewAppProblemsPerDay` problems on this day
  (UTC), so this one was not opened, and it says no `problem`: somebody makes them up with an app's key, or a release is bad in very many ways. One line a day and
  project. The counts have what was left out, and a later day's hourly look opens it if it is still met.
- `look: servers not heard` (`project`?, `from_ms`, `to_ms`): vigil's door refused a call of a server of `project` in this time, or, with no `project`, vigil was down or
  failed before it knew whose the call was. A process that was not heard in it is not said to be silent or killed for it: one of `project`, or of any. One a start is usual; many without a start are the refusals (`ingest: refused`) of a server that sends too much.

**info**: what was stored and decided.

- `ingest: batch stored` (`project`, `service`, `batch`, `runs`, `reports`, `launches`, `duplicate_reports`, `past_day`, `past_day_unread`,
  `past_day_unread_why`?, `in_no_group`, `past_counts`, `unreadable`, `too_old`, `kept_lines_left_out`, `lines_before_left_out`, `attributes_left_out`, `rules_left_out`,
  `debug_ids_left_out`, `releases_unread`, `app_binaries_left_out`, `device_texts_cut`, `dropped_batches`, `dropped_records`, `dropped_lines`, `calls`?): an app's or a server's batch. `runs` and `reports` are the rows it brought, and `launches` whether it was a launch's first;
  `past_day` the runs and reports that the sender's day had no room for (`ingest: sender's day full`), which are all counted, but for
  what a debug build sends and a phone's kept lines, and
  `past_day_unread` the reports of such a day that could not be read, which are counted nowhere, `past_day_unread_why` with each reason of theirs once,
  as `worker: not read` gives it. `in_no_group` counts the errors that no group counts, as the day
  had made its `maxNewGroupsPerDay` or `maxNewCountsPerDay` or as they came past the day and lack a symbol file, and `past_counts` the
  runs that are counted as `(other)` as the day had made its rows of counts (`ingest: sender's counts full`). Left out and counted nowhere are:
  `unreadable`, records with an id, a word or a number that is none, and reports past a batch's most or of a new release on a day whose
  most are spent; `too_old`, records of longer than `oldestRecordTaken` before the batch came, by the sender's corrected clock, of which a phone
  that was long without a network has some; and `kept_lines_left_out`, a phone's lines for support that came within `keptLinesEvery` of its
  last or past a day's `maxKeptLinesPerDay`. `lines_before_left_out`, `attributes_left_out` and `rules_left_out` are past the most
  that a record is kept with, and `debug_ids_left_out` the ids of the app's own that its launch or a report read as it arrived named and that have the form of
  none, or that its release has no room for (`maxDebugIDsPerRelease`): 0 where no copy of the app but its own builds sends.
  An app's alone are `releases_unread`, the MetricKit payloads stored under the release that sent them, as
  what they say of their own could not be read (such a one is no crash of that release, and its row says
  `notAMetricKitPayload`); `app_binaries_left_out`, the names its launch listed past what one is kept with (`maxAppBinaries` and
  `maxBinaryNameBytes`), whose frames are read as the platform's are; and `device_texts_cut`, how many of its OS version
  and device model were cut to `maxDeviceTextBytes`: 0 of both is what an app's own launch has, unless it embeds more
  frameworks than that or its device says itself in hundreds of bytes. `dropped_batches`, `dropped_records` and `dropped_lines` are what the SDK itself threw away
  before it sent, as it said.
- `ingest: already stored` (`project`, `batch`, `calls`?): a batch sent again.
- `symbols: stored` (`project`, `symbol_files`, `near_limit`?, `calls`?): an upload, with the id of each symbol file it held; with `calls`, those of
  the newest alone, and the table `symbol_files` has all. `near_limit` says of a file past `percentNearLimit`
  of `symbolFileLimitBytes` (server/Sources/HTTP/Symbols.swift) how large it is and what the limit is, as the release step was told: a later
  one of that app may be refused. With `calls` it is of one of the uploads that the line stands for.
- `releases: registered` (`project`, `service`, `version`, `build`, `commits`, `calls`?): CI's registration, with how
  many commits.
- `worker: symbolicated` (`report`, `outcome`, `named`, `unnamed`, `unreadable`, `no_symbol_file`, `unread_trace`?,
  `unreadable_files`?, `more_unreadable_files`?, `refused_names`?, `more_refused_names`?,
  `frames_left_out`?, `debug_ids_left_out`?): a report read. The last counts the ids of binaries in it that are left out,
  as an app's batch has them. The one before it counts the frames that are not stored: the outermost of an
  exception, past `maxFramesPerException` (server/Sources/Domain/Report.swift) or `maxReadReportBytes`
  (server/Sources/Ingest/TextBounds.swift), or ones whose line begins as a frame's and does not read as one. The report's body has all, while it is kept. The two lists
  hold the first `maxListedFiles` (server/Sources/vigil/Worker.swift) files each, and the `more_` counts how many are
  left out; `report` has every file that could not be read of the frames that are stored, as far as its answer has room. `unread_trace` when a native
  crash's exit record gave no frames (why, a case of `UnreadTrace` in server/Sources/Domain/Report.swift);
  `unreadable_files` each a kind and debug id of an uploaded file that names no frame, or none from some frame on, then a
  colon and why, cut with `…` where it is long. The report is stored and not read again, so what is done of it is for the
  reports after it; `report` says of each such file `does_not_parse`, `has_no_slice_of_its_id` or
  `past_its_budget`, which are these three in their order:
  - `malformed symbol file`, with what was found, of a mapping the number of its first broken line, what is wrong there and
    how the line begins: the file is not what the build made. Upload the build's own again, from the release step
    (DESIGN.md). An upload refuses a mapping with a broken line, so one said here was changed on the disk since, or is older than
    that refusal.
  - `no slice with the debug id`: a universal file that holds no architecture of that id. Upload the file whose
    id it is.
  - `past its budget`: uploading the file again changes nothing. What passed is one of these:
    - `pass the` number of `bytes a report's symbol files share`: the file is right where the build wrote it. The
      number is `maxBytes` (server/Sources/Budget/WorkBudget.swift), which says beside it how large a file it lets be
      read. Where `the others hold` little of it, this file is too large by itself, and only a raised `maxBytes` lets
      it be read; where they hold much, the report's files are too large together, and each may be read in a report
      that names it alone. A release build's files come to this bound before the steps: the
      sizes measured, of one file and of several together, stand beside `maxBytes` and `maxSteps`. Raising `maxBytes`
      costs as much memory, and asks for a higher `MemoryMax=` with it (Install, step 1, "Memory:").
    - `passes the` number of `steps a report's symbol files share`: the file is right where the build wrote it, and `the
      others took` says how much of the steps was theirs. The number is what one file as large as all of them may take,
      `maxSteps` (beside `maxBytes`) at the most, and grows with the files where it is less. Where `the others took` much,
      the report's files take too many together, and each may be read in a report that names it alone; where they took
      little, this file takes them by itself, which no build's file was measured to. `maxSteps` says beside it when a
      report's files come to it before `maxBytes`. Raising it lets a crafted file hold the worker as much longer.
    - `more than an input of its size needs`: no build tool makes such a file, or a real one costs more than the numbers
      beside `maxBytes` were measured to: where the file is the build's own, measure it before they are raised.
    - `looking up the report's frames`: the report's frames took more, and not the file, which is right where the build
      wrote it: a report's lookups share one budget (`baseBytes`, beside `maxBytes`, and steps by the report's size), and an exception's mappings are said together, as which of them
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
- `sweep` (`reports`, `batches`, `runs`, `hours_folded`, `counted_days`, `releases`, `groups`, `run_ends`, `problems`, `pages`, `days`, `duration_ms`,
  `longest_step_ms`): what the daily sweep deleted, once a day: rows (`releases` are apps' that nobody
  registered and no call named for the kept days, which go with their counts by the hour, `groups` those that no event was counted of for as
  long, of which no count by the hour is left, and those that were met in none but such releases; `hours_folded` rows of an hour's counts, which were
  added to their day's and are lost to nobody, `counted_days` those of a day past `countedDays`, and `run_ends` the ends of runs, each a name with a part, an outcome and a word, that no run and no count by the hour is left of), in how many transactions (`pages`), and `days`, how
  many days' folders of bodies; and how long it took. The watchdog is fed after each page and folder, so it is
  `longest_step_ms`, the longest of them with its wait for the writer, that must stay far under `WatchdogSec`
  (deploy/vigil.service). One that a stop or a failure ended after its first page says what it came to, one that ended before that writes no line,
  and the next sweep deletes the rest. Where a day's folder cannot be deleted the sweep runs again each hour, and
  each writes a `sweep`, its `days` those it deleted before that one, and then `sweep: stopped`.
- `look: minute` (`asked`, `suspects_left_out`?, `changes`, `transactions`, `longest_transaction_ms`, `duration_ms`): the look of a minute in which a flow ran: `asked` is how many runs of
  flows it looked at, `changes` how many problems it changed, each of which has a `problem:` line, and `longest_transaction_ms` how long
  others waited for the writer at the most. `suspects_left_out` is the hour's alone.
- `look: hour` (`asked`, `suspects_left_out`?, `changes`, `transactions`, `longest_transaction_ms`, `duration_ms`): the same of the hour's, where `asked` is how many shares, awaited runs and marked problems it asked of,
  and `suspects_left_out` how many of a service's shares looked risen past the `maxSuspectsOfAService` that it judges, the ones that chance explains best: where the line has it, much of the service changed at once, and the next hour's look asks of them again.
- `problem: opened` (`problem`?, `project`, `service`, `rule`): something new is wrong, found by `rule`. This and the lines below name a problem by its id, as its title is a client's text.
- `problem: joined by another rule` (`problem`?, `project`, `service`, `rule`): an open one that `rule` found too.
- `problem: back` (`problem`?, `project`, `service`, `rule`): one that was marked fixed was met in a release that holds the fix.
- `problem: back as it comes more often` (`problem`?, `project`, `service`, `rule`): a dismissed one comes `returnsAt` times as often as when it was dismissed.
- `problem: gone` (`problem`?, `project`, `service`, `rule`): the runs since the fix show that it holds.
- `problem: quiet` (`problem`?, `project`, `service`, `rule`): nothing of it was met since the fix, in too few runs to show that it holds.
- `problem: taken over by its error` (`problem`?, `project`, `service`, `rule`): the error of the failed run came late, and the problem is its group's from here on.
- `problem: told by another` (`problem`?, `project`, `service`, `rule`): the same where the group has a problem already, which tells of it: this one is gone.
- `tool` (`tool`, `token`, `duration_ms`, `outcome`, `bytes`, `detail`?, `parameter`?, `project`?, `service`?, `from`?, `to`?, `calls`?): a tool call of an agent; with `calls`, `duration_ms` and `bytes` are of them all; `outcome` is ok or the error
  code, and `bytes` the answer's, a refusal's too. A refused one has what the agent was told, `detail`, and the `parameter` it is
  of where it is of one. A `QUERY_TIMEOUT` and a `BUSY` have what was asked too, each where it was given: with no `to` the window
  ended at the call's own time, and with no `from` it began `defaultWindowHours` before its end.
- `binary: declared` (`project`, `binary`, `reason`?): serve saw `vigil-admin binary declare`.
- `binary: undeclared` (`project`, `binary`, `reason`?): serve saw a declaration taken back, which has no `reason`.
  Both are written within a second; a change made while serve is stopped has systemd-run's line alone.
- `serve: calls counted by project alone` (`fix`): serve started with no `CALLER_ADDRESS_HEADER`, so one machine with an app's key can use up
  the calls of all phones of its project: step 4 of Install has the setting and the proxy's side of it.
- `serve: listening` (`host`, `port`?, `version`): serve takes calls from here on, with the commit the binary was built from.
- `serve: caught up`: the start's sweep ran.
- `serve: interrupted uploads deleted` (`files`): the symbol files that the database did not name, deleted at the start: of uploads a
  kill cut midway, those that were being deleted as it came, and those that an upload, a `project delete` or an earlier start
  could not delete.

An admin command leaves no line of vigil's: `journalctl -g 'Started \[systemd-run\] /opt/vigil/bin/vigil '`
names each run, outside `-u vigil`, for as long as the journal is kept.

`/health` answers `ok, N reports waiting` (and `, M failed` when reads failed): near 0 is healthy. `vigil status` has a
`reportsWaiting` line once reports wait longer than `backlogStaleAfter`. `/health` asks the database's writer, so it
waits while a long write runs, and once `mostWaitingForHealth` calls wait the next is answered 429 at once: vigil
answers and its database is busy, so batches wait too, and the box's check fails (`curl -f` exits 22). It is no sign that vigil is
down, and nothing to restart for. Who has no key can bring it about by many calls of `/health` while a write runs. Where the 429s
last past a minute, the other lines tell which it is. While `ingest: batch stored` lines, or answers of `ok`, come between them the writer
works, and it is a flood of `/health` (`api: refused`, `path` `/health`, with many `calls`), which is the proxy's to refuse. Where
neither comes, one write holds the writer: `sweep: running long` says so where it is the sweep's. A 503 is a writer that fails
(`api: unexpected`), or a lost database (`database: lost`), whose words it has, and with which vigil ends.

## Diagnosis: the database

As root:

```
runuser -u vigil -- sh -c 'test -s /var/lib/vigil/vigil.db && exec sqlite3 -init /dev/null -readonly /var/lib/vigil/vigil.db'
```

Where it ends at once and says nothing, vigil.db is missing or empty, and `sqlite3` would delete its log, beside an empty
file with `-readonly` too: "A log without its database". A time is unix microseconds
(`datetime(col/1000000,'unixepoch')`), a count's `hour` is hours (`datetime(hour*3600,'unixepoch')`),
`tool_days.day` is days. A `?` is the project's id, or its service's where the query says so (query 1). Every query below is run against a database a test
makes through the server's entry points (AcceptanceTests' `theRunbooksQueriesRunOnADatabaseTheServerMade`), so each
names tables and columns as they are; *unchecked on the box*.

1. A project shows nothing, and the ids; its services with the kind of each (`vigil-admin
   service list <project>` says the same):

```sql
SELECT p.id, p.slug, datetime(max(s.last_batch_at)/1000000,'unixepoch') AS last_batch
FROM projects p LEFT JOIN services s ON s.project_id = p.id GROUP BY p.id;
SELECT s.id, p.slug, s.name, s.kind FROM services s JOIN projects p ON p.id = s.project_id;
```

2. Keys and tokens:

```sql
SELECT p.slug, k.key, k.kind, datetime(k.created_at/1000000,'unixepoch') FROM ingest_keys k
JOIN projects p ON p.id = k.project_id ORDER BY k.created_at;
SELECT name, scope, datetime(created_at/1000000,'unixepoch') FROM api_tokens;
```

3. What was counted, by release of one service (`?` the service's id): the launches of an app's, and the runs of either's:

```sql
SELECT r.version, r.build, sum(l.launches) AS launches, sum(l.crashed) AS crashed,
  datetime(min(l.hour)*3600,'unixepoch') AS first, datetime(max(l.hour)*3600,'unixepoch') AS last
FROM launch_hours l JOIN releases r ON r.id = l.release_id WHERE r.service_id = ? GROUP BY r.id;
SELECT r.version, r.build, n.name, e.part, e.outcome, e.word, sum(h.runs) AS runs
FROM run_hours h JOIN run_ends e ON e.id = h.end_id JOIN run_names n ON n.id = e.name_id
JOIN releases r ON r.id = h.release_id WHERE n.service_id = ? GROUP BY r.id, e.id;
```

4. What CI registered:

```sql
SELECT service_id, version, build, datetime(registered_at/1000000,'unixepoch'), json_array_length(commits),
  json_extract(commits,'$[0]') AS newest,
  (SELECT json_group_array(kind || ' ' || debug_id || ' ' || COALESCE(binary, '')) FROM release_debug_ids
  WHERE release_id = releases.id) AS debug_ids
FROM releases WHERE service_id IN (SELECT id FROM services WHERE project_id = ?);
```

5. Reports waiting or failed, which of them is being read, and how many readings of each ended vigil. One that is read for
   minutes holds those behind it, and a stop in order counts nothing against it but in the three cases of "What a stop and a
   kill lose": `systemctl kill -s SIGKILL vigil` ends its reading as a crash does, and `maxUnendedReadings` of those give it
   up:

```sql
SELECT id, service_id, kind, datetime(received_at/1000000,'unixepoch'), datetime(next_try_at/1000000,'unixepoch'),
  substr(symbolication,1,120), is_being_read, unended_readings
FROM reports WHERE symbolication = '{"waiting":{}}' OR next_try_at IS NOT NULL;
```

6. Errors in no group as they lacked a symbol file (`vigil report --id` names it), the binaries declared symbol-less, and reports not read:

```sql
SELECT p.slug, b.name, b.reason, datetime(b.declared_at/1000000,'unixepoch')
FROM symbolless_binaries b JOIN projects p ON p.id = b.project_id;
SELECT e.id, r.version, r.build, datetime(e.at/1000000,'unixepoch') FROM reports e JOIN releases r ON r.id = e.release_id
WHERE e.group_id IS NULL AND e.counts
  AND (instr(e.symbolication,'"noSymbolFile":{') > 0 OR instr(e.symbolication,'"unreadable":{') > 0);
SELECT id, kind, substr(symbolication,1,100) FROM reports
WHERE json_type(symbolication,'$.raw') IS NOT NULL OR json_type(symbolication,'$.failed') IS NOT NULL;
```

7. What was uploaded (its size: `ls -l /var/lib/vigil/blobs/<blob_key>`):

```sql
SELECT kind, debug_id, datetime(uploaded_at/1000000,'unixepoch'), blob_key FROM symbol_files WHERE project_id = ?;
```

8. Events counted against reports stored and bodies kept (a row's events stop at `maxStoredCount`, so a row that shows that
   number may have had more):

```sql
SELECT g.id, substr(g.title,1,50), r.version, sum(h.events) AS events,
  (SELECT count(*) FROM reports e WHERE e.group_id = g.id AND e.release_id = r.id) AS reports,
  (SELECT count(*) FROM reports e WHERE e.group_id = g.id AND e.release_id = r.id AND e.blob_key IS NOT NULL) AS bodies
FROM group_hours h JOIN groups g ON g.id = h.group_id JOIN releases r ON r.id = h.release_id
WHERE g.service_id IN (SELECT id FROM services WHERE project_id = ?) GROUP BY g.id, r.id;
```

9. Tool calls (also `vigil-admin tool-calls`):

```sql
SELECT date(day*86400,'unixepoch'), tool, token, calls, bytes FROM tool_days ORDER BY day, tool;
```

10. Reports by kind and outcome:

```sql
SELECT kind, json_extract(symbolication,'$.done._0.outcome'), count(*), sum(blob_key IS NOT NULL),
  sum(group_id IS NOT NULL)
FROM reports GROUP BY 1, 2;
```

11. Size:

```sql
SELECT (SELECT count(*) FROM batches), (SELECT count(*) FROM reports), (SELECT count(*) FROM runs),
  (SELECT page_count*page_size FROM pragma_page_count, pragma_page_size);
```

12. A trace (`?` the project's id, `<trace id>` the trace's): each run with its service, then each report. Another project may hold
    a trace of the same id, as its caller chose it:

```sql
SELECT s.name AS service, n.name, e.part, e.outcome, e.word, u.duration_us, datetime(u.at/1000000,'unixepoch') AS at
FROM runs u JOIN run_ends e ON e.id = u.end_id JOIN run_names n ON n.id = e.name_id JOIN services s ON s.id = n.service_id
WHERE s.project_id = ? AND u.trace_id = unhex('<trace id>') ORDER BY u.at, u.id;
SELECT s.name AS service, e.id, e.kind, e.group_id FROM reports e JOIN services s ON s.id = e.service_id
WHERE s.project_id = ? AND e.trace_id = '<trace id>' ORDER BY e.at, e.id;
```

## Agents

vigil runs no agent and keeps no schedule: the developer opens a Claude Code session, and its agent pulls
`vigil status` (each service's newest release and when it was last heard, and what keeps errors from being read or stored:
reports stuck, a service silent, a day that is full, a symbol file that is missing), then `vigil groups` of a service, with
`--group` one group's reports, and `vigil report` one report. Each answer names the calls that go on from it. What no answer
says (the runs, their counts, a trace) the queries above read here.
