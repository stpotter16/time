# systemd setup: hours + litestream

Runs the `hours` binary as a dedicated unprivileged user, sharing the
existing box-wide `litestream.service` (already running unprivileged as
its own `litestream` user for `biodata` and `dump`) via a group shared
with hours' data directory.

This replaces the Fly/Docker deployment. The Fly app has been decommissioned
and `Dockerfile`, `docker-entrypoint`, `fly.toml`, `.dockerignore`, the
Fly-flavored `.env.example`, and `dev-scripts/deploy.sh` have been removed
from the repo accordingly.

## 1. Build the binary

```bash
./dev-scripts/build-release-server.sh   # produces ./release/hours
```

## 2. Create the hours user and shared group

The `litestream` user already exists on this box (set up for `biodata`,
already shared with `dump`) — no need to create it again, just add it to
hours' new group.

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin hours

sudo groupadd hours-data
sudo usermod -aG hours-data hours
sudo usermod -aG hours-data litestream
```

## 3. Create directories and set permissions

```bash
sudo mkdir -p /opt/hours /etc/hours /var/lib/hours

sudo chown hours:hours-data /var/lib/hours
sudo chmod 2770 /var/lib/hours   # setgid: new files inherit the hours-data group
```

## 4. Install the hours binary and unit

```bash
sudo cp release/hours /opt/hours/hours
sudo cp systemd/hours.service /etc/systemd/system/hours.service

sudo cp systemd/hours.env.example /etc/hours/hours.env
sudo chown root:hours-data /etc/hours/hours.env
sudo chmod 640 /etc/hours/hours.env
sudo $EDITOR /etc/hours/hours.env   # fill HOURS_SESSION_ENV_KEY, HOURS_PASSPHRASE
```

`/etc/hours/hours.env` should contain:

```
HOURS_DB_PATH=/var/lib/hours
PORT=8080
HOURS_SESSION_ENV_KEY=<generated>
HOURS_PASSPHRASE=<generated>
```

## 5. litestream's packaged unit override — already in place

`litestream.service`'s drop-in at `/etc/systemd/system/litestream.service.d/override.conf`
(set up for `biodata`, already reused by `dump`) already runs it as the
unprivileged `litestream` user with `After=`/`Wants=network-online.target`.
Nothing to change here — supplementary group membership (step 2) is enough
for it to pick up access to `/var/lib/hours`; the override doesn't need
hours-specific edits.

## 6. Add hours' entry to the shared litestream.yml

`litestream.yml` in this repo defines hours' replica config as one `dbs:`
entry. **Merge it into the existing on-box `/etc/litestream.yml`** (which
already has biodata's and dump's entries) — don't overwrite the file, and
don't hand-edit the merged copy going forward; always regenerate it by
combining the current `dbs:` entries from each app's repo.

Hours' entry has no `access-key-id`/`secret-access-key` of its own — this
litestream instance uses one shared S3 identity across every bucket it
replicates (biodata's, dump's, and hours' alike), so credentials live in
exactly one place in the merged file: the existing top-level global block
already set up for biodata. Don't add a second one for hours — litestream
only supports a single global credentials block per config file, and a
second one (even if scoped per-replica) would just be a redundant thing to
keep in sync for no benefit, since the identity is the same either way.

```bash
sudo $EDITOR /etc/litestream.yml   # add hours' dbs: entry from this repo's litestream.yml
sudo chown root:litestream /etc/litestream.yml
sudo chmod 640 /etc/litestream.yml
```

## 7. Add hours' bucket vars to litestream's env file

Hours' `litestream.yml` pulls `${HOURS_LITESTREAM_BUCKET}`,
`${HOURS_LITESTREAM_ENDPOINT}`, and `${HOURS_DB_PATH}` — no credential
vars, since those come from the one shared global block covered in step 6.

These are **not** the var names hours' `litestream.yml` used to have —
it originally pulled the generic `${LITESTREAM_BUCKET}`/`${LITESTREAM_ENDPOINT}`
(inherited from the single-app Fly/Docker setup, where that was fine
because nothing else shared the file). `dump` already claims those exact
generic names in the shared `litestream.env`, so merging hours unchanged
would have silently overwritten dump's bucket/endpoint with hours' values
the moment both entries loaded from the same file. Hours' `litestream.yml`
has been renamed to the `HOURS_`-prefixed vars above as part of this
change specifically to avoid that collision. If a fourth app ever joins
this shared litestream instance, check its var names against all three
existing apps' before merging — the prefixing is a per-app convention, not
something litestream enforces.

Add hours' vars to the existing shared env file rather than creating a new
one — it's a plain `KEY=VALUE` file, safe to edit in place (unlike a
systemd unit drop-in, which has to be rewritten whole):

```bash
sudo $EDITOR /etc/litestream/litestream.env
```

Add:

```
HOURS_DB_PATH=/var/lib/hours
HOURS_LITESTREAM_BUCKET=
HOURS_LITESTREAM_ENDPOINT=
```

(Permissions on this file are already `root:litestream 640` from
biodata's setup — no change needed.)

## 8. Restore data (manual, first boot / disaster recovery only)

`litestream.service` only runs `litestream replicate` — no automatic
restore-on-start. Restore only matters once per box (initial provisioning
or actual disaster recovery), so it isn't wired into `ExecStartPre=`;
baking it in would make every ordinary restart/reboot pay the cost of
`litestream restore`'s generation/WAL enumeration, and — since
`hours.service` only soft-depends on litestream (`Wants=`, not
`Requires=`) — that cost wouldn't even protect hours from starting with an
empty database anyway. Run this by hand instead, once, before starting
`hours.service` for the first time (skip entirely for a genuinely fresh
deployment with no existing backup — hours will just create a new
database):

```bash
sudo -u litestream bash -c '
  set -a; source /etc/litestream/litestream.env; set +a
  litestream restore -v -if-replica-exists "${HOURS_DB_PATH}/hours.sqlite"
