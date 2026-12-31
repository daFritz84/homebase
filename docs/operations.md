# Operations

Day-2 tasks: keeping the stack up to date, backing up irreplaceable data, and the open roadmap.

- [Stack Update Procedure](#stack-update-procedure)
- [Backups](#backups)
- [Update the stack](#update-the-stack)
- [Authelia MFA recovery](#authelia-mfa-recovery)
- [OS (Debian) updates](#os-debian-updates)
- [Appstore as Inspiration](#appstore-as-inspiration)

## Stack Update Procedure

### Check Health

```bash
systemctl --user status podman-compose@caddy
systemctl --user status podman-compose@adguard-home
systemctl --user status podman-compose@homepage
systemctl --user status podman-compose@wanderer
systemctl --user status podman-compose@jellyfin
systemctl --user status podman-compose@stirling-pdf
systemctl --user status podman-compose@bookorbit
systemctl --user status podman-compose@music-player
systemctl --user status podman-compose@monitoring
systemctl --user status node-exporter
systemctl --user status podman-stats-export.timer
systemctl --user status fritzbox-stats-export.timer
systemctl --user status truenas-stats-export.timer
systemctl --user status apt-stats-export.timer
systemctl --user status backup-all.timer
systemctl --user status backup-verify.timer
systemctl --user status prune-orphaned-healthchecks.timer
systemctl --user status podman-compose@rustdesk
systemctl --user status podman-compose@homeassistant
systemctl --user status podman-compose@authelia
systemctl --user status podman-compose@cloudflared
podman ps
```

### Backups

Three layers, each owned by exactly one mechanism:

| Layer | Owner | Examples |
| --- | --- | --- |
| Immutable config | **git** (this repo; server→workstation drift flow) | Caddyfile, AdGuardHome.yaml, monitoring/, compose.yaml |
| Secrets (regenerable) | **Bitwarden** `provision-*-secrets.sh` | `.env*`, cloudflared credentials |
| Irreplaceable data | **restic → rclone (WebDAV)** (Hetzner Storage Share) | the 10 `backup-*.sh` archives below |

Komodo (and its built-in scheduled backups) is gone — its database held only rebuildable
state. The scripts below cover everything that cannot be rebuilt; the weekly timer runs
all of them automatically and ships the archives offsite, encrypted client-side (the
archives contain private keys, 2FA factors, signing keys — the share never sees
plaintext).

**Each `backup-*.sh` stops and starts its service through the systemd unit**
(`systemctl --user stop/start podman-compose@<project>`, not a bare
`podman-compose down`/`up -d`): the unit's `ExecStart=podman-compose wait`
tracks the running containers, and `down` removes them out from under it —
the reap races into a `failed` exit (observed 2026-11-22: rustdesk's
3-container pod → exit 125 → `is-system-running` degraded). Stopping via the
unit runs `podman pod stop` (containers stop, never removed), so the unit
keeps owning the pod and ends `active` after the run; the quiesced containers
give a consistent snapshot and the bind-mounted `data/` is untouched.
`systemctl stop` is a no-op on a failed/inactive unit (systemd skips
`ExecStop`), so each script also runs `podman pod stop pod_<project>`
(idempotent) and **refuses to archive if any container is still up** —
guaranteeing a quiesced snapshot even when a unit is in a failed state at
backup time (a hot tar of a live SQLite/PostgreSQL DB is the failure mode).

**Retention contract** (knobs in `backup/backup.conf`): RPO 7 d; point-in-time recovery
~6 months (~11 snapshots: `--keep-weekly 5 --keep-monthly 6 --keep-last 2`); local
newest 4 archives per service (~1 month on-host); repo budget 5 GB (Storage Share
quota is unlimited — the repo budget alert is the capacity tripwire).
Growth drivers (wanderer GPX uploads, bookorbit `data/app/` covers, stirling
`data/storage/`, HA `.storage/`) are monotonic; dedup + prune bound the repo at
~baseline + ~26 weeks of deltas. **The archives are uncompressed tar on
purpose** — gzip streams defeat restic's chunk dedup (the first gzipped
snapshot 2026-11-22 added 9.79 GiB, ~100% new data); uncompressed tars dedup
across weeks (sqlite pages, append-only GPX/cover dirs). The jellyfin archive
excludes `data/metadata` (2.5 GB of nfo/artwork — a library scan rebuilds it)
and `data/log`.

**Automation** (systemd user units, `systemd/install-user-units.sh`):

- `backup-all.{service,timer}` — Sun ~03:15, `Persistent=true`: runs every service
  script, `restic backup` + `restic check`, local prune (**only after a verified
  upload** — the local safety net never shrinks when the WAN is down), `restic forget`
  (metadata-only, NO prune).
- `backup-verify.{service,timer}` — 1st ~04:15: `restic prune` (the ONLY destructive
  remote op — monthly, not weekly: every prune creates file versions + trashbin
  entries on Nextcloud) immediately followed by `restic check --read-data` (full repo
  read — integrity proof after the destructive op).
- Observability: `backup/export-backup-stats.sh` → `backup.prom` textfile (written by
  both units, never per-scrape); alerts `monitoring/vmalert/rules/backup.yml`
  (BackupStale 8 d/15 d, BackupJobFailed, BackupVerifyStale 40 d, NextcloudQuotaLow
  20 GB/5 GB, ResticRepoBudgetExceeded 5 GB); panels in the Grafana "Backups" row.
- Secrets: `backup/provision-backup-secrets.sh` (Bitwarden `restic-backup-password` +
  `nextcloud-backup-app-token`) → `backup/.env.secret` (0600). **Losing the restic
  password makes the offsite repo permanently unreadable.** restic removed its native
  webdav backend in 0.18.0, so the repo spec is `rclone:homebase:homebase` and the
  webdav remote is configured entirely via `RCLONE_CONFIG_HOMEBASE_*` env vars in the
  same 0600 file (no rclone.conf; the app token never leaves `.env.secret`).

**Cleanup — quota has four consumers, each with an owner:**

| Quota consumer | Owner | Automation |
| --- | --- | --- |
| restic snapshots | `restic forget` | weekly (metadata-only, cheap) |
| restic pack files | `restic prune` | monthly in `backup-verify`, right before `check --read-data` |
| Nextcloud file versions of rewritten `index/`+`config`+`snapshots/` | Storage Share Versions app (not user-configurable) | bounded by the 25-versions-per-file default cap; the quota alert is the tripwire |
| Nextcloud trashbin of pruned packs | Storage Share "Deleted files" app | **set retention to 7 d in the web UI** (one-time rollout step — WebDAV `DELETE` lands in the trashbin, 30 d default silently re-fills quota every prune cycle) |

**One-time setup on the server** (Storage Share web UI first: create the app token for
the DAV user + set "Deleted files" retention to 7 days):

```bash
cd ~/src/homebase/backup
./install-restic.sh                       # pinned binary, sha256-verified
./install-rclone.sh                       # restic's webdav backend died in 0.18.0
NEXTCLOUD_HOST=cloud-XXXXXXXX.hbts.net NEXTCLOUD_USER=<dav-user> \
  ./provision-backup-secrets.sh           # Bitwarden unlocked
set -a; . ./.env.secret; set +a
restic init                               # repo path homebase/ in the DAV home
./run-weekly-backups.sh                   # manual end-to-end run
../systemd/install-user-units.sh
systemctl --user enable --now backup-all.timer backup-verify.timer
```

**Baseline (recorded at rollout 2026-11-22):** single archive per service,
`ls -la ~/.local/share/*/backups` after the first slim run; repo size from
`restic stats --mode raw-data` total_size; quota from the OCS endpoint:

| Service | Archive size |
| --- | --- |
| authelia | 732 K |
| wanderer | 168 M |
| jellyfin | 83 M (metadata excluded) |
| stirling-pdf | 532 K |
| bookorbit | 77 M |
| homeassistant | 13 M |
| rustdesk | 180 K |
| grafana | 30 M |

Initial repo size: **181 MiB** (443 MiB content, zstd via repo format v2) — well
under the 5 GB budget. Storage Share quota is **unlimited** (OCS `free/total =
-3`); account-wide `used` = 435 GiB at rollout. Re-check after the first prune
cycle (versions/trashbin bound check).

**Restore drill (quarterly, manual):** `backup/restore-drill.sh` restores the latest
snapshot to a private temporary directory and removes it on exit. It checks every
current `.tar` and legacy `.tar.gz` archive, extracts representative Authelia and
Jellyfin archives, validates the Authelia LDIF and OIDC key, and runs read-only
SQLite `integrity_check` on Authelia's factors DB and Jellyfin's `jellyfin.db` —
PASS/FAIL. This is an offline data-integrity drill: it does not start or stop
services, launch containers, or modify the restic repository or production data.
A backup you never restored is a hope, not a plan.

**Pre-image-bump runs:** the per-service sections below mark the archives that must be
taken **manually before every image bump** (forward-only DB migrations) — the weekly
timer does not cover that. Per-service restore procedures stay below.

### Wanderer data backups

Wanderer's `wanderer/data/` (PocketBase db, GPX uploads, Meili index) is
irreplaceable user data. Run from the service checkout on the server:

```bash
cd wanderer && ./backup-wanderer-data.sh
```

The script stops the service, archives `data/` (excluding the rebuildable Meili
index `data/data.ms`) to
`~/.local/share/wanderer/backups/wanderer-data-<date>.tar`, and restarts it.
Cadence: the weekly timer (`backup-all.timer`) runs this automatically; take one
manually after every significant trail import. Restore: stop the service,
`rm -rf data && tar xf <archive>`, start.

### Jellyfin data backups

Jellyfin's `jellyfin/data/` is the irreplaceable, secret-bearing artifact:
`jellyfin.xml` (incl. the VAAPI/transcoding settings), users, password
hashes, API keys and the plugin DB. Run from the service checkout on the
server:

```bash
cd jellyfin && ./backup-jellyfin-data.sh
```

The script stops the service, archives `data/` (owner-only, mode `0600`;
the sibling `cache/` is rebuildable and the media dirs `/srv/media/{filme,serien}`
are CIFS automounts — both excluded by construction) to
`~/.local/share/jellyfin/backups/jellyfin-data-<date>.tar`, and restarts
it. No `podman unshare` needed — the image runs as root and rootless Podman
maps container root to the host user, so `data/` is host-user-owned
(services.md, "Jellyfin (Media Server)"). Cadence: the weekly timer runs this automatically; take one manually right
after admin creation and after library/user/plugin changes, and **before every
image bump** (DB migrations are forward-only). Restore: stop
the service, `rm -rf data && tar xf <archive>`, start. The script
stops/starts the service through the systemd unit (`systemctl --user
stop/start podman-compose@jellyfin`), so the unit keeps owning the pod and
ends `active` after the run — no manual re-adopt needed.
With the NAS offline the restart cannot start the container (the `/srv/media`
binds are required): the script reports it as a warning, not a failure — the
`data/` archive is already written; start the service once the NAS is online.

### Stirling PDF data backups

Stirling PDF's `stirling-pdf/data/configs/` is the irreplaceable,
secret-bearing artifact: `settings.yml`, the built-in user DB, nightly DB
backups and the generated keys; `data/storage/` holds user-saved files.
Run from the service checkout on the server:

```bash
cd stirling-pdf && ./backup-stirling-pdf-data.sh
```

The script stops the service, archives `data/` (owner-only, mode `0600`;
the rebuildable `data/logs` is excluded) to
`~/.local/share/stirling-pdf/backups/stirling-pdf-data-<date>.tar`, and
restarts it. It archives via `podman unshare tar cf … data/`: the app writes
uid-1000-owned mode-700 dirs that the host user
cannot read — a plain `tar` fails on them; namespace uid 0 has DAC override
over the mapped range. Cadence: the weekly timer runs this automatically; take
one manually right after admin/account setup (configs/ then holds keys + user
DB) and **before every image bump** (DB migrations are forward-only). Restore: stop the service, `rm -rf data && tar xf
<archive>`, `podman unshare chown -R 1000:1000 data`, start. The script
stops/starts the service through the systemd unit (`systemctl --user
stop/start podman-compose@stirling-pdf`), so the unit keeps owning the pod
and ends `active` after the run — no manual re-adopt needed.

### BookOrbit data backups

BookOrbit's `bookorbit/data/postgres/` is the irreplaceable artifact: the
pgvector DB holds users, libraries, reading progress, highlights and the
OIDC account links; `data/app/` (covers, Book Dock staging, derived data)
is partially rebuildable via rescan but included for a complete restore.
The `/srv/books` library is NOT covered (same as
jellyfin media/) — it has its own offsite replica ("Books library
sync" below). Run from the service checkout on the server:

```bash
cd bookorbit && ./backup-bookorbit-data.sh
```

The script stops the service, archives `data/` (owner-only, mode `0600`)
to `~/.local/share/bookorbit/backups/bookorbit-data-<date>.tar`, and
restarts it. It archives via `podman unshare tar cf … data/`
(stirling pattern): the app writes uid-1000-owned mode-700 dirs
that the host user cannot read — a plain `tar` fails on them; namespace
uid 0 has DAC override over the mapped range. Cadence: the weekly timer runs
this automatically; take one manually right after setup (the DB then holds
users + OIDC links) and **before every image bump** (DB migrations are
forward-only). Restore: stop the service, `rm -rf data
&& tar xf <archive>`, start. The script stops/starts the service through
the systemd unit (`systemctl --user stop/start podman-compose@bookorbit`),
so the unit keeps owning the pod and ends `active` after the run — no manual
re-adopt needed.

### Books library sync

The BookOrbit library master is `/srv/books` on the VM root disk
(`docs/services.md` "Books volume"); the Storage Share `Sync/Books`
folder is a **one-way rclone mirror replica** — the offsite copy. The
Share copy is **server-owned**: the PC's Nextcloud client must
selective-sync-exclude `Sync/Books` (and the retired `Sync/Calibre`),
PC edits would be clobbered by the next push.

```bash
cd ~/src/homebase/bookorbit
./sync-books-to-share.sh --dry-run          # preview, no metrics written
systemctl --user start bookorbit-books-sync.service   # manual push
systemctl --user list-timers bookorbit-books-sync.timer
rclone check /srv/books books:Sync/Books    # replica verification
./tools/dedup-restructure-library.sh        # library restructure, dry-run
./tools/dedup-restructure-library.sh --apply  # stage /srv/books.new + reports
./tools/suggest-unsorted-moves.sh           # map Unsorted/ files to targets (read-only CSV)
./tools/suggest-unsorted-moves.sh --apply   # apply the confident subset (moves via app container)
```

- **Share/WAN down:** the push fails, `BooksSyncFailed` fires, the
  library itself is unaffected (local disk). `Persistent=true` catches
  up after downtime.
- **Mirror semantics:** `rclone sync` deletes on the Share what is
  gone from the server — **filtered to book formats** (see
  docs/services.md), so Share-only extras (videos, zips) are never
  touched. Recovery = Nextcloud trashbin/versions.
- **Backup risk (accepted, user decision 2026-12-12):** the Share
  mirror is the **only off-host copy** — `/srv/books` is NOT in the
  restic pipeline (`backup/backup.conf` SERVICES covers service data
  dirs only; 27 GB of books would blow the 5 GB repo budget and land
  on the same Hetzner provider). A master-side deletion propagates to
  the Share on the next push; the safety net is Nextcloud's built-in
  versioning + trashbin, not point-in-time backups. Accepted because
  the content is re-downloadable (Humble/publisher accounts).
- **Adding books via the Share:** drop book-format files into
  `Sync/Books`, pull once with the same filter
  (`rclone copy books:Sync/Books /srv/books --ignore-case --include
  "**.{epub,pdf,mobi,azw3,azw,fb2,kepub,cbz,cbr,djvu,zip}"`), rescan
  in-app. The timer push never pulls Share-side additions.
- **Unsorted queue (permanent):** the restructure/add-books flows route
  undecidable files to `Unsorted/` — never guessed. Map them with
  `./tools/suggest-unsorted-moves.sh` (PDF `/Info` metadata + filename
  heuristics → CSV of `current,suggested,basis`; read-only), review the
  CSV, then `--apply` moves the confident subset (falls back to
  `podman exec` the app container because root-owned dirs in
  root-mapped `/srv/books` are not writable by chef). Undecidable
  residue stays in `Unsorted/` (title-only dir per file; zip
  supplements of books not in the library). After any move, restart
  `podman-compose@bookorbit` (startup rescan re-links paths) and let
  BookOrbit's in-app cleanup tool flag stale records — deleting
  file-missing records is file-safe (probed 2026-12-12).
- **Restructure swap (2026-12-11 flow):** after
  `./tools/dedup-restructure-library.sh --apply` staged `/srv/books.new`
  and the reports look clean: `mv /srv/books /srv/books.old && mv
  /srv/books.new /srv/books`, `podman unshare chown 1000:1000
  /srv/books`, **restart `podman-compose@bookorbit`** (the bind mount
  pins the old inode — without the restart the app serves the old
  tree), run the sync, rescan + re-tag in-app from the reports. Keep
  `/srv/books.old` until the timer + app are clean, then delete.
  Video courses live in Share `Sync/Courses/` (outside the mirror;
  exclude it on the PC too). Zips are mirror-visible since then.
  **Retention on the Storage Share: not probed (user skipped at
  rollout 2026-12-10) — check the web UI settings before relying on
  trashbin recovery; do not assume 30 d.**
- **Restore the library (VM disk loss):** reseed from the Share —
  `sudo mkdir -p /srv/books && sudo chown chef:chef /srv/books`,
  `rclone copy books:Sync/Books /srv/books`,
  `podman unshare chown 1000:1000 /srv/books`, restart
  `podman-compose@bookorbit`, rescan in-app.
- **Token rotation:** create a new app token in the Share web UI
  (personal user), update the Bitwarden item
  `nextcloud-books-app-token`, re-run
  `NEXTCLOUD_HOST=… NEXTCLOUD_BOOKS_USER=… ./provision-bookorbit-secrets.sh`
  (the sync script reads `.env.secret` per run — no container
  recreate needed; the app container keeps the stale copy in its env,
  harmless).
- **Deletion-behavior probe (unverified upstream, not probed — user
  skipped at rollout 2026-12-10):** upload a test book in-app, delete
  it in-app, then check the file in `/srv/books`, on the Share (after
  a manual sync) and in the Share trashbin. STORAGE.md documents
  read-only libraries only — verify before relying on file removal.

### Grafana data backups

Grafana's `monitoring/data/grafana/` is the irreplaceable, secret-bearing
artifact: the sqlite DB holds the admin account, service-account API keys (the
Homepage grafana widget's key), folders and non-provisioned dashboards.
Dashboards, datasources, scrape targets, alert rules and routing are **git**
(`monitoring/`) — not data — so this archive is the small irreplaceable part.
VictoriaMetrics' `monitoring/data/victoriametrics/` (the TSDB) is the metric
history: rebuildable only from future scrapes, so back it up if history matters
(a plain `tar cf` of `data/victoriametrics/` with the service stopped; VM's
enterprise snapshot API is not in the OSS image). Alertmanager's
`data/alertmanager/` (silences) is ephemeral — not backed up. Run from the
service checkout on the server:

```bash
cd monitoring && ./backup-grafana-data.sh
```

The script stops the service, archives `data/grafana/` (owner-only, mode `0600`)
to `~/.local/share/monitoring/backups/grafana-data-<date>.tar`, and restarts
it. It archives via `podman unshare tar cf … data/grafana/`
(stirling pattern): the image runs as the grafana user (uid 472)
and the runtime dirs `data/grafana/{csv,png,pdf}` are mapped-subuid-owned
mode-restricted — a plain `tar` fails on them (observed 2026-11-22).
Cadence: the weekly timer runs this automatically; take one manually right
after setup (the API key + admin prefs) and **before every image bump**. Restore: stop the service,
`rm -rf data/grafana && tar xf <archive>`, start. The script stops/starts
the service through the systemd unit (`systemctl --user stop/start
podman-compose@monitoring`), so the unit keeps owning the pod and ends
`active` after the run — no manual re-adopt needed.

### Homepage wallpaper backup

`homepage/config/images/wallpaper.jpg` (the active dashboard background) is a
gitignored runtime asset — the server copy is the source of truth, so it needs
offsite coverage like the archives above. Run from the service checkout:

```bash
cd homepage && ./backup-homepage.sh
```

The script archives `config/images/` (no service stop — static files, no
quiesce needed) to `~/.local/share/homepage/backups/homepage-data-<date>.tar`;
the weekly timer runs it via the `homepage:homepage-data` SERVICES entry.
Restore: `tar xf <archive>` into `homepage/`, restart
`podman-compose@homepage` (image discovery at container start). Provenance +
license of the current wallpaper: `homepage/config/images/README.md`.

### RustDesk data backups

`rustdesk/data/` is the irreplaceable, secret-bearing artifact: `id_ed25519`
(the server **private** key) + `id_ed25519.pub` (the Key every client
configures), `db_v2.sqlite3` (the client ID registry) and `tailscale/` (the
sidecar's node-key state). Losing it means rotating the keypair and
reconfiguring **every** controlled client, re-registering every ID, and
re-authing the tailnet node. Run from the service checkout on the server:

```bash
cd rustdesk && ./backup-rustdesk-data.sh
```

The script stops the service, archives `data/` (owner-only, mode `0600` — the
archive contains private keys) to
`~/.local/share/rustdesk/backups/rustdesk-data-<date>.tar`, and restarts
it. No `podman unshare` needed — both images run as root and rootless Podman
maps container root to the host user, so `data/` is host-user-owned
(services.md, "RustDesk"). Cadence: the weekly timer runs this automatically; take one manually right
after first start (the keypair is born there) and **before every image bump**
(sqlite migrations are forward-only). Restore: stop the service, `rm -rf data && tar xf <archive>`,
start. The script stops/starts the service through the systemd unit
(`systemctl --user stop/start podman-compose@rustdesk`), so the unit keeps
owning the pod and ends `active` after the run — no manual re-adopt needed.

### Home Assistant config backups

Home Assistant's `homeassistant/config/` holds the irreplaceable
UI-managed state — `.storage/` (integrations, dashboards, users, long-lived
access tokens) and `secrets.yaml` are gitignored. Run from the service checkout
on the server:

```bash
cd homeassistant && ./backup-ha-config.sh
```

The script stops the service, archives `config/` (owner-only, mode `0600`) to
`~/.local/share/homeassistant/backups/ha-config-<date>.tar`, and restarts
it. Cadence: the weekly timer runs this automatically; take one manually after
significant automation/integration changes and right after onboarding. Restore: stop the service,
`rm -rf config && tar xf <archive>`, start.

### Authelia backups

The authelia stack holds the irreplaceable identity data: the OpenLDAP
directory (users) and the sqlite DB (TOTP/WebAuthn factors), plus the
gitignored OIDC signing keys in `authelia/config/keys/`. Run from the service
checkout on the server:

```bash
cd authelia && ./backup-authelia.sh
```

The script stops the service, dumps the directory with offline `slapcat`,
copies the sqlite volume and `config/keys/`, and archives everything
(owner-only, mode `0600`) to `~/.local/share/authelia/backups/authelia-<date>.tar`,
then restarts. Cadence: the weekly timer runs this automatically + after every
user/group change. Restore
(order matters — authelia opens the sqlite DB and reads the keys at startup,
so they must be in place BEFORE it starts, not under a running process):
stop the service, recreate `.env.secret` from Bitwarden
(`./provision-authelia-secrets.sh` — the storage encryption key that
decrypts the factors DB is NOT in the archive), `podman-compose up -d
openldap` (creates fresh volumes — under 2.6.15 the bootstrap consumes
`LDAP_BOOTSTRAP_*` env vars, NOT the 1.x `LDAP_ADMIN_PASSWORD`: pass
`LDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED` and
`LDAP_BOOTSTRAP_DATA_ADMIN_PASSWORD_HASHED` (the `{SSHA}` hash of the
Bitwarden admin password) in the environment, and note the 2.x bootstrap
creates the data admin itself, so `bootstrap.ldif`'s `cn=admin` add then
collides — use `ldapadd -c`), load the archived LDIF with `ldapadd`,
copy the sqlite file into the `authelia_authelia-db` volume and
`config/keys/` while authelia is still stopped, then `podman-compose up -d`
the rest.

### Authelia MFA recovery

Second factors (Bitwarden passkey primary + TOTP backup, see
[services.md](services.md), "MFA enrollment") are enforced: `two_factor` on
every walled-app rule and all four OIDC clients. Recovery paths:

- **Passkey lost** (vault lockout, extension breakage): at the 2FA step pick
  **TOTP** — no server action needed. Re-enroll a passkey from the portal
  afterwards (the elevation OTP is written to
  `~/src/homebase/authelia/config/notifier/notification.txt` — `tail -f` it
  over SSH **before** starting the ceremony, the code TTL is ~2 minutes).
- **Both factors lost** (e.g. Bitwarden + phone gone): SSH in (always
  available; Cockpit and the HA loopback picker are unaffected), then from
  `~/src/homebase/authelia`:

```bash
systemctl --user stop podman-compose@authelia
podman run --rm --env-file .env.secret -v "$PWD/config:/config" \
  -e X_AUTHELIA_CONFIG_FILTERS=template docker.io/authelia/authelia:4.39.28 \
  authelia storage user webauthn delete sseifried --all --config /config/configuration.yml
podman run --rm --env-file .env.secret -v "$PWD/config:/config" \
  -e X_AUTHELIA_CONFIG_FILTERS=template docker.io/authelia/authelia:4.39.28 \
  authelia storage user totp delete sseifried --config /config/configuration.yml
systemctl --user start podman-compose@authelia
```

  Log in at the portal — the `two_factor` policy forces re-registration at
  login.
- **Self-service delete** (factor present, want to remove it): portal device
  management requires elevation; the OTP code is written to
  `~/src/homebase/authelia/config/notifier/notification.txt` — read it over
  SSH.
- **DB restore**: `backup-authelia.sh` archive +
  `./provision-authelia-secrets.sh` (unlocked vault) to recreate
  `.env.secret` (the storage encryption key is Bitwarden-only) — see
  "Authelia backups" above.

Factor verification (passkey): the same `podman run` pattern with
`authelia storage user webauthn list sseifried` (stop the unit first on
`SQLITE_BUSY` — the service holds the DB). 4.39 has no `totp list` — verify
TOTP in the portal UI and by completing a test login that selects TOTP.

### Update the stack

1. Update the repository

```bash
cd ~/src/homebase
git pull --rebase --autostash
```

> **Live config drift:** AdGuard Home rewrites `adguard-home/config/AdGuardHome.yaml` on every
> UI change, so the server checkout is routinely dirty. Always pull with
> `git pull --rebase --autostash` — never `git checkout -- .` on the server, that discards live
> UI changes. The server deploy key is read-only, so commit live config diffs from the
> workstation (copy the server's `AdGuardHome.yaml` over, review, commit, push).

2. Pull new images

```bash
cd caddy
podman-compose pull
podman-compose build   # Caddy is a local build (Cloudflare DNS plugin) — rebuild after image bumps
podman run --rm --env-file .env homebase-caddy:2.11.7 \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile   # must print "Valid configuration"

cd adguard-home
podman-compose pull

cd ../homepage
podman-compose pull

cd ../wanderer
podman-compose pull

cd ../jellyfin
podman-compose pull

cd ../stirling-pdf
podman-compose pull

cd ../bookorbit
podman-compose pull

cd ../music-player
podman-compose pull

cd ../monitoring
podman-compose pull

cd ../homeassistant
podman-compose pull

cd ../authelia
podman-compose pull

cd ../cloudflared
podman-compose pull
```

> **Plugin pin not tracked by Dependabot:** the Cloudflare DNS plugin is pinned in
> `caddy/Dockerfile` (`caddy-dns/cloudflare@vX.Y.Z`). Dependabot bumps the Dockerfile base
> image and the compose image tag, but not this Go module pin — bump it manually when
> updating Caddy.

3. Restart

```bash
systemctl --user restart podman-compose@caddy
systemctl --user restart podman-compose@adguard-home
systemctl --user restart podman-compose@homepage
systemctl --user restart podman-compose@wanderer
systemctl --user restart podman-compose@jellyfin
systemctl --user restart podman-compose@stirling-pdf
systemctl --user restart podman-compose@bookorbit
systemctl --user restart podman-compose@music-player
systemctl --user restart podman-compose@monitoring
systemctl --user restart node-exporter
systemctl --user restart podman-compose@homeassistant
systemctl --user restart podman-compose@authelia
systemctl --user restart podman-compose@cloudflared
```

> **env_file changes need a recreation, not a restart:** the unit only
> `pod start`s the existing pod, and container env is baked in at creation —
> new/changed `.env.secret` / `.env` entries are invisible to a plain
> `systemctl restart`. Recreate from the service directory instead:
> `podman-compose up -d --force-recreate` (named volumes keep all data).
> Prove it with `podman inspect <container> --format "{{json .Config.Env}}"`.

> **Unit restarts can be a no-op (config changes ignored):** the
> `podman-compose@` unit's start path is `podman pod start pod_<project>` —
> a no-op on an already-running pod, so `systemctl --user restart` has been
> observed leaving containers running with the OLD config (diagnosed
> 2026-11-07: an authelia `configuration.yml` change stayed invisible for
> ~1h of restarts; `podman inspect <container> --format
> "{{.State.StartedAt}}"` proved the container never restarted). Reliable
> for config-only changes: `podman restart <container>` (verify
> `StartedAt` moved).

4. Verify

```bash
podman ps
podman logs --tail=50 <caddy-container>
podman logs --tail=50 <adguard-home-container>
podman logs --tail=50 <homepage-container>
podman logs --tail=50 <wanderer-web-container>
podman logs --tail=50 jellyfin_jellyfin_1
podman logs --tail=50 stirling-pdf_stirling-pdf_1
podman logs --tail=50 bookorbit_app_1
podman logs --tail=50 music-player_music-player_1
podman logs --tail=50 monitoring_victoriametrics_1
podman logs --tail=50 monitoring_vmalert_1
podman logs --tail=50 monitoring_grafana_1
podman logs --tail=50 monitoring_alertmanager_1
podman logs --tail=50 monitoring_blackbox-exporter_1
podman logs --tail=50 <homeassistant-container>
podman logs --tail=50 authelia_authelia_1
podman logs --tail=50 authelia_openldap_1
podman logs --tail=50 cloudflared_cloudflared_1
```

5. Cleanup
   Remove all unreferenced images

```bash
podman image prune -a
```

## OS (Debian) updates

The Debian layer under the pods, on both Debian hosts (homebase VM + fafnir).
Policy (user decision 2026-12-05): **security-only auto-apply, reboots
alert-only** — installed by `host/install-os-updates.sh` (VM) and
`host/pve/install-fafnir-os-updates.sh` (fafnir), see
[host-setup.md](host-setup.md) "Unattended security updates" /
"Proxmox host (fafnir) OS updates".

Three layers, each with exactly one owner:

| Layer | Owner | Notification |
| --- | --- | --- |
| Security updates | `unattended-upgrades` (nightly, Debian-Security origins only) | `AptSecurityPending` (>48h = auto-apply BROKEN, not pending) |
| Feature/point/PVE updates | **manual, monthly** (below) | `AptFeaturePending` / `AptPvePending` (14d) |
| Kernel reboot | **manual, human-scheduled** (no auto-reboot) | `AptRebootRequired` (24h warn) → `AptRebootRequiredStale` (14d critical) |

Metrics: `apt_*` series from the VM textfile exporter
(`monitoring/export-apt-stats.sh`, 6h) and the fafnir influx push
(`host/pve/fafnir-apt-stats.sh`); rules `monitoring/vmalert/rules/updates.yml`;
panels in the Grafana "OS Updates" row.

> **Locale coupling (2026-12-11):** both exporters parse `apt-cache policy`
> with English keywords (`Candidate:`, `Version table`) and force
> `export LC_ALL=C` at the top. `apt-cache policy` is locale-sensitive: on a
> non-English host (the VM is `de_DE`) it prints `Installationskandidat:` /
> `Versionstabelle:`, every package block fails to match, and
> `apt_updates_available` silently freezes at **0** — Grafana and
> `AptSecurityPending` go blind while updates pile up (observed: 15
> `stable-security` samba pkts pending, dashboard showed 0). Keep `LC_ALL=C`
> in BOTH scripts (the keep-in-sync contract); a host locale change is the
> regression vector. `apt list` is guarded inline for the same reason.

> **Trixie pitfall (2026-12-05):** the drop-in configures origins via
> `Unattended-Upgrade::Origins-Pattern`, never `Allowed-Origins`.
> unattended-upgrades 2.12 splits `Allowed-Origins` entries on `:` and fnmatches
> them against the SUITE (`archive=`); on trixie the security suite is
> `stable-security` while `${distro_codename}` expands to `trixie`
> (`lsb_release -c`), so the shipped legacy entry matches NOTHING — the nightly
> run silently applies zero security updates (the `AptSecurityPending` alert is
> the safety net). The `origin=...` syntax inside `Allowed-Origins` crashes the
> `:` parser. Probe without sudo: load `/usr/bin/unattended-upgrade` via
> `SourceFileLoader` and print `get_allowed_origins()` +
> `match_whitelist_string(pat, f)` per `apt_pkg.Cache().file_list` entry.

> **Deploy order (first rollout):** run BOTH host installers and enable BOTH
> exporters (VM: `host/install-os-updates.sh` + `apt-stats-export.timer`;
> fafnir: the scp+ssh installer) **before** merging/restarting the monitoring
> unit. `updates.yml` hot-loads on the monitoring restart, and
> `AptMetricsStale`/`AptPushStale` (`absent_over_time(...[24h]) for: 1h`)
> fire ~1h later while the exporters are still missing — expected during
> rollout, silence them until both hosts report.

### Disable / rollback

- **VM:** `sudo systemctl disable --now apt-daily.timer apt-daily-upgrade.timer`
  (Debian default is enabled — only disable if you want no periodic apt),
  remove `/etc/apt/apt.conf.d/50unattended-upgrades`
  `/etc/apt/apt.conf.d/20auto-upgrades`
  `/etc/needrestart/conf.d/90homebase-report-only.conf`,
  `apt-get remove -y unattended-upgrades needrestart`;
  `systemctl --user disable --now apt-stats-export.timer` +
  `rm ~/.local/share/node-exporter/textfile/apt.prom`.
- **fafnir:** `systemctl disable --now fafnir-apt-stats.timer` +
  `rm /etc/systemd/system/fafnir-apt-stats.{service,timer}
  /usr/local/bin/fafnir-apt-stats.sh`; repo: re-enable
  `pve-enterprise.sources` (`Enabled: yes`) / remove
  `pve-no-subscription.sources` (the installer's pre-swap originals are in
  `/root/homebase-repo-backup-*`); remove the two apt drop-ins + the
  needrestart conf as on the VM.
- **monitoring:** `rm monitoring/vmalert/rules/updates.yml` (hot-reload
  drops the group), revert the dashboard row, `git pull` on the server.

### Monthly manual layer

```bash
# VM (chef):
sudo apt update && apt list --upgradable
sudo apt upgrade -y          # feature/point updates; security is already applied
# fafnir (root) — PVE updates are a human call (pve-manager/pve-proxy restarts):
apt update && apt list --upgradable
pveupgrade                   # PVE 8.2+ wrapper: apt dist-upgrade + PVE
                             # pre/post-upgrade checks (repo config, cluster,
                             # boot loader, service restarts). PVE must be
                             # updated with dist-upgrade, NOT plain upgrade —
                             # upgrade holds back PVE meta-package dependency
                             # changes and can leave PVE half-upgraded.
                             # (PVE < 8.2: apt dist-upgrade -y manually.)
```

### Reboot (when `AptRebootRequired` fires)

Kernel compare: running `uname -r` vs newest installed kernel (incl.
`pve-kernel-*` on fafnir — PVE kernels only *Provide* `linux-image-*`).

```bash
# VM: the stack returns unattended (linger + user units + caddy-proxy gate):
sudo reboot
# verify after boot:
systemctl --user list-units 'podman-compose@*' --state=active
podman ps
# + blackbox probes green and the AptRebootRequired alert resolved in Telegram

# fafnir: ALL VMs go down — schedule it, drain first (VMs stop/start with the
# host if configured), then:
reboot
# verify: fafnir up (proxmox metrics return), homebase VM up (stack probes
# green), fafnir's AptRebootRequired resolved.
```

`needrestart` (report-only) lists userspace services needing a restart after
apt runs (journalctl / apt output); restart them with plain
`systemctl restart <unit>` — the podman stack is covered by the podman
runbook above, not by needrestart.

### Alert triage

| Alert | Meaning | Action |
| --- | --- | --- |
| `AptSecurityPending` | unattended-upgrades broken | `sudo unattended-upgrade --dry-run --debug`, `journalctl -u apt-daily-upgrade.service` |
| `AptCacheStale` | apt-daily.timer dead → counts are stale | `systemctl status apt-daily.timer` |
| `AptMetricsStale` / `AptPushStale` | VM exporter / fafnir push silent | `systemctl --user status apt-stats-export.timer` (VM) / `systemctl status fafnir-apt-stats.timer` + the :8428 gate (fafnir) |
| `DebianNewStableAvailable` | new stable codename (13→14 class) | plan the major upgrade, [host-setup.md](host-setup.md) |

`AptPushStale` gotcha (observed 2026-12-16): after a container restart changes
its IP (e.g. `podman-compose@monitoring`), Caddy's DNS cache can keep dialing
the OLD container IP for up to ~1h — proxied pushes 502 in that window and
self-heal after. If the gate is quiet again (`podman logs caddy | grep
'8428: connect'` stops growing), re-run `/usr/local/bin/fafnir-apt-stats.sh`
on fafnir instead of waiting for the next 6h timer tick. The push script now
retries transient 5xx itself (`--retry 3`).

## TLS Certificates

Caddy obtains and auto-renews Let's Encrypt wildcard certificates (`sseifried.link` +
`*.sseifried.link`) via the DNS-01 challenge through the Cloudflare API — no action is needed
for renewals (Caddy renews at ~1/3 of the certificate lifetime).

Check the current certificate:

```bash
openssl s_client -servername homepage.sseifried.link -connect 192.168.178.249:443 </dev/null \
  | openssl x509 -noout -issuer -dates -ext subjectAltName
```

Notes:

- Let's Encrypt allows **5 wildcard certificate issuances per week** per registered domain —
  avoid repeated forced renewals; use the staging CA (`ACME_CA` in `caddy/.env`) for testing.
- Renewals require the Cloudflare API token in `caddy/.env` (provision via
  `caddy/provision-caddy-secrets.sh`); if the token is rotated in Cloudflare, re-run the script
  and restart `podman-compose@caddy`.

## Troubleshooting

- **OIDC consent page appears at login despite `consent_mode: implicit`** —
  forced-consent conditions override the mode (Authelia FAQ): the client
  requests `offline_access` (a granted refresh token forces explicit consent —
  the `homepage` client has no refresh grant for exactly this reason), the
  client sent `prompt=consent`/`prompt=login` (check the `Authorization
  Request` log line for the `prompt` parameter; the Cloudflare Access IdP
  dashboard "Prompt" field must stay empty), or the request mints
  security-sensitive Authelia API tokens (unused here). `consent_mode: auto`
  is NOT auto-approve — it is the default and resolves to `explicit` (asks on
  every authorization).
- **No Telegram alerts ever arrive; alertmanager logs `telegram: Not Found (404)`
  on every notify** — the bot token is not reaching the Telegram URL. Alertmanager
  does **not** expand `$(VAR)` in config string/secret fields (probed v0.35.0
  2026-11-18: the only `os.ExpandEnv` in the source is for CLI paths; upstream
  issue #2917 "Handle env var in config" is open), so a `bot_token:
  "$(TELEGRAM_BOT_TOKEN)"` is sent **literally** and the request path becomes
  `/bot$(TELEGRAM_BOT_TOKEN)/sendMessage` → 404. Fix: `bot_token_file:
  /etc/alertmanager/bot_token` (the token is a gitignored 0600 file rendered by
  `provision-monitoring-secrets.sh`; `getBotToken()` TrimSpaces it). Probe the
  token independently of Alertmanager: `podman exec monitoring_alertmanager_1
  sh -c 'wget -q -O - "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/getMe"'`
  (a valid token returns `ok:true`; a 404 there means the token/path is bad).
  Same 404 string is reported upstream (kube-prometheus discussion #2735 — there
  the cause was a base64-encoded token; the mechanism is identical: a malformed
  `/bot<token>/…` path). Separately, alertmanager pins `Config.User=nobody`, so
  the chef-owned `data/alertmanager/` is unwritable under rootless →
  `open /alertmanager/nflog…: permission denied` (silences + nflog fail); the
  compose sets `user: "0:0"` (container root = host chef) to fix it.
- **Caddy exits immediately after restart** — config error. Validate before deploying:
  `podman run --rm --env-file .env homebase-caddy:2.11.7 caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile`.
  Note: `redir` does not support negated named matchers (`@!name`/`!@name`); use an explicit
  `not` matcher.
- **New `*.sseifried.link` site: cert never issues, log loops `timed out
  waiting for record to fully propagate` (last error: `<nil>`)** — with no
  `resolvers` configured, certmagic's propagation check queries the zone's
  authoritative NS directly; Cloudflare NS hostnames rotate over many
  anycast IPs and a degraded PoP (port 53 timeout/REFUSED from this
  network) makes every check time out. The fix is in the Caddyfile `(tls)`
  snippet: `resolvers 1.1.1.1` (recursive check; plugin README). Verify
  the TXT publishes fine: `dig +norecurse TXT
  _acme-challenge.<host>.sseifried.link @<zone-NS-IP>`. Secondary effect:
  each failed attempt's cleanup deletes the TXT, seeding a **1800s NXDOMAIN
  negative cache** (SOA minimum TTL) at recursive resolvers, so attempts
  keep failing after the primary cause is fixed — break the loop by
  stopping the unit until the TTL expires, or plant a short-TTL keeper TXT
  (`_acme-challenge.<host>`, any content, TTL 60) so the name never goes
  NXDOMAIN; delete the keeper once the cert issues.
- **502s / `connection refused` from containers to host services after network changes**
  (`podman system migrate`, network recreation) — netavark rules/subnets go stale
  (the `caddy-proxy` subnet changed from 10.88.0.0/16 to 10.89.0.0/24 once). Try
  `podman network reload --all`; a host reboot is the clean fallback.
  `caddy/ensure_proxy_network.sh` now creates the network with a pinned
  `--subnet 10.89.0.0/24`, so a recreated network keeps the CIDR that
  `trusted_proxies` expects (an existing network is left untouched — check it
  with `podman network inspect caddy-proxy`).
- **`podman restart <container>` leaves the container DOWN (observed 2026-11-14,
  caddy + cloudflared)** — while `podman-compose@<project>` is **active**, its
  main process is `podman-compose up`; stopping the container makes that process
  exit, systemd runs ExecStop → `podman pod stop`, and the container stays
  stopped (`Exited (0/143)`). Config-only deploys must use
  `systemctl --user restart podman-compose@<project>`; `podman restart` is only
  safe when the unit is already `inactive` (podman-compose exited, container
  persists via `restart: unless-stopped` — authelia's steady state). Check with
   `systemctl --user is-active podman-compose@<project>` before restarting.
 - **Spurious `SystemdUnitFailed` page naming a 64-hex `.service` (e.g.
   `f59e541d…-101839baf74e2705.service`) — `podman healthcheck run <id>` exits
   125 `no such container`** — podman-compose 1.3.0 runs each container's
   healthcheck as a transient systemd user unit pair
   `<64-hex-container-id>-<hash>.{service,timer}` (Description
   `[systemd-run] /usr/bin/podman healthcheck run <id>`). When the container is
   **removed** (a recreate: `podman-compose up -d`, a unit restart, recreate
   churn during an image migration) podman does not reliably stop that timer; it
   keeps firing every <interval> against the dead ID, exits 125, systemd marks
   the `.service` `failed`, and the `SystemdUnitFailed` rule
   (`monitoring/vmalert/rules/system.yml`, `for: 5m`) pages. The named unit is
   **not a real service** — the app is healthy; only the leaked timer is failing.
   Confirm: `systemctl --user cat <unit>` shows the `podman healthcheck run`
   ExecStart, and `podman ps -a` has no such container. Manual clear:
   `systemctl --user stop <unit>.timer <unit>.service && systemctl --user
   reset-failed <unit>.service`. Durable fix:
   `systemd/user/prune-orphaned-healthchecks.{service,timer}` +
   `monitoring/prune-orphaned-healthchecks.sh` (every 2m, inside the 5m `for`
   window) stop + reset-failed any healthcheck unit whose container is gone.
   Observed 2026-11-29 after the authelia openldap 1.5→2.6 recreate churn.
 - **After a host reboot: walled apps (AdGuard UI) 502, HA 502 (Caddy→HA
  reachability, not the wall — HA is a native OIDC client, not walled),
  AdGuard widget down, containers get `connection refused` to host ports
  `:8095/:8123/:9090`** —
  firewalld reloads its permanent config at boot and loses the runtime trust
  netavark had registered for the `caddy-proxy` bridge; existing networks are
  not re-registered. The durable fix is architectural: bridge containers reach
  host services via `host.containers.internal` (pasta `--map-guest-addr` →
   host loopback, firewalld-trusted), not the LAN IP — see
   [services.md](services.md) "Split DNS" note. Verify from a bridge container:
   `podman exec caddy curl -s -o /dev/null -w '%{http_code}' http://host.containers.internal:8095`.
 - **`host.containers.internal` flaky after reboots — works after `podman restart`,
   breaks after container recreates; Caddy logs `lookup host.containers.internal:
   i/o timeout`** — podman does NOT inject the name into `/etc/hosts` for containers
   on user-defined networks (aardvark answers `NXDOMAIN` for
   `host.containers.internal.dns.podman`), so the query leaks to upstream DNS where
   the Fritzbox wildcard-answers with our public IPv6 — reachable only while that
   answer is current (prefix changes at reboot). `caddy/compose.yaml` pins
   `extra_hosts: host.containers.internal:169.254.1.2` (pasta `--map-guest-addr`).
   If the relay itself is dead (every container gets `Network unreachable`/timeout
   on `169.254.1.2:<port>` while pasta runs): stop all compose stacks — pasta exits
   with the last container — then start them in dependency order (AdGuard, Authelia,
   rest, Caddy last); the rootless netns is recreated fresh. Root cause: linger
   starts the user manager before the host has an IP/default route, so pasta
   (`--config-net`) copies a route-less config. Durable fix: the
   `podman-network-online` gate unit + `podman-compose@` drop-in in `systemd/`
   (install via `./systemd/install-user-units.sh`, see
   [services.md](services.md) "Boot ordering gate") order every compose unit
   behind a usable default route. If it recurs after the gate is installed,
   check `systemctl --user status podman-network-online`.
- **All rootless containers fail with `newgidmap: write to gid_map failed`** — duplicate
  ranges in `/etc/subgid` (e.g. from appending a range that already existed). Keep exactly
  one `chef:<range>` line matching `/etc/subuid`, then `podman system migrate`.
- **HA login fails / 401 through the proxy after network recreation** —
  `trusted_proxies` (UI-managed in `.storage/http`, NOT in
  `configuration.yaml`) is stale. HA is host-networked and Caddy reaches it
  via `host.containers.internal` (pasta relay), so the value must be
  `127.0.0.1` + `::1` — a `caddy-proxy` CIDR or LAN-IP entry is the bug.
  Fix under Settings → System → Network (see [services.md](services.md),
  "Reverse proxy (trusted_proxies)").
- **AdGuard dashboard** — use `https://adguard.sseifried.link`; plain HTTP on :80
  redirects to the Homepage HTTPS UI by design (Caddyfile `:80` block).
- **Walled apps (AdGuard UI, VictoriaMetrics UI, Alertmanager UI, Wanderer
  and dash. via the tunnel) return
  502** — the authelia stack is
  down. Check `systemctl --user status podman-compose@authelia` and
  `podman logs --tail=50 authelia_authelia_1`; restart the unit. Cockpit,
  Homepage, VPN and SSH are unaffected (not walled). Grafana keeps
  serving (native OIDC client, not walled) — only its login redirect to
  Authelia fails; the password form is disabled (OIDC-only, 2026-11-19), so
  break-glass = flip `GF_AUTH_DISABLE_LOGIN_FORM` to `"false"` +
   `podman-compose up -d --force-recreate grafana` in `monitoring/`, log in with
   the Bitwarden `grafana-admin-password`; last resort `podman exec
   monitoring_grafana_1 grafana cli admin reset-admin-password <new>`.
  Home Assistant keeps
  serving (native OIDC client, not walled) — only its login redirect to
  Authelia fails; existing HA sessions keep working, break-glass = the
  passwordless `trusted_networks` user picker at direct
  `http://127.0.0.1:8123` from the host (the local password form is removed;
  the domain path from the host does NOT auto-login — Caddy's XFF carries the
  host's LAN IP).
  Jellyfin is a native OIDC client (SSO-Auth plugin), not walled — it keeps
  serving; only its SSO login redirect to Authelia fails. The local form is
   dead-ended (OIDC-only, 2026-11-19): break-glass = unit stopped, SQL
   `UPDATE Users SET AuthenticationProviderId='Jellyfin.Server.Implementations.Users.DefaultAuthenticationProvider',
   EnableLocalPassword=1 WHERE UserName='sseifried'` on
   `jellyfin/data/data/jellyfin.db` — the local form returns and
   authenticates with the Bitwarden `jellyfin-admin-password` (12.x removed
   `--reset-password`; `--mode SeedSystem` is a migration runner, not a
   reset — verified 2026-11-19).
   Wanderer's LAN path (native OIDC) keeps serving,
   only its login redirect fails.
  Break-glass is SSH (see [services.md](services.md), "Authelia (SSO) →
  Break-glass").
- **New `.env.secret` entries have no effect after a unit restart** — the
  `podman-compose@` unit only `pod start`s the existing pod; env is baked in
  at container creation. `podman inspect <container> --format
  "{{json .Config.Env}}"` shows the stale set; fix with
  `podman-compose up -d --force-recreate` (see "Update the stack" note).
- **forward_auth wall loops / auth requests rejected after network recreation**
  — the `caddy-proxy` subnet drifted and `trusted_proxies 10.89.0.0/24` in the
  Caddyfile `(authelia-fa)` snippet is stale. Check `podman network inspect
  caddy-proxy`, update the CIDR in the snippet, validate, restart
  `podman-compose@caddy`. (Authelia 4.38+ has no `server.trusted_proxies` —
  proxy trust lives only in Caddy.) `ensure_proxy_network.sh` pins the subnet
   at creation, so a recreated network should not drift.
- **HA login loops between `homeassistant.sseifried.link` and
  `authelia.sseifried.link`** — the OIDC round trip fails: the component
  cannot reach its `discovery_url`
  (`https://authelia.sseifried.link/.well-known/openid-configuration`) from
  HA. HA is host-networked: AdGuard split DNS must resolve the domain and
  Caddy must be up (TLS via Caddy, no private CA). Probe from the host:
  `curl -s https://authelia.sseifried.link/.well-known/openid-configuration`.
  Also check the `homeassistant` OIDC client's `redirect_uris` in
  `authelia/config/configuration.yml` matches
  `https://homeassistant.sseifried.link/auth/oidc/callback` exactly
  (see [services.md](services.md), "HA SSO (hass-oidc-auth)").
- **HA login page stops offering the Authelia button / breaks after an HA
  core update** — the vendored `hass-oidc-auth` pin (v1.2.1,
  `homeassistant/config/custom_components/auth_oidc/`) is incompatible with
  the new core (it injects frontend assets). Check upstream releases/issues,
  bump the vendored zip per the upgrade procedure in
  [services.md](services.md), "HA SSO (hass-oidc-auth)". Fallback meanwhile:
  the passwordless `trusted_networks` user picker at direct
  `http://127.0.0.1:8123` from the host (the local password form is removed —
  OIDC-only, 2026-11-19).
- **Roborock integration reports cloud fallback / device goes unavailable randomly** —
  the local handshake (HA → vacuum TCP `58867` + UDP `58866`) is broken. Check in the
  integration docs' order: (1) the AdGuard Home `roborock-vacuum-a51` exemption — the query log
  must show the client; if the vacuum never appears there, its DNS is the Fritzbox, not
  AdGuard (services.md "Split DNS"), so filtering is not the cause; (2) the Fritzbox
  static IP (a DHCP lease renewal moves the vacuum off the pinned IP); (3) Wi-Fi
  quality. The vacuum blocks its local API without internet (outbound MQTT `8883`) —
  cloud fallback during WAN outages is expected, not a bug.
- **HA repair issue about Roborock cloud rate limiting** — the cloud API is polled too
  much: frequent integration reloads (auto-reload-on-unavailable automations) and
  frequent `roborock.get_vacuum_current_position`/map fetches. Remove the reload
  automation; the built-in limiter self-heals once polling settles. Ignoring it risks
  an IP ban by Roborock.
- **Roborock config flow: "invalid or no user agreement"** — the Roborock servers
  require an accepted user agreement: Roborock app → Profile → About Us → User
  Agreement & Privacy Policy → **Revoke authorization** → log back in and accept →
  reload the integration.
- **Portal login: 49 Invalid Credentials for every user** — the directory's
  `userPassword` hashes were rendered with the openldap image's
  `slappasswd`, whose `{SSHA}` payload slapd 2.4.57 rejected on simple bind
  (`slappasswd -v` accepts its own hashes, so offline verification passes —
  the trap). `render-ldif.sh` hashes with `python3` hashlib SSHA; fix a live
  directory with `ldapmodify replace: userPassword` (via `-Y EXTERNAL
  -H ldapi:///`) using a freshly rendered hash. The `cn=admin` entry was
  unaffected (osixia 1.x rewrote it with slapd's internal pw module at
  startup). See [services.md](services.md), "4.39 schema notes".
- **authelia crash-loops at first start** — podman-compose **ignores**
  `depends_on: condition: service_healthy` (start ordering only), so authelia
  starts while slapd is still bootstrapping, fails its LDAP connection and
  exits; `restart: unless-stopped` self-heals it within ~30s. If it keeps
  looping, check slapd: the openldap healthcheck must not pass `-b` to
  `ldapwhoami` (it accepts no base DN — such a check fails forever and marks
  slapd unhealthy). Check `podman inspect authelia_openldap_1 --format
  '{{json .State.Health}}'` and `podman logs authelia_openldap_1`.
- **Config change has no effect after `systemctl --user restart
  podman-compose@<project>`** — the unit's start path is `podman pod start
  pod_<project>`, a no-op on a running pod; the container keeps running
  with the old config (authelia kept rejecting a fixed OIDC client setting
  for ~1h this way, 2026-11-07). Check `podman inspect <container>
  --format "{{.State.StartedAt}}"` — if it predates your restart, the
  container never restarted. Fix: `podman restart <container>` (config
  changes) or `podman-compose up -d --force-recreate` (env changes).
- **Unit `active` but a container is `Exited`** — podman-compose does NOT
  enforce the containers' `restart:` policy and the unit's main process does
  not watch container exits (the pod silently goes `Degraded`). Observed
  2026-12-16: victoriametrics panicked on ENOSPC (root disk full 2026-12-13)
  and sat dead 2.5 days — unit `active`, pod `Degraded`, and nothing paged
  because the whole alert chain (vmalert/alertmanager/blackbox) runs through
  VM itself. `podman-container-watchdog.timer` (every 5m) restarts
  crashed containers in Running/Degraded pods (non-zero exit; 137 only with
  the OOMKilled flag); deliberate stops (pod stopped — the break-glass
  pattern — or exit 0/130/143, or a non-OOM 137 stop escalation) are left
  alone (see `monitoring/podman-container-watchdog.sh`). Check: `podman ps -a`,
  `systemctl --user status podman-container-watchdog.timer`,
  `journalctl --user -u podman-container-watchdog.service`.
- **Tunnel down / dashboard shows `connector has never connected`** —
  `podman logs --tail=50 cloudflared_cloudflared_1`: `credentials.json`
  missing/unreadable (re-run `cloudflared/provision-cloudflared-secrets.sh`
  — the file must be 0600 **and** chowned to container uid 65532 via
  `podman unshare chown`, see [services.md](services.md) "Cloudflare
  Tunnel"); cert.pem is NOT needed on the server. Also check the unit is
  active and the dashboard connector status.
- **Redirect loop at the Cloudflare edge** (too many redirects on a
  published hostname) — the tunnel ingress must target the right Caddy
  HTTPS listener (`https://caddy:443`, or the `:8443` wall listener for
  wanderer./dash.) with a per-host `originServerName`
  (`cloudflared/config.yml`); an
  `http://` ingress hits Caddy's `:80` redirect block and loops.
- **Access 403 after a successful Authelia login** — check the app's policy
  (Accept + Login with the Authelia OIDC IdP + email-domain condition
  `@sseifried.link`) and that the IdP's client secret matches the RAW
  `authelia-oidc-cloudflare-secret`; the email-domain condition must cover
  the Authelia `email` claim (the LDAP `mail` attribute in
  `authelia/config/bootstrap.ldif`).
- **Access federation login "User email was not returned"** — Access reads
  claims from the ID token only (CF "Claims Hydration" bug, see
  [services.md](services.md) "Federation notes"): the `cloudflare-access`
  client must keep `claims_policy: 'cloudflare-access'` (email in the ID
  token). A mangled client secret shows as "client secret did not match" at
  the token endpoint instead — CF form-mangles `+`/`/` in base64 secrets,
  use hex (`openssl rand -hex 24`).
- **431 Request Header Fields Too Large after a successful Access login** —
  Authelia's `server.buffers.read` (default 4096) caps the header block of
  Caddy's forward-auth subrequest: browser Cookie (`CF_Authorization` ~1 KiB
  after Access login) + `Cf-Access-Jwt-Assertion` (~1 KiB) + `X-Forwarded-*`
  ≈ 4.3 KiB > 4 KiB → Authelia 431s, Caddy relays (the 35-byte text/plain
  body is Authelia's; Node's raw 431 has no body). Fix:
  `server.buffers.read: 16384` in `authelia/config/configuration.yml`
  (PR #63). Diagnose with Caddy: global `servers { log_credentials }` +
  site `log` shows the real Cookie size; `upstream roundtrip` DEBUG shows
  the subrequest headers.
- **`http://<published-hostname>` → 400 Bad Request** — the request reaches
  the origin through the tunnel with `X-Forwarded-Proto: http` and the wall
  refuses it (Authelia: "Target URL ... has an insecure scheme 'http'",
  fail-closed). Enable Cloudflare **Always Use HTTPS** (SSL/TLS → Edge
  Certificates) so http 301s at the edge.
- **Authelia ip-mode ban hits all remote users at once** (one failed login
  bans everyone through the tunnel) — Caddy's global
  `servers { trusted_proxies static 10.89.0.0/24 }` is missing/stale, so
  `forward_auth` passes the shared tunnel source IP and every remote client
  shares one `remote_ip`. Check the Caddyfile global block and the
  `caddy-proxy` subnet (`podman network inspect caddy-proxy`), validate,
  restart `podman-compose@caddy`.
- **NAS media mounts (CIFS automount, Jellyfin)** — design + host setup:
  [host-setup.md](host-setup.md) "NAS media mounts (CIFS automount)" and
  [services.md](services.md) "Jellyfin → Media volume (CIFS automount)".
  - **`truenas.local` does not resolve** — first check
    `sudo firewall-cmd --list-services`: it must include `mdns` (the `public`
    zone drops mDNS multicast UDP 5353 by default → resolution fails
    silently, no answer). Note `firewall-cmd` queries need sudo — non-root
    returns empty output, which masks the firewall. Then: `avahi-daemon`
    active, `/etc/nsswitch.conf` hosts line
    `files mdns_minimal [NOTFOUND=return] dns`. Fallback: swap the fstab
    sources to `truenas.fritz.box` (resolves today, IPv6-only).
  - **NAS offline**: first access fails after 30 s (mount-timeout) → EIO on
    access; Jellyfin scans log errors; boot, units and all other services
    are unaffected (`nofail` + automount). Next access retries.
  - **NAS power cycle**: with the NAS off, accesses on the container's
    persistent mount return EIO after ~60 s (the kernel CIFS client
    declares the session dead at the `echo_interval` default of 60 s —
    the fstab uses the CIFS default hard mount, no `soft` option). NAS
    back **with the same IP**: the kernel CIFS client reconnects the
    session transparently
    (cached credentials, SMB2 tree reconnect) — media accessible again, no
    action. NAS back **with a different IP** (the mount pins `addr=`; the
    current address is a Fritzbox ULA `fd00::/8` that can rotate on router
    reboot): the container's persistent copy is stuck on the old address →
    `systemctl --user restart podman-compose@jellyfin` (container restart
    drops it; next access remounts fresh via mDNS). Host-side copies
    always self-recover (automount re-triggers).
  - **Manual remount** (after NAS changes): `sudo systemctl stop
    srv-media-{filme,serien}.automount && sudo umount
    /srv/media/{filme,serien} && sudo systemctl start
    srv-media-{filme,serien}.automount`.
  - **Credential rotation**: re-run `jellyfin/provision-nas-credentials.sh`
    (over `ssh -t` — sudo needs a tty), then the stop/umount/start sequence
    above (active mounts keep the old credentials).
  - **Idle-timeout tuning**: `x-systemd.idle-timeout=60` in the fstab
    options; after editing: `sudo systemctl daemon-reload && sudo systemctl
    restart srv-media-{filme,serien}.automount`.
   - **Periodic scans wake the NAS disks**: every scheduled Jellyfin library
    scan performs disk I/O on the NAS (the container mount is persistent,
    see above), spinning the disks up on the scan schedule. Pick the
    interval deliberately (e.g. daily); do not claim "NAS fully idle"
    while Jellyfin and scans are running.
  - **Container mount never unmounts on idle (by design on kernel 6.12)**
    — the CIFS `upcall_target=app` mount lands in the container's
    namespace and persists for the container's lifetime: the autofs
    expire's shrink path and a plain host `umount` are namespace-local
    (host copy only), and `nsenter` umount is refused on the
    autofs-managed dentry (all verified 2026-11-09). The NAS's SMB
    session therefore stays alive while Jellyfin runs — the NAS cannot
    fully power off with the jellyfin unit up; **disk** spin-down works
    via TrueNAS idle settings (idle session = no disk I/O). Full NAS
    idle: `systemctl --user stop podman-compose@jellyfin`. Diagnose the
    split view: `podman exec jellyfin_jellyfin_1 grep -c cifs
     /proc/mounts` (container copies) vs `mount | grep -c cifs` (host
     copies); a container count > 0 with host 0 is the normal persistent
     state, not a fault.
 - **Cache disk (/srv/cache)** — design + provisioning:
   [host-setup.md](host-setup.md) "Cache disk (/srv/cache)".
    - **Units refuse to start** (`podman-compose@jellyfin` gated
      by `RequiresMountsFor=/srv/cache`): the cache disk is not mounted —
      `findmnt /srv/cache`. This is the gate working as designed (podman
      auto-creates missing bind sources → without the gate the cache
      would silently land on the root FS). Fix the mount (fstab by-id
      line, `sudo mount /srv/cache`), units self-recover on next start.
   - **Disk full**: the generic disk-filling rule
     (`monitoring/vmalert/rules/resources.yml`) fires on `/srv/cache`
     (ext4, no mountpoint filter). Contents are rebuildable by definition:
     `systemctl --user stop podman-compose@<svc>` → `rm -rf
      /srv/cache/<svc>/*` → start. Jellyfin transcodes are transient.
   - **Disk failure**: replace, reprovision (host-setup.md), recreate the
     per-service subdirs + ownership, restart the units. Boot and all other
     services are unaffected (`nofail`).
  - **Multi-artist album split into one album per track** (e.g. a
    soundtrack OST shows every song as its own album) — the files carry the
    same `ALBUM` but a per-track `ARTIST` and **no `ALBUMARTIST` (TPE2)**;
    players that group by ALBUM+ALBUMARTIST fall back to the track artist.
    Fix = write `ALBUMARTIST` into the files:
    `music/tools/fix-album-artist.sh "Music/<folder>" ["Various Artists"]`
    from the workstation — downloads the folder via the
    server's rclone, tags losslessly (ffmpeg `-c copy`, cover art preserved),
    uploads back (`rclone copy`, never deletes). The Nextcloud Music app
    re-indexes the changed files on its background scan (modtime changed).
    The PC's Nextcloud sync client picks the
    changed files up automatically (the share is primary, the PC is the
    replica).
 - **Network-device integrations break on device updates** (Fritzbox, TrueNAS,
   BMC — design: [services.md](services.md) "Monitoring → Network devices"):
  - **Fritzbox UPnP metrics go stale** (`FritzboxStatsStale`, homepage widget
    blank): a firmware update resets the Home Network → Network → Network
    Settings → Access Settings toggles — re-enable "Allow access for
    applications" + "Transmit status information over UPnP". No credentials
    are involved (unauthenticated UPnP), so there is nothing to rotate.
  - **TrueNAS graphite stream stale** (`TrueNASGraphiteStale`): the Graphite
    export setting (System → Advanced) is a UI toggle — a major upgrade can
    disable it, and it has no auth, so keep it LAN-only. Check
    `podman logs monitoring_graphite-exporter_1` (carbon receiving?), the
    TrueNAS UI setting, and the firewalld rich rule (source-restricted to
    `192.168.178.58`, port 2003 tcp+udp — commands in
    [services.md](services.md) "Monitoring → Network devices"; a firewalld
    upgrade/reinstall drops permanent rules? `--list-rich-rules` needs sudo).
    The homepage TrueNAS card no longer uses the API key (the native
    `truenas` widget was removed — it rendered a raw error when the NAS is
    off; the card now reads VictoriaMetrics, no key). A TrueNAS upgrade
    revoking the key therefore no longer breaks the dashboard; it only
    affects the JSON-RPC textfile exporter (see the next bullet).
  - **TrueNAS JSON-RPC scrape stale** (`TrueNASStatsStale`, pool/disk alerts
    stop firing): a TrueNAS upgrade can revoke API keys. Create a new READONLY
    key, update Bitwarden `truenas-api-key`, re-run
    `monitoring/provision-monitoring-secrets.sh` (renders
    `vm/secrets/truenas-api-key`, read by `export-truenas-stats.sh` at each
    run — no restart). The homepage card is unaffected (it reads
    VictoriaMetrics, no key). The exporter speaks the supported JSON-RPC 2.0
    over WebSocket API (migrated 2026-11-21 off the deprecated REST API, which
    TrueNAS **removes in 26.04** — a 26.04 upgrade breaks any REST client,
    including an old copy of this script). JSON-RPC is WebSocket-only on
    25.10.8 (HTTP POST `/api/current` → 405, probed 2026-11-21), so a
    "connection refused/timeout" here is the WS handshake, not an HTTP call.
  - **BMC scrape fails** (`BmcUnreachable`): a BMC firmware update can reset
    users and disable IPMI-over-LAN. Recreate the "monitoring" user
    (Administrator privilege), enable IPMI-over-LAN, update Bitwarden
    `bmc-ipmi`, re-run the provision script (renders `ipmi/ipmi.yml`), then
    `podman-compose up -d --force-recreate` in `monitoring/` (the container
    reads the file at start).
  - **TrueNAS metric renames** (dashboard panels empty): the collectd plugin
    names in the graphite path (`scale_truenas_..._value`, lite mapping) can
    change across major upgrades — list what arrives (`podman exec caddy curl
    -s http://graphite-exporter:9102/metrics | grep '^scale_truenas_'` — VM
    is distroless, caddy has curl) and adjust
    `grafana/dashboards/network.json`; the textfile names
     (`truenas_pool_status`, `truenas_disk_temperature_celsius`) are ours —
     adjust `export-truenas-stats.sh` if the JSON-RPC methods move.
  - **TrueNAS chassis power-state changes break offline discrimination**
    (`homebase:truenas_state`, homepage OFFLINE display, the suppression +
    `TrueNASDown` alert): the rule keys off
    `ipmi_chassis_power_state` (plain gauge, 1=on/0=off, no labels — verified
    2026-11-18). A BMC firmware update can change that gauge's semantics;
    probe it (`podman exec monitoring_ipmi-exporter_1 wget -q -O -
    "http://localhost:9290/ipmi?target=192.168.178.190&module=autoconf" |
    grep ipmi_chassis_power_state`) and adjust the `== bool 1` leg in
    `monitoring/vm/rules.yaml` if it changes. Boot caveat: powering the NAS
    back on flips the chassis to on while the OS boots → state -1 for the
    boot duration, so `TrueNASDown` (`for: 5m`) fires on boots longer than 5m.
  - **Proxmox VE + AMT cards deployed (2026-12-01)** — the 2026-11-15
    "PVE API firewalled from the LAN, integration dropped" record was wrong:
    fafnir is `.200` (not `.68`) and `:8006` answers from the LAN. Homepage
    Infrastructure group; token = Bitwarden `homepage-pve-token`; TLS via
    `NODE_TLS_REJECT_UNAUTHORIZED=0` (user decision). Troubleshooting:
    widget TLS error → the compose env flag was removed; widget 401 →
    PVEAuditor **API-token** permission missing (privilege separation) or
    token revoked in the PVE UI; widget shows a raw error → API down
    (the customapi "PVE API" line is the clean signal). **blackbox-exporter
    cannot reach `.200` at all** (persistent TCP refusal, probed 2026-12-01)
    — do NOT add `.200` targets to `blackbox_tcp` (permanently red
    `EndpointDown`); card widgets fetch homepage-side instead. AMT (:16992
    web UI) is workstation-reachable only; AMT stops answering after an ME
    firmware update → re-check MEbx, credentials Bitwarden `amt-admin`.

## Power Outage Recovery

Recovery is automatic when Proxmox VM autostart is enabled: set `onboot: 1` on the VM
(`qm set <VMID> --onboot 1`). Once the host is back, linger (see
[host-setup.md](host-setup.md)) starts all twelve compose user units —
`podman-compose@caddy`, `podman-compose@adguard-home`, `podman-compose@homepage`,
`podman-compose@wanderer`, `podman-compose@jellyfin`,
`podman-compose@stirling-pdf`, `podman-compose@bookorbit`,
`podman-compose@music-player`, `podman-compose@monitoring`,
`podman-compose@homeassistant`,
`podman-compose@authelia` and
`podman-compose@cloudflared` — plus the `node-exporter` user unit and the
`podman-stats-export.timer` + `fritzbox-stats-export.timer` (enabled via
`systemctl --user enable node-exporter podman-stats-export.timer fritzbox-stats-export.timer`)
— no manual action is needed.

## Appstore as Inspiration

- [CasaOS AppStore](https://github.com/IceWhaleTech/CasaOS-AppStore/tree/main/Apps)