'
ls -la /var/lib/hours/
```

litestream writes restored files as `-rw-------` (owner `litestream` only)
regardless of umask — this is not the same gap `UMask=0007` on
`hours.service` fixes (that only covers files the `hours` process itself
creates, not litestream's). Left alone, hours can't open the db it just
restored. Fix the mode before starting `hours.service`, and clean up
litestream's leftover restore scratch files:

```bash
sudo chmod 660 /var/lib/hours/hours.sqlite
sudo rm -f /var/lib/hours/hours.sqlite.tmp-wal /var/lib/hours/hours.sqlite.tmp-shm
ls -la /var/lib/hours/
```

`systemd/litestream-restore-if-missing.sh` in this repo does the same
"only restore if the local file doesn't already exist" check plus the
`chmod`/cleanup above automatically — copy it to the box and run it
directly if you'd rather not do those steps by hand:

```bash
sudo cp systemd/litestream-restore-if-missing.sh /usr/local/bin/hours-litestream-restore-if-missing.sh
sudo chown root:root /usr/local/bin/hours-litestream-restore-if-missing.sh
sudo chmod 755 /usr/local/bin/hours-litestream-restore-if-missing.sh

sudo -u litestream bash -c '
  set -a; source /etc/litestream/litestream.env; set +a
  /usr/local/bin/hours-litestream-restore-if-missing.sh
'
```

If a restore ever seems to hang, time it directly rather than guessing —
`restore` looks up its replica config by matching its `DB_PATH` argument
against `litestream.yml`'s configured `dbs[].path`, so pass the real path
and use `-o` to redirect actual output elsewhere to test safely without
touching the real db file:

```bash
sudo -u litestream bash -c '
  set -a; source /etc/litestream/litestream.env; set +a
  time litestream restore -o /tmp/hours-restore-test.sqlite -if-replica-exists "${HOURS_DB_PATH}/hours.sqlite"
'
ls -la /tmp/hours-restore-test.sqlite
sudo rm -f /tmp/hours-restore-test.sqlite
```

## 9. Start everything

```bash
sudo systemctl daemon-reload

sudo systemctl enable --now hours.service
sudo systemctl restart litestream   # picks up hours' merged config + new env vars

sudo systemctl status hours.service litestream
sudo systemctl cat litestream       # confirm the override still shows User=litestream, Group=litestream
journalctl -u hours.service -u litestream -f
```

## 10. Verify

```bash
sudo -u litestream test -r /var/lib/hours/hours.sqlite && echo "litestream can read the db"
sudo -u litestream test -w /var/lib/hours/hours.sqlite && echo "litestream can write to the db"
sudo -u hours test -w /var/lib/hours && echo "hours can write to the data dir"

curl -i http://localhost:8080/
```

If the second check fails (or `journalctl -u litestream` shows "attempt to
write to a readonly database"), see the UMask note below — it's almost
always the db/WAL files being group-unwritable, not the directory.

Confirm graceful shutdown works (validates `KillSignal=SIGINT` in
`hours.service`, since the app only handles SIGINT, not SIGTERM):

```bash
sudo systemctl kill -s SIGINT hours
journalctl -u hours -n 20    # should show "Received termination signal. Shutting down"
```

## Fallback to root if litestream can't start

```bash
sudo rm -rf /etc/systemd/system/litestream.service.d
sudo systemctl daemon-reload
sudo systemctl restart litestream
```

Root already has full access to `/var/lib/hours`, so no group changes need
reverting — this affects biodata and dump too, since it's the same shared
litestream instance. `hours.service`'s own hardening is a separate unit
and unaffected either way.

## Notes

- **Group-writable db files (UMask)**: the setgid bit on `/var/lib/hours`
  (`chmod 2770` in step 3) makes new files inherit the `hours-data`
  *group*, but doesn't change the *mode* bits — with systemd's default
  `umask 0022`, files hours creates come out `rw-r--r--`, so litestream (a
  group member, not the owner) can read `hours.sqlite` but not write to
  it, causing "attempt to write to a readonly database" in `journalctl -u
  litestream`. `hours.service` sets `UMask=0007` so any file hours creates
  (the db, and the `-wal`/`-shm` files SQLite creates alongside it in WAL
  mode) comes out `rw-rw----` instead. If you hit this on an existing
  install, fix the already-created files directly: `sudo chmod 660
  /var/lib/hours/hours.sqlite*`. Don't chmod the *directory* to `660` —
  directories need the execute bit to be traversable, so that would break
  both processes' access entirely; `2770` from step 3 is already correct.
- **litestream.yml credentials and var names**: hours' `litestream.yml`
  originally carried its own top-level `access-key-id`/`secret-access-key`
  (fine for the single-app Fly/Docker setup, where it supplied its own
  identity) and referenced the generic `${LITESTREAM_BUCKET}`/
  `${LITESTREAM_ENDPOINT}` for its bucket. Both had to change for the
  shared instance: the credentials block was dropped entirely (this
  litestream instance uses one shared S3 identity for every bucket it
  replicates, so credentials belong in exactly one place — the existing
  global block in the merged `/etc/litestream.yml` — not duplicated per
  app), and the bucket/endpoint vars were renamed to the `HOURS_`-prefixed
  versions to avoid colliding with `dump`, which already claims the
  generic names in the shared `litestream.env` (see step 7).
- **SIGINT vs SIGTERM**: `cmd/server/main.go` only handles `os.Interrupt`
  (SIGINT), not SIGTERM. `hours.service` sets `KillSignal=SIGINT` so
  `systemctl stop`/`restart` still trigger the app's graceful
  `server.Shutdown()` instead of a hard kill.
- **Startup ordering**: `hours.service` sets `After=litestream.service` and
  `Wants=litestream.service` — soft dependency, so a litestream failure
  doesn't take hours down with it, and restore being manual (step 8) means
  there's no automatic-restore completion for a hard `Requires=` to
  actually wait on.
- **`snapshot-interval` and restore time**: litestream 0.3.13 (the version
  the now-removed Dockerfile pinned; same major version biodata and dump
  run) has no compaction — WAL segments accumulate between snapshots rather than
  getting merged, so a long `snapshot-interval` with a short
  `sync-interval` can build up many small objects that slow down future
  restores. Hours' `litestream.yml` uses `snapshot-interval: 24h` /
  `sync-interval: 1s`, the same starting point `dump` used before its
  write volume hadn't yet been characterized — revisit if restores start
  feeling slow as usage grows.
- **Port**: `cmd/server/main.go` falls back to `8080` when `PORT` is
  unset, which already matches the port used here — the unit still sets
  `PORT` explicitly via `EnvironmentFile=`, so this is a non-issue, but
  worth knowing there's no mismatched dev/prod default to account for
  (unlike an app whose in-code fallback diverges from its deployed port).
