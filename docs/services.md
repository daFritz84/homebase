# Services

Each service runs from its own `compose.yaml` via `podman-compose` and is managed as a user
systemd unit. Prerequisites (Podman, firewalld, unprivileged ports, linger) are covered in
[host-setup.md](host-setup.md).

- [Autostart: podman-compose systemd units (shared pattern)](#autostart-podman-compose-systemd-units-shared-pattern)
- [Development workflow](#development-workflow)
- [Caddy](#caddy)
- [Cockpit](#cockpit)
- [AdGuard Home (DNS-Server)](#adguard-home-dns-server)
- [Homepage (Dashboard)](#homepage-dashboard)
- [Wanderer (Trail Database)](#wanderer-trail-database)
- [Music (Nextcloud Music on Storage Share)](#music-nextcloud-music-on-storage-share)
- [Music Player (subsonic-player web client)](#music-player-subsonic-player-web-client)
- [Jellyfin (Media Server)](#jellyfin-media-server)
- [Stirling PDF (PDF Editor)](#stirling-pdf-pdf-editor)
- [BookOrbit (Reading Space)](#bookorbit-reading-space)
- [Monitoring (VictoriaMetrics + Grafana + Alertmanager)](#monitoring-victoriametrics--grafana--alertmanager)
- [RustDesk (Remote Support)](#rustdesk-remote-support)
- [Home Assistant (Home Automation)](#home-assistant-home-automation)
- [Authelia (SSO)](#authelia-sso)
- [Cloudflare Tunnel (cloudflared)](#cloudflare-tunnel-cloudflared)

For the stack update procedure and backups see [operations.md](operations.md).

## Autostart: podman-compose systemd units (shared pattern)

Install the system-wide systemd unit template for `podman-compose` files **once**:

```bash
sudo podman-compose systemd -a create-unit
```

Then, in the directory containing the project's `compose.yaml`, run:

```bash
podman-compose systemd
```

This creates a `podman-compose@<project>` unit that can be controlled **without `sudo`**:

```bash
systemctl --user enable --now 'podman-compose@<project>'
systemctl --user status 'podman-compose@<project>'
journalctl --user -xeu 'podman-compose@<project>'
```

For the unit to work outside a login session, linger must be enabled once
(see [Enable linger](host-setup.md#enable-linger)):

```bash
sudo loginctl enable-linger 'chef'
```

### Boot ordering gate (required)

Linger starts the user manager at boot **before the host network is up**. The first
container then creates the rootless netns and pasta copies an address-less, route-less
host config, so `host.containers.internal` (`169.254.1.2`) and all outbound traffic
from bridge containers are dead until the stacks are recreated (see
[operations.md](operations.md) "pasta relay dead after reboot").

The repo tracks a user-scope oneshot gate (`systemd/user/podman-network-online.service`,
waits for a usable default route) plus a drop-in that orders every
`podman-compose@<project>` instance behind it
(`systemd/user/podman-compose@.service.d/network-online.conf`). Install once, as the
service user, from the repo root:

```bash
./systemd/install-user-units.sh
```

Verify:

```bash
systemctl --user is-enabled podman-network-online
systemctl --user show podman-compose@caddy -p After | tr ' ' '\n' | grep podman-network-online
```

Inspect the resulting pod with podman:

```bash
podman pod ps
podman pod stats 'pod_<project>'
podman pod logs --tail=10 -f 'pod_<project>'
```

The remainder of this document only lists the service-specific steps; autostart always follows
this pattern with the project name given in each section.

## Development workflow

All runtime management is systemd user units; development happens on the workstation in a local
clone, on a branch, tested with podman-compose directly:

1. **Branch & edit** on the workstation: `git checkout -b <topic>`.
2. **Validate before pushing** — the same checks CI runs:
   - Test a service locally: `podman-compose up -d` / `podman-compose down` in the
     service directory (requires the `caddy-proxy` network and the service's `.env` files)
   - Caddyfile: `podman run --rm --env-file .env homebase-caddy:2.11.7 caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile`
3. **Commit & push** — the server deploy key is read-only; commits always
   originate from the workstation (see [host-setup.md](host-setup.md#git-deployment)).
4. **Deploy on the server**: `git pull --rebase --autostash`, then restart the
   service's containers (`podman restart <container>` — a unit restart can be a
   no-op on a running pod, see [operations.md](operations.md)) — for every project.
5. **AdGuard drift**: UI changes on the server rewrite `AdGuardHome.yaml` —
   sync the server file back to the workstation, review, commit, push
   (see [operations.md](operations.md)).

## Caddy

Reverse proxy + TLS. Compose file: `caddy/compose.yaml`. Unit: `podman-compose@caddy`.

TLS uses Let's Encrypt wildcard certificates (`sseifried.link` + `*.sseifried.link`) issued via the
**DNS-01 ACME challenge** with the official Cloudflare DNS plugin. No inbound port-forwarding is
needed: Caddy proves domain control by publishing `_acme-challenge` TXT records through the
Cloudflare API. LAN clients reach the services through AdGuard Home split DNS
(see [AdGuard Home](#adguard-home-dns-server)). The image is a **local build** from
`caddy/Dockerfile` (official `caddy:2.11.7-builder` + `caddy-dns/cloudflare`), because the official
`caddy` image does not contain the DNS plugin.

### Cloudflare API token

Create the token under **My Profile → API Tokens → Create Custom**:

- Permissions: `Zone / DNS / Edit`
- Zone Resources: `Specific / sseifried.link`
- **No IP restriction** — the residential IP is dynamic; restricting it breaks renewals

Store it in Bitwarden as item `caddy-cloudflare-token` (password field). Do **not** create public
A/AAAA records: DNS-01 does not need them and the homelab stays unadvertised.

### Firewall

Update firewall rules to allow caddy ports to be accessible

```bash
sudo firewall-cmd --permanent --add-port=80/tcp
sudo firewall-cmd --permanent --add-port=443/tcp
sudo firewall-cmd --permanent --add-port=443/udp
sudo firewall-cmd --reload
```

Also add `dns` for later (used by AdGuard Home)

```bash
sudo firewall-cmd --add-service=dns --permanent
sudo firewall-cmd --reload
```

### First run

1. Provision the Caddy env file from Bitwarden (requires an unlocked Bitwarden CLI):

```bash
cd caddy
ACME_EMAIL="you@example.com" ./provision-caddy-secrets.sh
```

This writes `caddy/.env` (gitignored, mode `0600`) with `CF_API_TOKEN` and `ACME_EMAIL`.

2. Create the shared external network that Caddy and every proxied stack join
(`caddy-proxy` is declared `external: true` in all compose files, so a fresh
`podman-compose up` fails without it):

```bash
./caddy/ensure_proxy_network.sh
```

3. Build the plugin-enabled image, then deploy with the shared pattern above
(unit: `podman-compose@caddy`):

```bash
cd caddy
podman-compose build
```

The first certificate issuance takes 1–2 minutes (the plugin polls Cloudflare for TXT-record
propagation). The CA is pinned to Let's Encrypt via `ACME_CA` in `caddy/.env` (Caddy's defaults
would also try ZeroSSL), and DNS-01 is enabled by the `tls issuer acme { dns cloudflare }` block
on each site — the global `dns` shorthand alone does **not** wire `dns_challenge` into the issuer
in Caddy 2.11, which silently falls back to http-01/tls-alpn-01. To avoid production rate limits
during bring-up, set `ACME_CA` to the staging CA (see `.env.example`), verify against the staging
issuer, then set it back and restart.

## Cockpit

Web management UI — host package (apt), not a container. Cockpit gives a human-readable
overview of system health (Overview/Metrics pages), a journalctl UI (Logs page), and full
control of systemd units: the Services page has a toggle for **user instances**, which is
where the `podman-compose@<project>` units appear (start/stop/restart/enable + per-unit
journal). The `cockpit-podman` extension adds a rootless Podman page for the logged-in
user: containers, pods, images, volumes, per-container logs and a container terminal
(`podman exec` in the browser). Cockpit also ships a web terminal for the host.

### Install

```bash
sudo apt install -y cockpit cockpit-podman
sudo systemctl enable --now cockpit.socket
```

Cockpit listens on `:9090` and authenticates against host accounts (PAM) — add TOTP for
the admin user.

### Reverse proxy

Served at `https://cockpit.sseifried.link` through Caddy:
`reverse_proxy 192.168.178.249:9090` — the AdGuard/HA pattern (rootless containers cannot
reach host services by name, see the note under [AdGuard Home](#adguard-home-dns-server)).
Caddy passes WebSocket connections through, which Cockpit requires. Cockpit validates both
the browser `Origin` and the `Host` header (only `localhost`, the machine hostname and
`AllowOrigin` hosts pass — a bare `curl` to the host IP returns an empty response), so the
site must forward the public Host: `header_up Host cockpit.sseifried.link`. Allow the public
origin in `/etc/cockpit/cockpit.conf`:

```ini
[WebService]
AllowOrigin = https://cockpit.sseifried.link
```

### Firewall

No firewalld rule for `9090` — the port stays closed to the LAN. Caddy reaches Cockpit
from the podman-managed (firewalld-trusted) bridge, the same path AdGuard `:8095` and
Home Assistant `:8123` use.

### Usage

- **Services** page → toggle *User instances* → control the `podman-compose@<project>` units.
- **Podman** page (cockpit-podman) → container logs, terminal, start/stop — rootless, the
  logged-in user's engine (same containers as `podman ps`).
- **Logs** page → journalctl UI, system and user journal.
- From the workstation, **Podman Desktop** connects to the same rootless engine over SSH
  (see [podman.md](podman.md)).
- **Out of scope for Authelia SSO** (user decision): Cockpit keeps PAM + TOTP, VPN/LAN only.
  As a host management tool its authentication never depends on a hosted identity
  provider — no OIDC, no oauth2-proxy, no SSO.
- **Never via Cloudflare** (user decision): Cockpit is **never** added to the
  tunnel ingress (`cloudflared/config.yml`), has **no public DNS record**
  (NXDOMAIN from the internet), and is not exposed through Cloudflare Access
  in any form. LAN/VPN + PAM + TOTP unchanged — the 4-fold enforcement is
  documented under [Cloudflare Tunnel](#cloudflare-tunnel-cloudflared).

## Homepage (Dashboard)

Umbrel-style desktop dashboard: wallpaper background + dark frosted-glass cards.
Compose file: `homepage/compose.yaml`. Unit: `podman-compose@homepage` (shared
pattern above). Config: `homepage/config/` (GitOps source of truth).

Visual model (all v2.8.0 features; selectors pinned to the v2.8.0 DOM —
re-verify after any version bump):

- `theme: dark` + `color: slate` — locked on purpose: the in-UI theme/palette
  switchers only render when these are unset (footer in `index.jsx`).
- `background: /images/wallpaper.jpg` — served from the
  `./config/images:/app/public/images` mount. Homepage discovers local images
  **only at container start** → restart the unit after adding/replacing a
  file. The active jpg is a **gitignored runtime asset**: the server copy is
  the source of truth (like AdGuard drift), backed up offsite by
  `homepage/backup-homepage.sh` (backup-all SERVICES list); provenance +
  license (Grossglockner, CC BY 3.0) in `homepage/config/images/README.md`.
  `wallpaper.svg` is the committed fallback so a fresh checkout renders. Swap
  policy (16:9, ≥3840px, ≤2 MB) lives in that README.
- Frosted glass: `cardBlur: md` (backdrop-blur on `.service-card`) + the dark
  rgba tint in `custom.css` — the stock dark card is `bg-white/5`
  (near-transparent), which kills text contrast over a wallpaper. **Gotcha:**
  `cardBlur` is incompatible with the background `blur`/`saturate`/`brightness`
  filters (v2.8 docs) — wallpaper styling lives in `custom.css`
  (`#background { filter: saturate(.75) }`, no brightness dimming — the card
  tint carries text contrast), NOT in settings.
- Layout: `headerStyle: clean` + `fullWidth: true`; services as app-grid rows
  (`layout:` Homebase `style: row, columns: 5` / Network `columns: 1` /
  Infrastructure `columns: 2` — 2x2, PVE+AMT / TrueNAS+BMC);
  `useEqualHeights: true`; borderless cards (no `cardStyle: hairline`
  inset-ring, no CSS border — hover feedback is the tint lift);
  `blockStyle: refined`, `font: plexData` (tabular numerals for widget
  values).
- Header widgets: openmeteo (current weather, right corner) + a `customapi`
  3-day forecast from open-meteo (key-free, Vienna coords, hourly refresh).
  Homepage right-aligns only its built-in widget types, so `custom.js` moves
  the forecast card into the right corner. Contract:
  `.information-widget-customapi` → `#information-widgets-right` (v2.8.0
  `src/components/widgets/customapi/customapi.jsx` / `index.jsx`);
  custom.css/custom.js selectors are pinned to the v2.8.0 DOM.

Auth: unchanged — the native OIDC gate (`HOMEPAGE_AUTH_*`/`HOMEPAGE_OIDC_*`,
see `.env.example` + the Authelia section); no auth/env changes — the compose
change is a volume mount, and a unit restart recreates the container via the
unit's `ExecStartPre=- podman-compose up --no-start` (observed 2026-11-28).
Asset probe from inside the container (the public URL 302s to Authelia, so an
unauthenticated curl never returns 200; compose sets no container_name):
`podman exec homepage_homepage_1 node -e 'fetch("http://127.0.0.1:3000/images/wallpaper.jpg").then(r=>console.log(r.status))'`

## AdGuard Home (DNS-Server)

DNS server with blocking & filtering. Compose file: `adguard-home/compose.yaml`. Unit: `podman-compose@adguard-home`.

Runs as a `podman-compose` systemd user unit like Caddy (shared pattern above).
It uses `network_mode: host` and binds `:53` (DNS) and `:8095` (web UI),
which requires the unprivileged-port sysctl and the `dns` firewalld service from
[host-setup.md](host-setup.md).

### Split DNS for `*.sseifried.link`

The public Cloudflare zone for `sseifried.link` intentionally has **no A/AAAA records** — the
homelab is LAN-only. LAN clients resolve the services through an AdGuard Home rewrite:

```
*.sseifried.link → homebase.fritz.box → IP address
```

The TLS certificates are valid for these names (issued via DNS-01), so browsers show a padlock
on the LAN. Clients that do **not** use AdGuard as their DNS (e.g. Fritzbox DHCP handing out the
Fritzbox, IPv6 DNS leaking to extern) get NXDOMAIN for `sseifried.link` — ensure LAN clients use
AdGuard (`192.168.178.249`) as their DNS server.

> **Host services from bridge containers:** Caddy's `reverse_proxy` upstreams for
> AdGuard (`:8095`), Home Assistant (`:8123`) and Cockpit (`:9090`), and the AdGuard
> widget in `homepage/config/services.yaml`, target `host.containers.internal` —
> podman injects it into `/etc/hosts` as `169.254.1.2` (pasta `--map-guest-addr`),
> which relays to the host loopback, so the upstream connection arrives from
> `127.0.0.1` and is firewalld-trusted. Verified 2026-11-05.
>
> **Do not target the LAN IP (`192.168.178.249`) from bridge containers:** the
> connection lands in the firewalld `public` zone and is rejected on ports that are
> not permanently opened there (this broke all walled apps after the 2026-11-05
> reboot when firewalld lost netavark's runtime bridge trust; see
> [operations.md](operations.md) troubleshooting). The LAN IP stays correct for
> **LAN-facing** references: the AdGuard DNS rewrite (`*.sseifried.link`), HA
> `internal_url`, and the Podman Desktop SSH connection (see
> [host-setup.md](host-setup.md#static-ip-address)).

#### Configure Upstreams in AdGuard Home

Add the following upstreams under Settings → DNS → Upstream DNS servers
(still required — `homebase.fritz.box` itself is resolved by the Fritzbox):

```
[/fritz.box/]192.168.178.1
[/178.168.192.in-addr.arpa/]192.168.178.1
```

#### Create DNS Rewrite Rules

Add the wildcard rewrite for `*.sseifried.link` under Filters → DNS Rewrites.

Recommended CNAME approach:

```
Domain: *.sseifried.link
Target: homebase.fritz.box
```

This should automatically resolve to a `CNAME` record.

More specific rewrites win over the wildcard. One exception exists — the Hetzner Storage Share
host behind the backup pipeline resolves under the lab domain:

```
Domain: storage.sseifried.link
Target: nx32834.your-storageshare.de
```

> **Live config drift:** AdGuard Home rewrites `config/AdGuardHome.yaml` on every UI change.
> Make rewrite changes in the UI **on the server**, then sync the file back to the workstation,
> review, commit, push (see [operations.md](operations.md)).

#### Per-client filtering exemptions

Some LAN devices break under DNS filtering and must be exempted **entirely** (not via
domain allowlists). The Roborock S8 is one: filtering its Roborock-cloud domains breaks
the local handshake with Home Assistant and forces cloud fallback (core integration
docs — "ensure the vacuum's IP address is entirely exempted from filtering"). Exemption
pattern (UI, on the server): Clients → Add client → name `roborock-vacuum-a51` (the
vacuum's hostname; the S8's model ID is `roborock.vacuum.a51`), the Fritzbox static IP
`192.168.178.59` + MAC `b0:4a:39:6f:5f:72` → **disable Filtering** for that client
(writes a `clients.persistent` entry with `filtering_enabled: false` — drift ritual
applies). The AdGuard **query log** is the test of the prerequisite assumption: the
`roborock-vacuum-a51` client must appear there at all — if it never appears, the
vacuum's DNS is the Fritzbox, not AdGuard (see "Split DNS" above), and filtering was
never the cause. See [services.md](services.md) "Roborock S8 (core `roborock`
integration)".

#### Verification

Run from any LAN client:

```bash
dig cockpit.sseifried.link
dig homebase.fritz.box
dig +trace cockpit.sseifried.link   # public resolution: NXDOMAIN is expected
```

## Wanderer (Trail Database)

Self-hosted trail database ([wanderer](https://github.com/open-wanderer/wanderer)).
Compose file: `wanderer/compose.yaml`. Unit: `podman-compose@wanderer`
(shared pattern above — like Caddy/AdGuard/Homepage).

Three services: `web` (SvelteKit UI — the only one on `caddy-proxy`, alias `wanderer`),
`db` (PocketBase) and `search` (Meilisearch) on the internal `wanderer-internal` network.
No host ports: the UI is served through Caddy at `https://wanderer.sseifried.link`.
The instance is private (`PUBLIC_PRIVATE_INSTANCE: "true"`) — users only see their own trails.

### First run

The steps below run in the service checkout — on the server that is the
`~/src/homebase` clone.

1. Provision the secrets (requires an unlocked Bitwarden CLI):

```bash
cd wanderer
./provision-wanderer-secrets.sh
```

The script fetches four keys from the Bitwarden items `wanderer-meili-key`,
`wanderer-pb-encryption-key`, `wanderer-pb-proxy-secret` and
`wanderer-pocketbase-admin` (password field) into `.env.secret` (gitignored,
mode `0600`). On the first run the items do not exist yet: the script
generates the keys and prints them — save them to Bitwarden under those
names. `POCKETBASE_ADMIN_EMAIL`/`POCKETBASE_ADMIN_PASSWORD` make PocketBase
upsert the superuser (`admin@sseifried.link`) at every container start, so
the admin account and the SSO script's API access survive a full stack
recreation. **`POCKETBASE_ENCRYPTION_KEY` encrypts trail data at rest;
rotating it after data exists makes the database unreadable.**

2. Rootless bind-mount ownership: `meilisearch` and the web app run as container
uid 1000, which rootless Podman maps into the subuid range — a `data/` directory
owned by the host user is not writable for them. Pre-create and chown once:

```bash
mkdir -p data/pb_data data/uploads data/data.ms data/plugins
podman unshare chown 1000:1000 data/data.ms data/uploads
```

PocketBase runs as root — container root maps to the host user, so `pb_data` and
`plugins` need no chown. Skipping this step shows up as permission-denied crashes
in the search/web containers on first start.

3. Open `https://wanderer.sseifried.link` and create your account. The
instance is private (`PUBLIC_PRIVATE_INSTANCE: "true"`), so accounts only
ever see their own trails. Registration is now closed
(`PUBLIC_DISABLE_SIGNUP: "true"` — the app is internet-published via
Cloudflare Access and accounts arrive through Authelia OIDC, which creates
records server-side and is unaffected by the flag; set it back to `"false"`
to reopen signup, e.g. for a new person's first account).

4. Deploy with the shared pattern above (unit: `podman-compose@wanderer`):

```bash
podman-compose systemd
systemctl --user enable --now podman-compose@wanderer
```

5. Verify:

```bash
podman pod ps
curl -k https://wanderer.sseifried.link
podman logs --tail=20 wanderer_search_1   # Meilisearch must come up healthy
```

### Wanderer SSO (Authelia OIDC via PocketBase)

Wanderer's own account system (PocketBase) federates to Authelia via generic
OIDC: the login page gets an **Authelia button**, and because the
`authelia_session` cookie covers `sseifried.link`, the OIDC redirect is
authorized **silently** — one login end to end (internet via Access, LAN via
split DNS). The forward_auth wall is **tunnel-only** (2026-11-14): the
internet path is walled on the `:8443` listener (admins-only edge
enforcement — the only place group rules can gate this app), the LAN/VPN
path (`:443`) has no wall — the app's native OIDC is the single Authelia
layer there (no 2nd wall on a native OIDC client).

- **Authelia client:** `wanderer` in `authelia/config/configuration.yml`
  (confidential, PKCE S256, `client_secret_basic` — PocketBase authenticates at
  the token endpoint with HTTP Basic, NOT the x/oauth2 POST-body default: its
  OIDC provider picks the auth style from the discovery doc's
  `token_endpoint_auth_methods_supported`, where Authelia advertises basic;
  confirmed via the Authelia log, the cloudflare-access precedent — Authelia is
  lenient so login worked, pinning the observed method clears the warning;
  argon2 digest from `.env.secret`, RAW
  secret = Bitwarden `authelia-oidc-wanderer-secret`, printed by
  `provision-authelia-secrets.sh`). Redirect:
  `https://wanderer.sseifried.link/login/redirect` (PocketBase's fixed
  callback path).
- **PocketBase admin UI** (the `db` service has no host port — bridge
  containers can't reach host services, so the admin UI is reached through a
  throwaway socat container on `wanderer-internal`, bound to the server's
  loopback only; `podman port-forward` does not exist on the server's podman
  version):

```bash
podman run -d --rm --name pb-admin-proxy --network wanderer-internal \
  -p 127.0.0.1:8090:8090 docker.io/alpine/socat \
  TCP-LISTEN:8090,fork TCP-CONNECT:db:8090
# workstation: ssh -L 8090:localhost:8090 chef@192.168.178.249
# browser: http://localhost:8090/_/
# done: podman stop pb-admin-proxy
```

  The provider config lives in the PocketBase DB (not in a file), so it is
  scripted: start the socat proxy above, unlock Bitwarden, then run
  `./provision-wanderer-sso.sh` from `wanderer/` on the server. It reads the
  RAW client secret from Bitwarden `authelia-oidc-wanderer-secret`
  (`PB_CLIENT_SECRET=…` env override for testing), the superuser credentials
  from `.env.secret` (`provision-wanderer-secrets.sh` creates them), and
  upserts the `oidc` slot via the REST API — idempotent, re-runnable after
  stack recreation.
- **API shape gotchas** (flomp/wanderer-db vendors PocketBase 0.38.0 core —
  registry slots `oidc|oidc2|oidc3` — but the fork's users collection carries
  a custom top-level `oauth2` field, not 0.23+ `options.authMethods`). The
  provider struct is FLAT and REDUCED: `name`, `displayName` (login-button
  label), `clientId`, `clientSecret` (write-only, GET masks it), `authURL`,
  `tokenURL`, `userInfoURL`, `pkce`, `extra` — unknown keys are silently
  dropped, and the 400 bodies name the surviving keys. The slot `name` MUST
  be a registry key (`oidc`), not a free-form label. Claim attrs (`email` /
  `preferred_username` / `email_verified`), scopes (`openid profile email`,
  overridable per slot via the `OIDC_SCOPES` env var) and the S256 PKCE
  method are PocketBase core defaults the fork does not expose.
- **Account migration (do this BEFORE the first OIDC login):** OIDC logins
  create NEW PocketBase users — accounts are never linked by email, and
  trails belong to the user record. Log in once via OIDC (creates a fresh
  account), open it in the admin UI, copy its **Provider ID** (= Authelia's
  `sub` claim), attach that credential (auth-method `oidc` + Provider ID)
  to your EXISTING account, delete the fresh account. Your trails stay
  on the old account.
- **Password auth disabled (user decision 2026-11-19, OIDC-only):** the
  `users` collection's Identity/Password (token) auth method is OFF — the
  login page shows only the Authelia button. Recovery: re-enable the method
  in the PocketBase admin UI (socat proxy above). The **superuser**
  (`admin@sseifried.link`, separate collection, upserted from `.env.secret`
  at every container start) keeps its password, so the admin UI — and the
  toggle — stay reachable over SSH = break-glass.

### Meilisearch upgrades

The `data.ms` format is **not forward-compatible** — a newer engine refuses to
open an older index directory and crash-loops. On a version bump: set
`MEILI_UPGRADE_DB: "true"` on the search service, restart the unit once
(`systemctl --user restart podman-compose@wanderer` — the engine upgrades
`data.ms` in place), then remove the flag and restart again.
Fallback if the in-place upgrade fails: wipe `data/data.ms` (recreate +
`podman unshare chown 1000:1000 data/data.ms`) — the index rebuilds from
PocketBase; if PocketBase's `init_meilisearch` migration is already recorded
as applied, wipe all of `data/` (fresh start, re-create the account).
Dependabot bumps for Meilisearch are allowed; merge them only together with
this procedure.

### Valhalla (optional, not deployed)

Route planning falls back to the public endpoint `https://valhalla1.openstreetmap.de`
(`VALHALLA_URL` default). Self-hosting Valhalla (multi-GB OSM extract, extra RAM/disk)
is a future option — see the commented block in the upstream `docker-compose.yml`.

## Music (Nextcloud Music on Storage Share)

The music library lives on the **Hetzner Storage Share** (Nextcloud,
`cloud-XXXXXXXX.hbts.net`) and the **Nextcloud Music app** runs on that same
instance — the library is local to the app, no mount needed. Navidrome was
retired 2026-12-07 (user decision): it existed only to re-serve the same
files through an in-container rclone FUSE mount (CAP_SYS_ADMIN container,
VFS cache on the cache disk, mass-delete-on-empty-mount hazard, ExtAuth
Caddy-IP coupling, `navidrome.db` backup ritual). The Music app indexed
90+ GB in minutes and its Subsonic API is proven with Symfonium. The full
Navidrome setup (compose, entrypoint, docs) is in git history — redeployable
from there if the Music app ever fails (the rollback path).

**Clients — the app is the server, clients do the playback:**
- **Android:** Symfonium against the Music app's Subsonic API
  (`https://cloud-XXXXXXXX.hbts.net` + a dedicated Nextcloud app token,
  Bitwarden `nextcloud-music-subsonic-app`; the Subsonic API rejects
  token+salt auth (code 41) — legacy `p=` password auth only, and app tokens
  authenticate only as `p=`).
- **Living-room speakers (Raumfeld streaming speaker, LAN UPnP
  MediaRenderer):** BubbleUPnP browses the share over **WebDAV** (Bitwarden
  `nextcloud-music-app-token`) and streams to the renderer — no music server
  in the path. Home
  Assistant's Teufel/Raumfeld `media_player` integration can push a Subsonic
  `rest/stream` URL for automations.
- **PC:** the Music app's web UI (browser, full-featured) + the walled
  subsonic-player web client (browse/search/playback — see "Music Player" below).
- **Library management:** file-level = share + PC Nextcloud-sync-client
  replica (the share is primary, the PC replica auto-propagates incl. tag
  fixes; Nextcloud file versions on the share are the safety net — no
  separate music backup, user decision 2026-12-06). App-level (playlists,
  favorites, scrobbling) = the Music app. Tag fixes stay a PC-side job:
  `music/tools/find-split-compilations.sh` detects split compilations on
  the PC replica, `music/tools/fix-album-artist.sh` writes ALBUMARTIST via
  the server's rclone remote (`rclone copy` — never deletes),
  `music/tools/fix-all-split.sh` is the batch driver (verifies by tag on
  the share). The Music app re-indexes changed files on its background scan.

**Exposure:** the Storage Share is a public HTTPS endpoint (Hetzner-hosted,
outside this stack — no Caddy/Authelia involvement); Subsonic/WebDAV clients
authenticate with Nextcloud app tokens. Token rotation = new app token in
the Storage Share web UI → Bitwarden → update the clients.

## Music Player (subsonic-player web client)

Web client ([VD39/subsonic-player](https://github.com/VD39/subsonic-player))
against the Music app's Subsonic API — a PC browser player role, NOT a music
server (the app shell is all Caddy serves; the browser talks to the share
directly, CORS preflight echo verified 2026-12-07). Compose file:
`music-player/compose.yaml`. Unit: `podman-compose@music-player` (shared
pattern above). Site: `music-player.sseifried.link` behind the Authelia wall
(two_factor, `group:homebase-admins` — the client has no auth of its own, the
wall is the gate, the Uptime Kuma/AdGuard pattern); the Subsonic app token
lives in the browser (localStorage) behind the wall. LAN/VPN-only via AdGuard
split DNS — never in the tunnel. Stateless: no volumes, no backup
registration. Dashboard icon: the upstream app's own favicon
(`public/favicon.svg` of VD39/subsonic-player, a GPL-3.0 project) copied to
`homepage/config/icons/music-player.svg` — dashboard-icons has no `subsonic`
entry (svg+png 404, probed 2026-12-08), so the card uses the custom-icon
pattern (wanderer/bookorbit); Homepage serves `/icons/...` from
`config/icons` and discovers new files only at container start.

**Scope — the Music app's Subsonic API (3.3.1 raw-API probe 2026-12-07,
re-verified through the client 2026-12-08):** works = album browse
(`getAlbumList2`/`getAlbum`, OpenSubsonic `name`), genres, playback (MP3 +
FLAC `stream`), favorites (star/unstar round-trip), OpenSubsonic
`apiKeyAuthentication`. **Artist browse and search work** — confirmed in the
client UI (artist tab + song lookup) by the user 2026-12-08; the 2026-12-07
raw-API probe that saw `getArtists`/`getIndexes` return 0 and `search3` come
back empty is superseded. **Playlists** remain broken/empty (`getPlaylists`
empty while the app UI holds the imported M3Us, probed 2026-12-07, not
re-verified) — the Music web UI stays the full-featured fallback for
playlists. The Phase 4 gate recommended STOP on the 2026-12-07 probe;
deployed anyway by user decision 2026-12-07. Re-probe the raw API (needs the
Bitwarden `nextcloud-music-subsonic-app` token) if playlist support matters.

**Login:** server URL pre-filled via `NUXT_PUBLIC_SERVER_URL` (the share's
`/index.php/apps/music/subsonic` base); username `s.seifried`; password =
Bitwarden `nextcloud-music-subsonic-app` app token in the **legacy password**
field (token+salt is rejected, code 41; the OpenSubsonic API-key method also
works).

**Image pin:** upstream publishes only `:latest`/`:preview` on Docker Hub (no
semver tags, probed 2026-12-07) — the compose pins the manifest-list digest;
dependabot docker-compose bumps it.

**Rollback:** `systemctl --user disable --now podman-compose@music-player` +
remove the Caddy site block + the Authelia rule + the homepage card + the
promscrape target; the Music web UI is the standing fallback.

## Jellyfin (Media Server)

Media server ([jellyfin](https://jellyfin.org)) — movies & TV library with
transcoding. Compose file: `jellyfin/compose.yaml`. Unit:
`podman-compose@jellyfin` (shared pattern above).

Single container on `caddy-proxy` (alias `jellyfin`), no host ports — served
by Caddy at `https://jellyfin.sseifried.link`.

**Native Authelia OIDC client (SSO-Auth plugin, user decision 2026-11-14):**
Jellyfin has no built-in OIDC, so the **SSO-Auth plugin**
([9p4/jellyfin-plugin-sso](https://github.com/9p4/jellyfin-plugin-sso)) is the
native OIDC client — it runs the OIDC code flow in the browser and gates access
on the `groups` claim (`homebase-admins`). This replaces the earlier
`forward_auth` wall experiment (reverted 2026-11-14: a wall gates only the
browser web UI, Jellyfin's own login follows it, and API/mobile clients —
Infuse, Swiftfin, Kodi — authenticate with `X-Emby-Token` /
`X-Emby-Authorization` / `Authorization: MediaBrowser …` / `?api_key=` per
request and can never pass a cookie wall). The plugin SSO covers the browser
web UI (one portal login end-to-end); the app's per-request auth covers the API
clients. The `jellyfin` OIDC client is registered in
`authelia/config/configuration.yml` (confidential + PKCE S256, argon2 digest
from `authelia/.env.secret` via the template filter,
`JELLYFIN_OIDC_CLIENT_SECRET_HASH`); the RAW secret is pasted into the plugin's
provider form (in-app config, never a file). No `access_control` rule: rules
apply only to walled (forward-auth) apps. Exposure is LAN/VPN-only via AdGuard
split DNS; `*.sseifried.link` is already covered by the existing wildcard
rewrite, so AdGuard needs **no change**. `jellyfin.sseifried.link` is absent
from `cloudflared/config.yml` — **never add it** (same doctrine as
cockpit/adguard/homepage/homeassistant). Caddy passes WebSockets
through by default (required by the Jellyfin web client).

**SSO setup (one-time, Jellyfin Web UI):** the plugin install + provider config
is interactive — no compose/env change (the plugin stores its config under
`jellyfin/data/plugins/`, covered by `backup-jellyfin-data.sh`). Authelia
first: re-run `../authelia/provision-authelia-secrets.sh` (writes
`JELLYFIN_OIDC_CLIENT_SECRET_HASH`; save a generated
`authelia-oidc-jellyfin-secret` to Bitwarden), validate, then
`podman-compose up -d --force-recreate` in `authelia/` (new `.env.secret` key —
a unit restart does NOT re-read env). Then in Jellyfin:

1. Dashboard → Plugins → Repositories → `+`: Name `Jellyfin SSO-Auth`, URL
   `https://raw.githubusercontent.com/9p4/jellyfin-plugin-sso/manifest-release/manifest.json`;
   Save.
2. Dashboard → Plugins → All / Other → `SSO-Auth` → Install → restart Jellyfin
   (`systemctl --user restart podman-compose@jellyfin`).
3. Dashboard → Plugins → SSO-Auth → ⚙ Settings → Add provider:
   - Name of the OID Provider: `authelia`
   - OID Endpoint: `https://authelia.sseifried.link`
   - OpenID Client ID: `jellyfin`
    - OID Secret: the RAW value printed by the provision script — **must be hex**
      (the Bitwarden item `authelia-oidc-jellyfin-secret` holds a hex secret; the
      plugin form-encodes the secret and sends `+` literally, which Authelia
      decodes as a space → `invalid_client`; generate with `openssl rand -hex 32`)
    - Enabled ✓ · Enable Authorization by Plugin ✓ · Enable All Folders ✓
    - **Disable Pushed Authorization ✓** (required — see coupling note)
    - Roles: `homebase-admins` · Admin Roles: `homebase-admins`
    - Role Claim: `groups` · Request Additional Scopes: `groups`
     - Set default username claim: `preferred_username` (maps the LDAP uid
       `sseifried` to the Jellyfin username) · Scheme Override: `https`
     - Default Provider: `authelia` (OIDC-only, 2026-11-19 — after a successful
       SSO login the plugin assigns the user's authentication provider to
       SSO-Auth, so the local password form can no longer authenticate them)
     - Save.
4. Log in at `https://jellyfin.sseifried.link/sso/OID/start/authelia` (the
   plugin's start URL; the redirect URI registered in Authelia is
   `/sso/OID/redirect/authelia`). Add a login-page button per the plugin README.

**Plugin upgrade coupling (verified 2026-11-14: Jellyfin 12.4 + plugin 4.0.0.4):**
the plugin tracks a Jellyfin server version (Authelia's guide is written for
10.10.7 + plugin 4.0.0.3). Two 4.0.0.4-specific gotchas, both required:

- **Disable Pushed Authorization** — 4.0.0.4 enables PAR by default; its PAR
  push fails against Authelia (`Failed to push authorization parameters` →
  400 at `/sso/OID/start/authelia`). Authelia's PAR endpoint itself works (a
  manual PAR POST returns 201), so this is plugin-side; disabling PAR makes the
  plugin use the standard authorize redirect (302 → `/api/oidc/authorization`).
- **Hex client secret** — the plugin form-encodes the `client_secret` and sends
  `+` literally; Authelia decodes it as a space → `invalid_client`. A hex secret
  (`openssl rand -hex 32`, no `+`/`/`/`=`) avoids it; the Bitwarden item
  `authelia-oidc-jellyfin-secret` holds the hex value (the provisioner fetches it).

On every Jellyfin image bump, back up `jellyfin/data/` first (forward-only DB
migration), confirm the plugin supports the new server, and re-test SSO login.
If the plugin lags the server, SSO breaks and the CLI reset is the break-glass
(OIDC-only, 2026-11-19 — the local form is dead-ended, see below).

**OIDC-only login (user decision 2026-11-19):** the SSO-Auth plugin has **no**
"disable local login" flag (verified against the 4.x config schema; the project
is archived), so the local form is neutralized in layers, all stored under
`jellyfin/data/` (gitignored, covered by `backup-jellyfin-data.sh`):

1. **Provider `DefaultProvider: authelia`** (above) — every SSO login switches
   the account's auth provider to SSO-Auth.
2. **Admin account switched:** log in once via the Authelia button as the admin
   (linked by canonical username) — the admin moves to the SSO provider, so the
   local password form authenticates **nobody**.
3. **Quick Connect disabled** — set `QuickConnectAvailable=false` in
   `jellyfin/data/config/system.xml` with the server stopped (the server
   rewrites the file on shutdown, so edit only while stopped). In 12.x this is
   the **only** QuickConnect toggle: `QuickConnectEnabled` was removed
   (`QuickConnectManager.IsEnabled => QuickConnectAvailable`), and the
   Dashboard toggle no longer exists. The PIN-based local login path is not
   covered by the CSS.
4. **Custom CSS** (`jellyfin/data/config/branding.xml` → `CustomCss`, server
   stopped) hides the local user list + manual-login form; the Authelia button
   stays visible. 12.x DOM selectors: `.visualLoginForm`, `.btnManual`,
   `.btnForgotPassword`, `.manualLoginForm` (the 10.x `#selectUserPage` /
   `#manualLoginSection` IDs are gone). Cosmetic only — the form is a dead
   end, not removed.

**Break-glass (verified 2026-11-19 on 12.4.0):**
12.x **removed `--reset-password`** (binary `/jellyfin/jellyfin`, no such
option in `StartupOptions.cs`), and `--mode SeedSystem` is **not** a password
reset — it runs the DB seed + EF migrations, loads plugins, and exits (no
interactive prompt; it auto-backs the DB up to `data/data/SQLiteBackups/`
first). The working recovery is a SQL edit **with the unit stopped**:
`UPDATE Users SET AuthenticationProviderId='Jellyfin.Server.Implementations.Users.DefaultAuthenticationProvider',
EnableLocalPassword=1 WHERE UserName='sseifried'` (python3 `sqlite3` on
`data/data/jellyfin.db`; the password hash is untouched — the local form
returns and authenticates with the Bitwarden `jellyfin-admin-password`).
Fallback: drop `<IsStartupWizardCompleted>` from `system.xml` → the web
wizard creates a fresh admin. The plugin `Unregister` endpoint
(`POST /sso/Unregister/<username>` with body
`"Jellyfin.Server.Implementations.Users.DefaultAuthenticationProvider"`,
admin API key) is the second recovery path (needs an admin API key).

**Runs as root, on purpose (no `user:` directive):** the
official image has an empty `Config.User` (probe:
`podman image inspect jellyfin/jellyfin:12.4 --format "{{.Config.User}}"` →
empty). Under rootless Podman, container root maps to host `chef`, the only
mapping that can carry chef's supplementary groups to the render node
`/dev/dri/renderD128` (`root:render 660`); a uid-1000 (subuid) process
cannot open it. Consequence: `data/`/`cache/` are host-user-owned — **no
`podman unshare chown` ritual** (homeassistant pattern).

**`group_add: keep-groups` is required for VAAPI:** rootless Podman drops
the process's supplementary groups by default, so the `render` group never
reaches the container — `/dev/dri/renderD128` shows as `nobody:nogroup`
(host `root:render` is unmapped in chef's userns) and ffmpeg fails with
`No VA display found for device /dev/dri/renderD128` (DAC: mode 660,
owner/group unmapped → 65534). `keep-groups` passes chef's groups through:
`render` maps to the unmapped 65534 (`nogroup`) — exactly the node's group —
so group-rw opens it. Verified: `ffmpeg -vaapi_device /dev/dri/renderD128
... hwupload` succeeds on the bundled iHD driver; without the flag it fails.

**VAAPI (Intel Quick Sync):** `devices: [/dev/dri]`. The iGPU is an
**Intel HD Graphics 530 (Skylake, Gen9)** passed through to the VM
(`lspci`: `Intel Corporation HD Graphics 530 (rev 06)`; see
[host-setup.md](host-setup.md) "iGPU passthrough"). Gen9 codec set: H.264,
HEVC 8-bit (encode+decode), MPEG-2, VP8/VP9 low-power decode — **no AV1**
(Gen11+/TGL only). The image ships the Intel VA-API stack inside the
self-contained jellyfin-ffmpeg prefix (probe:
`ls /usr/lib/jellyfin-ffmpeg/lib/dri` → `iHD_drv_video.so` +
`i965_drv_video.so`, plus `libva`/`libva-drm`/`libigdgmm`/`libigfxcmrt`/
`libdrm_intel` in `/usr/lib/jellyfin-ffmpeg/lib`) — the system
`/usr/lib/x86_64-linux-gnu/dri` does NOT exist in the image; ffmpeg finds
its drivers via the bundled prefix, so no extra packages are needed.

**Host prerequisite (one-time):** `chef` must be in the `render` group and
the systemd **user manager** must pick it up — a plain re-login is not
enough for the user manager, reboot the VM (all units autostart, `onboot`):

```bash
sudo usermod -aG render chef
sudo reboot   # user manager + linger restart
```

Verify after reboot: `id chef` must list `render`. Without it the container's
root mapping lacks the group and ffmpeg logs
`/dev/dri/renderD128: Permission denied`.

Data that cannot be rebuilt: `jellyfin/data/` — `jellyfin.xml` (incl. the
VAAPI/transcoding settings), users, password hashes, API keys and the plugin
DB. Covered by `backup-jellyfin-data.sh` (see
[operations.md](operations.md), "Jellyfin data backups"); run it right after
admin creation and **before every image bump** — DB migrations are
forward-only. `cache/` (transcodes, artwork) is rebuildable.

### First run

The steps below run in the service checkout — on the server that is the
`~/src/homebase` clone.

1. Create the dirs (host-user-owned — no chown, see the root-mapping note
   above):

```bash
cd jellyfin
mkdir -p data cache
```

2. Start and verify (the `caddy-proxy` network must exist —
   `../caddy/ensure_proxy_network.sh`):

```bash
podman-compose up -d
podman exec jellyfin_jellyfin_1 curl -fsS http://localhost:8096/   # web root -> 302 to /web/ (login/setup page)
podman healthcheck run jellyfin_jellyfin_1                          # exit 0
ls -l data                                                          # files owned by chef (root→chef mapping)
```

3. Open `https://jellyfin.sseifried.link` — the setup wizard creates the
   admin, language, and the "Movies" + "Shows" libraries; point them at
   `/media/filme` and `/media/serien` (the CIFS automounts — see "Media
   volume" below; a scan completes with zero items while the NAS is offline).
   Disable Jellyfin's own remote connections (Settings → Network): the LAN
   path is Caddy.

4. Enable VAAPI: Dashboard → Playback → Transcoding → Hardware acceleration
   **VA-API**, device `/dev/dri/renderD128`, Intel presets; enable the codecs
   the Gen9 iGPU supports (H.264, HEVC, MPEG-2, VP8/VP9 low-power — no AV1).
   Save, restart the container. Prove it: force a transcode (web player,
   quality below source) — the dashboard "Now Playing" shows
   `(va-api)` and the CPU stays idle-ish.

5. Deploy with the shared pattern above (unit: `podman-compose@jellyfin`):

```bash
podman-compose systemd
systemctl --user enable --now podman-compose@jellyfin
```

6. Back up right after admin creation (the DB now holds the secrets):
   `./backup-jellyfin-data.sh`.

### Media volume (CIFS automount)

The media lives on the TrueNAS box as two subfolders of the SMB share `share`,
mounted **on demand** on the host: mount on first access (autofs), host-side
copies unmount after 60 s idle. The container-side lifecycle has a kernel-6.12
caveat that limits NAS power management — see "Verified mount lifecycle"
below. Host-side setup (packages, mDNS, firewalld `mdns` rule, credentials,
fstab, automount units): [host-setup.md](host-setup.md)
"NAS media mounts (CIFS automount)".

- fstab sources `//truenas.local/share/{Filme,Serien}` →
  `/srv/media/{filme,serien}` (CIFS, `ro`, `uid=1000,gid=1000` → ownership is
  `chef`, which the rootless container's root maps to;
  `x-systemd.automount` + `x-systemd.idle-timeout=60` +
  `x-systemd.mount-timeout=30`, `nofail` + `noauto`).
- `jellyfin/compose.yaml` binds the **parent** read-only and **rshared**:
  `/srv/media:/media:ro,rshared` — NOT the two trigger points. `/srv/media`
  is a plain ext4 dir, always statfs-able, so the container **starts with the
  NAS offline** (empty `/media`: UI/SSO/config work, no playback); binding
  `/srv/media/{filme,serien}` directly fails `statfs` when the NAS is down
  (`no such device`) and the container cannot be created. The CIFS submounts
  propagate into `/media/{filme,serien}` via `rshared` when the NAS is
  online. Volume changes require **container recreation**
  (`podman-compose up -d --force-recreate`), not a unit restart — binds are
  baked at container creation.
- **`rshared` (kernel ≥ 6.12):** the CIFS `upcall_target=app` mechanism
  mounts the share on-demand in the *accessing* process's mount namespace.
  `rshared` makes the container-triggered mount visible in the host mount
  table (so the host autofs expire manages the host copy and host tooling
  sees it); host-side mounts are visible in the container.
- **Verified mount lifecycle (kernel 6.12 + rootless Podman, 2026-11-09):**
  the container's own mount copy **persists for the container's lifetime**.
  Nothing can unmount it: the autofs expire's kernel shrink path is
  namespace-local (unmounts only the host copy), a plain host `umount`
  reaches only the host copy (the app-target mount is not a propagation
  peer), and `nsenter` umount from inside the container's namespace is
  refused on the autofs-managed dentry. Consequences:
  - The NAS's SMB session stays alive while Jellyfin runs (CIFS
    `echo_interval=60` is a session keepalive, no disk I/O) → the NAS
    **cannot fully power off** while the jellyfin unit is up.
  - **Disk spin-down still works** via TrueNAS idle disk settings: an idle
    session generates no disk I/O; the first access after spin-down pays
    the disk wake (~5–10 s) on top of the ~1–2 s mount.
  - Full NAS idle (no session): stop the service —
    `systemctl --user stop podman-compose@jellyfin` — the container's
    namespace and its mount copies go away.
  - Host-side accesses (`ls /srv/media/...`) keep working with the 60 s
    idle unmount; the container's persistent copy is unaffected.
- **Drop-in (required):** the `podman-compose@jellyfin` unit is generated by
  `podman-compose systemd`, so the mount dependencies go into
  `~/.config/systemd/user/podman-compose@jellyfin.service.d/media-mounts.conf`:

```ini
[Unit]
RequiresMountsFor=/srv/media /srv/cache
```

  then `systemctl --user daemon-reload`. `/srv/media` is the always-present
  parent (a plain dir on the root fs), so that dependency is trivially
  satisfied and jellyfin is **never gated on the NAS** — it starts with the
  NAS offline (empty `/media`) and the media appears via propagation once the
  NAS is online. The `.automount` units are active regardless of NAS state;
  first access from inside the container triggers the mount via the kernel
  autofs upcall. `/srv/cache` (the cache disk, host-setup.md) gates the
  transcode-temp bind: podman auto-creates missing bind sources, so without
  it a cache-disk outage would silently land transcodes on the root FS.
- Credentials: Bitwarden item `TrueNAS SMB` → `./provision-nas-credentials.sh`
  (uses sudo → run over `ssh -t`) → `/etc/samba/credentials.nas`
  (root:root 0600).
- **Jellyfin library setup (one-time, browser):** Dashboard → Libraries →
  **Movies → `/media/filme`**, **Series → `/media/serien`**; run a scan; then
  `./backup-jellyfin-data.sh` (`jellyfin.xml` now holds the library config).
- **CIFS inotify caveat:** real-time file monitoring does not work over CIFS
  (no inotify events from the NAS) → enable **periodic library scans** (e.g.
  daily). Every scan performs disk I/O and spins the NAS disks up (the
  container mount is persistent, see "Verified mount lifecycle") — pick the
  interval deliberately (see [operations.md](operations.md)
  "NAS media mounts").
- First access after an idle unmount costs ~1–2 s (CIFS mount) plus the
  TrueNAS disk wake (~5–10 s) when the disks have spun down — expected,
  not a fault.

### Library metadata (TMDB matching, verified 2026-12-16)

Episode/metadata resolution runs through **TMDB only** (no TVDB scraper plugin
is installed; `BaseItemProviders` may hold legacy `Tvdb`/`Imdb` rows from
`tvshow.nfo`, but they do not drive matching). Traps when fixing library
matches:

- **Resolution happens only at add time.** `POST /Items/<id>/Refresh` returns
  204 but is a silent no-op for existing episodes, and series scans are
  diff-based. To re-resolve: rename files → delete the episode rows → run a
  scan (`POST /ScheduledTasks/Running/7738148ffcd07979c7ceb148e06b3aed`,
  "Medien-Bibliothek scannen"; 204).
- **DB edits only with the container stopped.** Jellyfin keeps the library in
  memory and re-persists rows — deleting rows in `jellyfin/data/data/jellyfin.db`
  while it runs gets resurrected. Before editing, take a fresh archive with
  `cd jellyfin && ./backup-jellyfin-data.sh` (see `docs/operations.md`,
  "Jellyfin data backups"); `jellyfin/data/` is irreplaceable. Stop the pod directly
  (`podman pod stop pod_jellyfin`), then
  `systemctl --user start podman-compose@jellyfin` — `systemctl --user stop`
  was observed 2026-12-16 to leave the container running (the unit goes
  inactive; the next start then logs "container name already in use"), so
  verify with `podman ps` after any stop.
- **API access**: no host port — curl inside the container
  (`podman exec -e KEY=… jellyfin_jellyfin_1 sh -c 'curl -H "Authorization:
  MediaBrowser Token=\"$KEY\"" http://localhost:8096/…'`); the header must be
  quoted — an unquoted `Token=` is silently anonymous and `X-Emby-Token` is
  disabled. Use a named API key (Dashboard → Advanced) and delete it when done.
- **Schema**: `BaseItems.Type` holds full class names
  (`MediaBrowser.Controller.Entities.TV.Episode`), not `Episode`; a matched
  episode has a `BaseItemProviders` row (`Tmdb`, episode id) + `PremiereDate`,
  and its title lands in `Name` (`EpisodeTitle` stays NULL on 12.4). Deleting
  an episode requires cleaning every `ItemId`-referencing table first
  (BaseItemProviders, BaseItemImageInfos, ItemValuesMap, UserData, AncestorIds,
  MediaStreamInfos, Chapters, MediaSegments, TrickplayInfos, KeyframeData,
  AttachmentStreamInfos, BaseItemTrailerTypes, BaseItemMetadataFields,
  PeopleBaseItemMap), then `BaseItems`.
- **Naming**: the parser only picks up `SxxEyy` patterns — date-style names
  (`Maus05-04-03` → S5E4, `(01-26)` → S1E26) and bare `e10`/`E21` never match.
  TMDB also restructures numbering over time (One Piece 2026: season = story
  arc, episode number = absolute; Maus: season = year − 1970, one episode per
  broadcast) — check the provider's season structure before renaming, and name
  a file that covers several TMDB parts after the first part.
- **Renaming on the CIFS share**: TrueNAS Samba is case-insensitive → always
  do a case-insensitive target-exists check before `os.rename`/`mv` (an
  unchecked mv lost files once). The share drops back to `ro` after 60 s idle —
  remount rw for edits (see "Media volume").

## Stirling PDF (PDF Editor)

Self-hosted PDF editor/processor
([Stirling-PDF](https://github.com/Stirling-Tools/Stirling-PDF)) — merge,
split, OCR, sign, convert. Compose file: `stirling-pdf/compose.yaml`. Unit:
`podman-compose@stirling-pdf` (shared pattern above).

Single container on `caddy-proxy` (alias `stirling`), container port 8080,
no host ports — served by Caddy at `https://stirling.sseifried.link`.

**No Authelia wall, on purpose:** Stirling's REST API authenticates with
per-request API keys (`X-API-Key`) that can never pass a `forward_auth`
cookie wall (jellyfin doctrine). Stirling v3 is a **native
Authelia OIDC client** (Home Assistant pattern, see below) — the app's own
login gates access. Exposure is LAN/VPN-only via AdGuard split DNS;
`*.sseifried.link` is already covered by the existing wildcard rewrite, so
AdGuard needs **no change**. `stirling.sseifried.link` is absent from
`cloudflared/config.yml` — **never add it** (same doctrine as
cockpit/adguard/homepage/homeassistant/jellyfin).

**Native Authelia OIDC client:** the `stirling-pdf` client is registered in
`authelia/config/configuration.yml` (confidential + PKCE S256, argon2 digest
from `authelia/.env.secret` via the template filter,
`STIRLING_OIDC_CLIENT_SECRET_HASH`); the app side is the `SECURITY_OAUTH2_*`
env in `stirling-pdf/compose.yaml` (issuer `https://authelia.sseifried.link`
with discovery, clientid `stirling-pdf`, the RAW client secret from
`.env.secret`). The OIDC callback URL is fixed by Spring Security:
`https://stirling.sseifried.link/login/oauth2/code/stirling` (provider name
`stirling`). `useAsUsername=preferred_username` maps the LDAP uid
(`sseifried`) to the local username; `autoCreateUser` creates the account on
first login. `loginMethod=all` keeps the app's password form reachable at
`/login?all` (break-glass), `ssoAutoLogin=true` sends browsers straight to
Authelia — one portal login end-to-end. Stirling is the documented **exception**
to the OIDC-only doctrine (2026-11-19): the app has no flag to remove the form
(`loginMethod=oauth2` hides it by default but `/login?all` stays reachable), so
the hidden form remains the break-glass. No `access_control` rule: rules
apply only to walled (forward-auth) apps.

**Root entrypoint, app drops to uid 1000 — NO `user:` directive:** the
image's `Config.User` is empty (probe 2026-11-08: `podman image inspect
docker.io/stirlingtools/stirling-pdf:3.3.0 --format '{{.Config.User}}'`
→ empty) and the s6 entrypoint **must start as root**: with
`user: "1000:1000"` it dies crash-looping on `ln: failed to create
symbolic link '/usr/local/bin/diagnostics': Permission denied` (observed
2026-11-08, first start). The entrypoint writes `/usr/local/bin` symlinks
and chowns the app dirs as root, then setuid's the Java app to
`PUID`/`PGID` (image ENV default 1000, pinned in `compose.yaml`). Under
rootless Podman container root maps to host `chef` (jellyfin mapping);
the app process runs as uid 1000 = subuid range — chown `data/` once
before first start (`podman unshare chown -R 1000:1000 data`, wanderer
ritual).

Secrets: `stirling-pdf/.env.secret` (gitignored, 0600, provisioned by
`provision-stirling-pdf-secrets.sh` from Bitwarden) —
`SECURITY_INITIALLOGIN_USERNAME/PASSWORD` preset the first admin (the
upstream default `admin`/`stirling` must never survive; the keys are
**ignored once users exist**, so set them before the first start) and
`SECURITY_OAUTH2_CLIENTSECRET` (the RAW OIDC client secret; the argon2
digest lives in `authelia/.env.secret` — same Bitwarden item
`authelia-oidc-stirling-pdf-secret`).

Data that cannot be rebuilt:

| Path | Content |
| --- | --- |
| `stirling-pdf/data/configs/` | `settings.yml`, **built-in user DB**, nightly DB backups, generated keys |
| `stirling-pdf/data/storage/` | user-saved files (app "saved files" feature, on by default) |

`data/logs` is rebuildable. Covered by `backup-stirling-pdf-data.sh` (see
[operations.md](operations.md), "Stirling PDF data backups"); run it right
after admin/account setup and **before every image bump** — DB migrations
are forward-only.

Non-secret settings live in `compose.yaml` as env (every env key maps to a
`settings.yml` key): `SYSTEM_ENABLEANALYTICS=false` kills the PostHog/Scarf
telemetry; `SYSTEM_BACKENDURL`/`SYSTEM_FRONTENDURL` must match the public
URL. Memory limit **4g** (upstream recommendation): the JVM heap defaults to
~25% of the limit, and the Office-Convert (Stirling Office Convert, replaced
LibreOffice in 3.5.0) /OCR subprocesses run **outside** the JVM — watch for
OOM-kills on large scans and raise the limit if needed. 3.5.0 breaking notes
(upstream release notes): PDF→`.doc` output removed, `.wpd/.wps/.lwp/.abw/.hwp/.xps`
no longer accepted, `groupsToRemove` entries for the removed tools (LibreOffice,
Calibre, Weasyprint, OpenCV) are no-ops — none of these apply to our config.
Free plan: 5 users max, OIDC on every plan.

### First run

The steps below run in the service checkout — on the server that is the
`~/src/homebase` clone.

1. Probe + dirs + chown (the `caddy-proxy` network must exist —
   `../caddy/ensure_proxy_network.sh`):

```bash
cd stirling-pdf
podman pull docker.io/stirlingtools/stirling-pdf:3.3.0
podman image inspect docker.io/stirlingtools/stirling-pdf:3.3.0 --format '{{.Config.User}}'  # probed 2026-11-08: empty (root) — see the uid note above
free -h  # probed 2026-11-08: 15 GiB total, ~13 GiB available — 4g limit has headroom
mkdir -p data/configs data/logs data/customFiles data/pipeline data/storage data/tessdata
podman unshare chown -R 1000:1000 data
```

2. Provision secrets (Bitwarden unlocked). The OIDC client must exist in
   Authelia **before** Stirling starts (issuer discovery at startup):
   re-run `../authelia/provision-authelia-secrets.sh` (writes
   `STIRLING_OIDC_CLIENT_SECRET_HASH`), then **`podman-compose up -d
   --force-recreate`** in `authelia/` (new `.env.secret` key — a unit
   restart does NOT re-read env), verify the portal is healthy, then:

```bash
cd ../stirling-pdf && ./provision-stirling-pdf-secrets.sh
```

3. Start and verify:

```bash
podman-compose up -d
podman exec stirling-pdf_stirling-pdf_1 curl -fsS http://localhost:8080/api/v1/info/status  # JSON (no sign-in endpoint)
podman healthcheck run stirling-pdf_stirling-pdf_1                                          # exit 0
podman exec stirling-pdf_stirling-pdf_1 ls /usr/share/tessdata  # probe: see the tessdata note below
```

4. Caddy last: validate + restart `podman-compose@caddy`. Verify:

```bash
curl -k https://stirling.sseifried.link  # -> 302 to /login (SSO auto-login -> Authelia portal)
```

5. Browser: open `https://stirling.sseifried.link` → Authelia portal (2FA)
   → lands in Stirling, account `sseifried` auto-created. Break-glass:
   `/login?all` → `admin` / Bitwarden `stirling-pdf-admin-password`; as
   admin, promote `sseifried` to **Admin** (Settings → Workspace → Users).

6. Deploy with the shared pattern above (unit: `podman-compose@stirling-pdf`):

```bash
podman-compose systemd
systemctl --user enable --now podman-compose@stirling-pdf
```

7. Back up right after account setup (configs/ now holds keys + user DB):
   `./backup-stirling-pdf-data.sh`.

8. Homepage: the card appears; restart `podman-compose@homepage` (config is
   bind-mounted).

**tessdata probe:** if `ls /usr/share/tessdata` is empty and OCR fails,
drop the `./data/tessdata:/usr/share/tessdata` bind — the mount can hide
the image's bundled `eng.traineddata`. Add `deu.traineddata` to that dir
for German OCR.

### Upgrade procedure

Pin the tag in `compose.yaml`; `./backup-stirling-pdf-data.sh` **before
every bump** (DB migrations are forward-only); `podman-compose pull` + unit
restart.

### Troubleshooting

- **ssoAutoLogin × loginMethod contradiction:** the upstream OAuth-SSO docs
  say auto-login redirects **only when `loginMethod` is `oauth2`/`saml2`**,
  while the v3.3.0 release notes say it works with password login enabled.
  The stack ships `loginMethod=all` + `ssoAutoLogin=true` and step 4 expects
  `302 → Authelia`. If it returns a 200 login page instead: set
  `SECURITY_LOGINMETHOD=oauth2` and **verify `/login?all` still reaches the
  password form** (release notes promise it) before accepting — never "fix"
  the missing redirect by removing the break-glass form.
- **Spring↔Authelia quirks:** if the callback 400s on PKCE, drop
  `require_pkce` from the client; if a claim is null ("Attribute value for
  … cannot be null"), set `SECURITY_OAUTH2_DEBUGLOGGING=true` once, inspect
  the claims, pick a present `useAsUsername`, turn it off.
  `preferred_username` arrives via Authelia's UserInfo endpoint (Spring
  merges it) — no `claims_policy` needed.
- **Issuer down at Stirling startup** → startup issuer error/crash-loop;
  `restart: unless-stopped` self-heals once authelia is up
  (authelia-before-stirling ordering, same as walled apps).
- **`SECURITY_INITIALLOGIN_*` are ignored once users exist** — set them
  before the first start.
- **API-key clients work** (proves no wall): create a key in Settings,
  `curl -H "X-API-Key: …" -F "file=@x.pdf" https://stirling.sseifried.link/api/v1/...`.

## BookOrbit (Reading Space)

Self-hosted reading space ([BookOrbit](https://bookorbit.app),
[repo](https://github.com/bookorbit/bookorbit), AGPL-3.0) — ebooks,
audiobooks, comics, PDFs. Compose file: `bookorbit/compose.yaml`. Unit:
`podman-compose@bookorbit` (shared pattern above).

**No Authelia wall, on purpose:** OPDS/KOReader/Kobo clients send their own
credentials per request (feed auth, device tokens) and can never pass a
`forward_auth` cookie wall — BookOrbit's own
[auth-proxies docs](https://bookorbit.app/auth-proxies/) document the
failure (jellyfin/stirling doctrine). BookOrbit is a **native
Authelia OIDC client** (stirling/HA pattern, see "BookOrbit SSO" below) —
the app's own login gates access. Exposure is LAN/VPN-only via AdGuard
split DNS; `*.sseifried.link` is already covered by the existing wildcard
rewrite, so AdGuard needs **no change**. `bookorbit.sseifried.link` is
absent from `cloudflared/config.yml` — **never add it** (same doctrine as
cockpit/adguard/homepage/homeassistant/jellyfin/stirling-pdf).

**Topology:** `app` + `postgres`; only `app` joins `caddy-proxy` (alias
`bookorbit`, container port 3000), postgres stays on the internal
`bookorbit-internal` network. No host ports — served by Caddy at
`https://bookorbit.sseifried.link`. podman-compose names:
`bookorbit_app_1`, `bookorbit_postgres_1`. podman-compose ignores
`depends_on: condition: service_healthy` (start ordering only) — on first
start the app may crash-loop ~30s until postgres answers;
`restart: unless-stopped` self-heals (authelia/openldap precedent).

**Root entrypoint, app drops to uid 1000 — NO `user:` directive:** the app
entrypoint starts as root (`BOOKORBIT_FIX_PERMISSIONS=true`, pinned
explicitly — upstream default) and repairs `/data` ownership to PUID/PGID
1000 at startup (caps `CHOWN`/`DAC_OVERRIDE`/`FOWNER`/`SETGID`/`SETUID`),
then drops to uid 1000. `read_only: true` rootfs + tmpfs `/tmp` (upstream
posture): if the app needs to write outside `/data` and `/tmp` (watch the
first-start logs for EACCES/EROFS), drop `read_only` and **record the
deviation here** (what failed, which path, why the drop is required) — not
an undocumented compose edit.

Secrets: `bookorbit/.env.secret` (gitignored, 0600, provisioned by
`provision-bookorbit-secrets.sh` from Bitwarden):

| Key | Bitwarden item | Notes |
| --- | --- | --- |
| `POSTGRES_PASSWORD` | `bookorbit-postgres-password` | rotation needs `ALTER USER` in the running DB — the image applies the password only at first init of an empty data dir |
| `JWT_SECRET` | `bookorbit-jwt-secret` | rotation invalidates all sessions (everyone logged out) |
| `SETUP_BOOTSTRAP_TOKEN` | `bookorbit-setup-token` | gates the one-time setup wizard — keep it in Bitwarden after first use |

Data that cannot be rebuilt:

| Path | Content |
| --- | --- |
| `bookorbit/data/postgres/` | pgvector DB: users, libraries, reading progress, highlights, OIDC links |
| `bookorbit/data/app/` | covers, Book Dock staging, derived data (partially rebuildable via rescan) |

Covered by `backup-bookorbit-data.sh` (see
[operations.md](operations.md), "BookOrbit data backups"); run it right
after setup and **before every image bump** — DB migrations are
forward-only. The `/srv/books` library is NOT in this archive (same as
jellyfin media/) — it is covered by the one-way rclone mirror to the
Storage Share (`bookorbit-books-sync.timer`, "Books volume" below).

### Ownership

- `/srv/books` (the library master, "Books volume" below) must be
  writable by container uid 1000 (uploads/Book Dock finalize):
  `sudo mkdir -p /srv/books && sudo chown chef:chef /srv/books`, then
  `podman unshare chown 1000:1000 /srv/books` (wanderer ritual).
- `data/app` is **auto-repaired** at every start by
  `BOOKORBIT_FIX_PERMISSIONS` — no chown ritual needed.
- `data/postgres` is chef-owned: the postgres image runs as root and
  rootless Podman maps container root to host `chef` (jellyfin mapping) —
  no chown.

### First run

The steps below run in the service checkout — on the server that is the
`~/src/homebase` clone.

1. **Authelia first** (the OIDC client must exist before BookOrbit's
   provider test): re-run `../authelia/provision-authelia-secrets.sh`
   (writes `BOOKORBIT_OIDC_CLIENT_SECRET_HASH`; save a generated
   `authelia-oidc-bookorbit-secret` to Bitwarden), validate the config
   offline, then **`podman-compose up -d --force-recreate`** in
   `authelia/` (new `.env.secret` key — a unit restart does NOT re-read
   env), verify the portal is healthy. If validation rejects the
   `bookorbit://oauth2-callback` custom scheme, DROP that redirect URI
   (iOS app out of scope) and re-validate — never skip validation.
2. Dirs + books chown (the `caddy-proxy` network must exist —
   `../caddy/ensure_proxy_network.sh`):

```bash
cd bookorbit
mkdir -p data/app data/postgres
sudo mkdir -p /srv/books && sudo chown chef:chef /srv/books
podman unshare chown 1000:1000 /srv/books
```

3. Provision secrets (Bitwarden unlocked):

```bash
./provision-bookorbit-secrets.sh
```

4. Start and verify (expect ~30s app crash-loop until postgres is healthy):

```bash
podman-compose up -d
podman healthcheck run bookorbit_postgres_1                      # exit 0
podman exec bookorbit_app_1 sh -c 'command -v curl wget'         # probe: fills the compose.yaml healthcheck note
```

5. App image probe (done 2026-11-12, first start): the image ships busybox
   `wget`, **no curl**; `/api/health` 404s, `/` is 200. Healthcheck added to
   `compose.yaml` (`CMD-SHELL wget -q -O /dev/null http://127.0.0.1:3000/` —
   127.0.0.1, not `localhost`: the app listens IPv4-only and busybox wget
   resolves `::1` first → connection refused).
6. Caddy last: validate + restart `podman-compose@caddy`. Verify:

```bash
curl -k https://bookorbit.sseifried.link              # -> app HTML (200)
curl -kI https://bookorbit.sseifried.link/api/v1/opds # -> 401 + www-authenticate (device auth reaches the app — proves no wall; BookOrbit's own verification recipe)
```

7. Browser: open `https://bookorbit.sseifried.link` → setup wizard → paste
   `SETUP_BOOTSTRAP_TOKEN` (read from `.env.secret` on the server, never
   print) → create admin.
8. OIDC provider (in-app): Settings → OIDC/SSO → Add Provider — slug
   `authelia`, issuer `https://authelia.sseifried.link`, client ID
   `bookorbit`, client secret = RAW value (Bitwarden
   `authelia-oidc-bookorbit-secret`), scopes `openid profile email` →
   **Test** must show Connected → enable **Auto-provision users** +
   **Allow local account linking** → save.
9. Link + verify SSO: log out → login via the Authelia button → the admin
   account is linked by `preferred_username` (`sseifried`) → one portal
   login end-to-end. Keep the password as break-glass.
10. Library: create a library pointing at `/books` (picker root is
    `/books`); with the seeded `/srv/books` ("Books volume" below) the
    scan finds the migrated library (81 books, 2026-12-08); set format
    priority EPUB > PDF > AZW3 > MOBI.
11. Deploy with the shared pattern above (unit: `podman-compose@bookorbit`)
    and back up (the DB now holds users + OIDC links):

```bash
podman-compose systemd
systemctl --user enable --now podman-compose@bookorbit
./backup-bookorbit-data.sh
```

12. Homepage: the card appears; restart `podman-compose@homepage` (config
    is bind-mounted).

### BookOrbit SSO (Authelia OIDC)

BookOrbit is a native Authelia OIDC client — the provider is configured
**in-app** (Settings → OIDC/SSO), like Wanderer's PocketBase UI: the RAW
client secret is pasted into the app, never stored in env. The `bookorbit`
client is registered in `authelia/config/configuration.yml` (confidential
+ PKCE S256, `authorization_policy: two_factor`, argon2 digest from
`authelia/.env.secret` via the template filter,
`BOOKORBIT_OIDC_CLIENT_SECRET_HASH`). Redirect URIs:
`https://bookorbit.sseifried.link/oauth2-callback` (browser) +
`bookorbit://oauth2-callback` (custom scheme for the BookOrbit iOS app's
in-app OIDC login — exact per docs, do not modify; drop it if Authelia's
config validator rejects the scheme). `OIDC_ALLOW_LOCAL_ISSUERS=true` is
required: the issuer (`authelia.sseifried.link`) resolves to the LAN IP
from the server and the app's discovery refuses private addresses without
the flag (the app reaches :443 through the firewalld-opened port, stirling
precedent). Auto-provision creates accounts on first login; **Allow local
account linking** links the OIDC identity to the existing local admin by
`preferred_username` (`sseifried`). OIDC-only login (user decision 2026-11-19):
`DISABLE_LOCAL_AUTH=true` in `compose.yaml` removes and rejects password
sign-in (login form gone; registration, password changes and resets rejected).
**Precondition (upstream-enforced):** BookOrbit refuses to start without an
active **superuser** linked to an enabled provider — administrator-by-permission
is not enough — so verify the linked superuser before enabling, else the
container crash-loops. **Probes required after enabling:** OPDS feed fetch with
credentials, KOReader sync, Kobo sync — upstream rejects password login
server-side, so if any client authenticates with the account password it
breaks (the app's dedicated KOReader/Kobo credentials are the expected path).
Recovery: flip to `"false"` + force-recreate (returns for accounts that still
have a local password). No `access_control` rule:
rules apply only to walled (forward-auth) apps.

Troubleshooting:

- **Token endpoint method:** if the token exchange fails, read the
  **Authelia log** for the method-mismatch line (cloudflare-access
  precedent: "request … using 'client_secret_basic', client configured for
  'client_secret_post'") and pin the observed
  `token_endpoint_auth_method` — not trial-and-error UI clicks.
- **Claims delivery:** Authelia 4.39's minimal ID token carries no email
  (the cloudflare-access client needed a `claims_policy` for exactly this
  — the `configuration.yml` claims_policies block). If the BookOrbit OIDC
  login fails with null claims ("Your account has not been set up" /
  missing email), add a `claims_policy` for the `bookorbit` client putting
  `email`, `email_verified`, `preferred_username` in the ID token
  (cloudflare-access precedent) — verify with BookOrbit's **Preview
  Claims** button before and after.

### Books volume (implemented 2026-12-08)

The library master is **`/srv/books` on the VM root disk** (ext4) —
`compose.yaml` binds `/srv/books:/books` rw. Writable libraries MUST be
local: upstream `docs/STORAGE.md` declares writable network/FUSE mounts
unsupported (metadata/cover write-back + Book Dock finalize need atomic
renames + locking). This unlocks uploads, Book Dock auto-file and file
write-back; the library is NOT read-only-flagged, File updates stay on.

The Storage Share `Sync/Books` folder is a **one-way rclone mirror
replica** (offsite copy): `bookorbit/sync-books-to-share.sh` +
`bookorbit-books-sync.{service,timer}` (hourly, `Persistent=true`,
manual: `systemctl --user start bookorbit-books-sync.service`).
The mirror is **filtered to book formats** (epub/pdf/mobi/azw3/azw/fb2/
kepub/cbz/cbr/djvu **+ zip** since the 2026-12-11 restructure,
case-insensitive): extra files on the Share (magazine jpg covers,
video-course docx, archives the user keeps there) are invisible to the
mirror — never transferred, never deleted. **Zips ARE mirrored** (the
code/tool supplements are co-located in the book dirs), so Share-side
zips the server lacks are deleted by the mirror. Adding
books: drop them into Share `Sync/Books` (book formats), then pull
once: `rclone copy books:Sync/Books /srv/books` with the same filter
(timer push is server→Share only), then rescan in-app. The
`books:` remote comes from `RCLONE_CONFIG_BOOKS_*` in
`bookorbit/.env.secret` (Bitwarden `nextcloud-books-app-token`, the
PERSONAL user — the backup DAV user cannot read personal files).
`books_sync.prom` feeds `BooksSyncStale/Critical` + `BooksSyncFailed`
(`monitoring/vmalert/rules/books.yml`).

Rules that come with this topology:

- **The Share copy is server-owned.** `rclone sync` is a mirror —
  server-side deletions propagate (Nextcloud trashbin/versions are the
  recovery net; retention recorded in operations.md). The PC's Nextcloud
  client MUST selective-sync-exclude `Sync/Books` (and the retired
  `Sync/Calibre`) — PC edits would be clobbered by the next push.
  The mirror is the **only off-host copy** — `/srv/books` is not in
  the restic pipeline; risk accepted 2026-12-12 (content is
  re-downloadable; details in docs/operations.md "Backup risk").
- **Calibre is decommissioned** (user decision 2026-12-08): the
  historical library was migrated by `bookorbit/tools/restructure-calibre-library.sh`
  (PC, reads `metadata.db` directly, no Calibre app; dry-run first) into
  the plain `Author/Title/Title - Author.<ext>` tree; `metadata.db` +
  `.calnotes` live on in `calibre-archive-<YYYY-MM>.zip` on the Share.
- **In-app delete: partially probed (2026-12-12):** the in-app cleanup
  tool removed 64 stale records (paths gone after the restructure) and
  the file count stayed at 1200 — deleting records whose files are
  already missing is file-safe. Deleting records that point at LIVE
  files remains unprobed upstream (STORAGE.md documents read-only
  libraries only) — do NOT rely on in-app delete to remove files from
  disk.
- **Library layout (dedup + restructure, user decisions 2026-12-11,
  tool `bookorbit/tools/dedup-restructure-library.sh`, dry-run first):**
  one `Author/Title/Title - Author.<ext>` tree for all books (bundle
   books get their names from EPUB OPF metadata; undecidable files land
   in `Unsorted/` for a manual pass — never guessed; the queue is
   mapped with `bookorbit/tools/suggest-unsorted-moves.sh`, dry-run CSV
   first, `--apply` for the confident subset — see docs/operations.md
   "Unsorted queue"); magazines under
  `Magazines/<mag>/<year>/`, comics under `Comics/`; **format policy:
  EPUB + PDF per book** (best remaining format if a book has neither;
  `.prc`/`.docx` dropped — BookOrbit cannot display them); zip
  supplements co-located in the book dir; **bundle membership is a
  BookOrbit tag, not a folder** (`collection-tags.csv` from the tool);
  video courses live on the Share in `Sync/Courses/` (outside the
  mirror, user-owned; the PC client should exclude it too). Set the
  library format priority EPUB > PDF > AZW3 > MOBI.
- Not on `/srv/cache` (doctrine: rebuildable caches only — this is
  master data). Not in the checkout (the old `./books` placeholder is
  removed).

### Upgrade procedure

Pin the app tag in `compose.yaml` (ghcr tags have no `v` prefix);
`./backup-bookorbit-data.sh` **before every bump** (DB migrations are
forward-only); `podman-compose pull` + unit restart.
`pgvector/pgvector:pg18` is a **rolling major tag** — no finer pin exists
upstream; a PG major bump refuses to open an old data dir (upstream
documents the dump/restore path; staying on pg18 is fine).

## Monitoring (VictoriaMetrics + Grafana + Alertmanager)

GitOps observability stack — endpoint uptime/latency probes, host + container
metrics, alert rules, dashboards — **replaces Uptime Kuma + Beszel** (retired
2026-11: their config lives in a SQLite/PocketBase DB with no config-file model,
so it cannot be git-versioned; every monitoring definition here is a YAML/JSON
file in `monitoring/`, hot-reloaded). Compose file: `monitoring/compose.yaml`.
Unit: `podman-compose@monitoring` (shared pattern).

**Components (one pod, all on `caddy-proxy`, no published ports):**
`victoriametrics` (TSDB + Prometheus-compatible scraper, alias `victoriametrics`,
port 8428, `-promscrape.config=vm/promscrape.yml`, 12-month retention),
`vmalert` (evaluates `vmalert/rules/*.yml` → Alertmanager, alias `vmalert`, 8880),
`grafana` (dashboards from `grafana/provisioning/` + `grafana/dashboards/`, alias
`grafana`, 3000), `alertmanager` (routing + Telegram receiver, alias
`alertmanager`, 9093), `blackbox-exporter` (endpoint probes, alias `blackbox`,
9115 — internal-only, no UI), `ipmi-exporter` (Supermicro BMC sensors via IPMI
LANplus, alias `ipmi-exporter`, 9290 — internal-only; docker.io image
**bundling the FreeIPMI suite** — the static binary needs those host packages,
the container does not; remote lanplus scraping needs no root).

**Host processes (systemd user units — the beszel-agent model, the clean rootless
answer for `/proc` + the podman socket):** `node_exporter` (host CPU/RAM/disk/net;
a plain process as `chef` reading `/proc` directly — a rootless container cannot
mount it; installed by `monitoring/install-node-exporter.sh`, unit
`systemd/user/node-exporter.service`, scraped by VM as
`host.containers.internal:9100` — caddy-proxy cannot resolve `homebase` and the
LAN IP lands in the firewalld public zone, so the gateway address is the working
target). The unit runs `--collector.systemd` →
`node_systemd_unit_state` / `node_systemd_system_running`; the collector dials
the **system** bus, so the unit sets `DBUS_SYSTEM_BUS_ADDRESS=unix:path=%t/bus`
to point it at the **user** bus (rootless) and read the user manager's units →
alerts `monitoring/vmalert/rules/system.yml` (SystemdUnitFailed,
SystemdUserManagerDegraded — the rustdesk 2026-11-22 incident sat `failed`
for 5 days with no alert). `podman-stats-export.{service,timer}` runs
`monitoring/export-podman-stats.sh` (`podman stats --no-stream` → node_exporter's
textfile collector) every minute. `fritzbox-stats-export.{service,timer}` runs
`monitoring/export-fritzbox-stats.sh` (UPnP/IGD SOAP to the FRITZ!Box
`:49000` — **unauthenticated**, the same surface Homepage's `fritzbox` widget
uses, verified 2026-11-15; no TR-064 user, no credentials → `fritzbox_*`
metrics to the same textfile dir) every 60s (the Fritzbox web server throttles
rapid SOAP). `truenas-stats-export.{service,timer}` runs
`monitoring/export-truenas-stats.sh` (JSON-RPC 2.0 over WebSocket —
`pool.query` + `disk.temperatures` with the READONLY key; the 25.x graphite
stream carries neither pool state nor disk temps — → `truenas_pool_status` +
`truenas_disk_temperature_celsius` to the same textfile dir) every 60s.
`backup/export-backup-stats.sh` writes `backup.prom` to the same textfile dir
(per-service `backup_last_success_timestamp_seconds`, `backup_last_run_success`,
`backup_verify_last_success_timestamp_seconds`, `restic_repo_size_bytes` from
the cached `restic stats`, `nextcloud_quota_*` via the OCS `cloud/user`
endpoint — WebDAV PROPFIND has no quota properties on Storage Share) — NOT on a
timer: it is written by `backup-all.service` / `backup-verify.service` (the
quota probe crosses the WAN and restic must never run per scrape); alerts
`monitoring/vmalert/rules/backup.yml`.
**Container stats via podman-exporter are NOT
used:** the server's egress to the ghcr.io token endpoint is 403-blocked (probed
2026-11-15) and podman's built-in metrics endpoint does not initialize on podman
5.4.2 (`metrics_enabled` not honored — probed 2026-11-15); the textfile path is
the working, gitops-native, rootless answer.

**Authelia:** Grafana is a **native OIDC client** (the beszel/jellyfin/stirling
pattern — `generic_oauth`, client `grafana`, redirect
`https://grafana.sseifried.link/login/generic_oauth`, `client_secret_basic`,
`use_pkce` on (Authelia enforces PKCE — Grafana sends no `code_challenge`
without it), scopes `openid profile email groups`, role mapping
`contains(groups, 'homebase-admins') && 'Admin' || 'Viewer'` — the `grafana`
claims_policy hydrates `groups` into the **ID token** (4.39's minimal ID token
has scope claims only on UserInfo; Grafana's JMESPath reads the ID token, so
without the policy the login lands as org Viewer — observed 2026-11-15);
**no wall**, and OIDC-only login (user decision 2026-11-19):
`GF_AUTH_DISABLE_LOGIN_FORM=true` + `GF_AUTH_DISABLE_SIGNUP_MENU=true` hide the
password form and sign-up UI — Authelia is the only login. Break-glass: flip the
flag to `"false"` + `podman-compose up -d --force-recreate grafana`, log in with
the Bitwarden `grafana-admin-password` (stays in Bitwarden, the env value only
creates the initial admin); last resort `podman exec monitoring_grafana_1
grafana cli admin reset-admin-password <new>`. VictoriaMetrics (`metrics.sseifried.link`) and
Alertmanager (`alerts.sseifried.link`) have **no OIDC** → `forward_auth` wall
(`two_factor`, `group:homebase-admins`, the AdGuard pattern). `metrics.`,
`grafana.`, `alerts.` are absent from `cloudflared/config.yml` — **never add
them** (admin-tool doctrine). The anonymous public dashboards get their **own**
public hostname, `dash.sseifried.link` (user decision 2026-12-12; **internet
path Authelia-walled 2026-12-16** — see "Public dashboards" below and the
[Cloudflare Tunnel](#cloudflare-tunnel-cloudflared) ingress allowlist
doctrine). `status.sseifried.link` (Kuma) is **removed** from
Caddy and Authelia.

**Public dashboards — read-only frontend (user decision 2026-11-28):**
`GF_DASHBOARDS_PUBLIC_DASHBOARDS_ENABLED=true` (compose env — env change ⇒
`podman-compose up -d --force-recreate grafana`, not a unit restart) enables
per-dashboard **login-free read-only share links**
`https://dash.sseifried.link/public-dashboards/<token>`. Anonymous access
stays **disabled** — the main instance remains Authelia-OIDC-only; the public
route needs no Grafana auth change. **Internet-exposed since
2026-12-12 (user decision), on a dedicated hostname; internet path
Authelia-walled since 2026-12-16 (user decision — reverses the 2026-12-12
login-free property from the internet):**
`dash.sseifried.link` is in `cloudflared/config.yml` **path-scoped** to
`^/public-dashboards/.*$` (viewer pages), `^/public/.*$` (SPA assets) and
`^/api/public/.*$` (the anonymous data route) — no Access app on those paths;
a `\.\.` traversal-deny rule goes
first (no Access ⇒ no cloudflared dot-segment normalization), and every other
path 404s at the edge — **except `^/$`**, which reaches Caddy solely to 302
to the Overview public dashboard (the household entry URL; 302 not 301 —
recreating an entry mints a new UUID). The tunnel ingresses to
`https://caddy:8443` — the **tunnel-only wall listener** (the wanderer
pattern: `forward_auth`, `two_factor`/`group:homebase-admins`, an Authelia
ACL rule for `dash.sseifried.link`; not published on the host, so only
cloudflared can reach it). The LAN `:443` site has **no wall** (AdGuard
split DNS → Caddy direct) and stays anonymous + path-scoped: from the
internet the capability URLs need an Authelia session, from the LAN they
don't. `grafana.sseifried.link` (the admin
UI) stays **LAN/VPN-only, absent from the tunnel, no public DNS record** —
the separate hostname keeps the admin origin out of the public blast radius
(cookie/origin isolation, one-record revocation). Published:
**Homebase Overview** (the household entry URL), Homebase
Network and **Homebase Proxmox** (added 2026-12-04). Each carries a **nav bar**
(title-less text panel, id 900,
`gridPos y=0`, markdown links: Overview · Network · Proxmox — append `?kiosk` to any
public URL for a chrome-less TV view. The **Homepage** `services.yaml`
**Dashboards** card links the public entry URL (direction: Homepage → public
dashboards; the nav bars do **not** link back — Homepage is not anonymous, it
307s to its own `/auth/signin`); link panels render an error badge in
public views, text panels work; a panel **title** renders as a header strip of
inconsistent height, so the nav panel stays title-less; the portal dashboard
was retired 2026-11-28 — with the nav bar on every dashboard it was a
redundant hop). The nav bar must be
**last in the `panels` array**: a text panel preceding
data panels in array order kills every data-panel query in public views (No
data, no request reaches the server; gridPos — not array order — drives
layout). Access tokens are **UUIDs** (Grafana 13
enforces `uuid.Parse`-valid tokens — custom slugs were removed from UI and API;
the UI auto-generates, Share → Public dashboard). The three current tokens are
hardcoded in all three dashboards' nav bars — **capability URLs**: the UUID is
a bearer credential (anyone holding it reads that dashboard without a Grafana
login), and since 2026-12-12 they are internet-reachable on
`dash.sseifried.link` — keep them unlisted (do not publish); since 2026-12-16
the internet path additionally requires an Authelia session (the wall), so the
bearer property only holds from the LAN. Note: Grafana's own Share dialog generates
`grafana.` links (`GF_SERVER_ROOT_URL`) — those are **not** public; always use
the hardcoded `dash.` links. `dig +short dash.sseifried.link @1.1.1.1` → the
tunnel CNAME; `grafana.` is NXDOMAIN again (its CNAME deleted 2026-12-12).
**Recreating a public entry mints a new UUID ⇒ update
the nav links in all three dashboards, the Homepage Dashboards card href,
**and — for Overview only — the `dash./` root redirect in
`caddy/Caddyfile`** (the 302 target hardcodes the Overview token).** In public views the **panels array order is
row membership**: panels after a `row` panel render inside that row group —
which is why the nav (array-last, required for the query pipeline) landed
inside the Backups row. The Backups row is therefore a **text header** (id
901, `gridPos y=23`) and all text panels (header, nav) sit **after every data
panel** in the array (a text panel preceding data panels kills their queries).
`timeSelectionEnabled` must stay **false** (v13.3.1 bug: with
time selection on, the browser's epoch-millis range is rejected by the public
query validation — every panel 400s `invalidTimeRange` → "No data"; the
dashboard's own time default applies). REST API (camelCase DTO — `accessToken`/
`isEnabled`/`timeSelectionEnabled`/`share:"public"`): create `POST
/api/dashboards/uid/<uid>/public-dashboards`, update `PATCH
.../public-dashboards/<entryUid>`, delete `DELETE .../<entryUid>`; the
anonymous data route is `GET /api/public/dashboards/<token>/` (v13; the old
`/api/dashboards/public-dashboards/<token>` is gone). The entries (tokens +
settings) live in the **sqlite DB**, not git — covered by
`backup-grafana-data.sh`; run it after (re-)creating them.

**Healthchecks:** grafana (Alpine `wget`) / alertmanager + blackbox (busybox)
ship a shell → in-container healthcheck OK. victoriametrics + vmalert ship
**distroless** images (no `/bin/sh`) → **no** container healthcheck (the
podman-compose CMD-array→CMD-SHELL trap, beszel/rustdesk/cloudflared precedent);
liveness = systemd unit + the `up` scrape.

**Runs as root, on purpose (no `user:` directive):** every image's `Config.User`
is empty → rootless Podman maps container root to host `chef`
(jellyfin/uptime-kuma mapping) → `data/` is host-user-owned, **no
`podman unshare chown` ritual**. Probe at first start:
`podman image inspect <image> --format '{{.Config.User}}'`.
**Exception: grafana** — the image's own `Config.User` is `472:472`, so the
runtime dirs it creates (`data/grafana/{csv,png,pdf}`) are mapped-subuid-owned
and mode-restricted against `chef`; a plain `tar` cannot read them (observed
2026-11-22) — `backup-grafana-data.sh` archives via `podman unshare tar`
(stirling pattern).

**Secrets** (`monitoring/.env.secret`, gitignored, 0600 —
`provision-monitoring-secrets.sh` from Bitwarden): `GF_SECURITY_ADMIN_PASSWORD`
(Bitwarden `grafana-admin-password`, break-glass),
`GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET` (RAW hex from Bitwarden
`authelia-oidc-grafana-secret` — the Authelia client digest
`GRAFANA_OIDC_CLIENT_SECRET_HASH` is provisioned by
`authelia/provision-authelia-secrets.sh`), `TELEGRAM_BOT_TOKEN` (Bitwarden
`telegram-bot-token`). The Telegram bot token is consumed by Alertmanager as a
**file** (`alertmanager/bot_token`, gitignored, 0600, rendered by
`provision-monitoring-secrets.sh`) via `bot_token_file` — Alertmanager does NOT
expand `$(VAR)` in config string/secret fields (probed v0.35.0 2026-11-18;
upstream issue #2917 is open), so a `$(TELEGRAM_BOT_TOKEN)` in the config is
sent literally and the request path `/bot$(TELEGRAM_BOT_TOKEN)/sendMessage`
404s. The Telegram **chat id** is not a secret and lives as a
literal in `alertmanager/alertmanager.yml` (amtool cannot validate an
env-expanded int64) — `provision-monitoring-secrets.sh` prints it from Bitwarden
`telegram-chat-id`. victoriametrics/vmalert/blackbox/ipmi-exporter have **no
env_file** (config is files; CI needs no stub for them). The script also
renders two **file-based** secrets (gitignored, 0600; templates tracked):
`ipmi/ipmi.yml` (BMC auth from Bitwarden `bmc-ipmi` username+password —
ipmi-exporter has no env expansion, so the auth lives in the rendered file)
and `vm/secrets/truenas-api-key` (Bitwarden `truenas-api-key`, bearer for the
TrueNAS scrape via `authorization.credentials_file` — VM re-reads the file,
key rotation needs no restart). New `.env.secret` keys
need `podman-compose up -d --force-recreate`, not a unit restart.

Data that cannot be rebuilt: `monitoring/data/grafana/` (sqlite: users, API keys,
dashboard edits beyond the provisioned files, public-dashboard entries/tokens) —
covered by
`monitoring/backup-grafana-data.sh` (see [operations.md](operations.md),
"Grafana data backups"); `monitoring/data/alertmanager/` (silences — ephemeral,
not backed up); `monitoring/data/victoriametrics/` (the TSDB — the metric
history; rebuildable only from future scrapes, so back it up if history matters).
Dashboards, datasources, scrape targets, probe modules, alert rules and routing
are **git** (the gitops source of truth) — not data.

### First run

The steps below run in the service checkout — on the server that is the
`~/src/homebase` clone.

1. **Authelia first** (the OIDC client must exist before Grafana's provider
   test): re-run `../authelia/provision-authelia-secrets.sh` (writes
   `GRAFANA_OIDC_CLIENT_SECRET_HASH`; save a generated
   `authelia-oidc-grafana-secret` to Bitwarden), validate the config offline,
   then **`podman-compose up -d --force-recreate`** in `authelia/` (new
   `.env.secret` key — a unit restart does NOT re-read env), verify the portal
   is healthy.

2. Secrets + dirs (the `caddy-proxy` network must exist —
   `../caddy/ensure_proxy_network.sh`):

```bash
cd monitoring
./provision-monitoring-secrets.sh        # Bitwarden -> .env.secret (0600)
mkdir -p data/victoriametrics data/grafana data/alertmanager
```

3. Start and verify:

```bash
podman-compose up -d
podman healthcheck run monitoring_grafana_1        # exit 0
podman healthcheck run monitoring_alertmanager_1   # exit 0
podman healthcheck run monitoring_blackbox-exporter_1   # exit 0
curl -s http://victoriametrics:8428/health         # VM OK (from a caddy-proxy shell)
```

4. Host processes:

```bash
./install-node-exporter.sh               # pinned node_exporter binary
../systemd/install-user-units.sh         # symlinks node-exporter + podman-stats-export + fritzbox-stats-export
systemctl --user enable --now node-exporter
systemctl --user enable --now podman-stats-export.timer
systemctl --user enable --now fritzbox-stats-export.timer
systemctl --user enable --now prune-orphaned-healthchecks.timer
systemctl --user enable --now podman-container-watchdog.timer
curl -s localhost:9100/metrics | grep homebase_podman   # textfile stats present
curl -s localhost:9100/metrics | grep fritzbox_         # Fritzbox WAN metrics present
```

5. Caddy last: validate + restart `podman-compose@caddy`. Verify:

```bash
curl -k https://metrics.sseifried.link   # 302 -> authelia (the wall)
curl -k https://alerts.sseifried.link    # 302 -> authelia (the wall)
curl -k https://grafana.sseifried.link   # 200 (login page, no wall)
```

6. Browser: `https://grafana.sseifried.link` → sign in via Authelia (the
   `homebase-admins` group lands as Grafana Admin) → the provisioned
   `homebase-overview` dashboard shows panels once scrapes land (allow ~2
    scrape intervals). Break-glass: admin password (Bitwarden
    `grafana-admin-password`).

7. Deploy with the shared pattern (unit: `podman-compose@monitoring`):

```bash
podman-compose systemd
systemctl --user enable --now podman-compose@monitoring
```

8. Back up right after setup: `./backup-grafana-data.sh`.

9. Homepage: the Monitoring card's widget is Homepage v2.8's
   `prometheusmetric` widget reading VictoriaMetrics
   (`http://victoriametrics:8428`, internal alias, no auth, no key) —
   Homepage v2's `grafana` widget is a status widget needing Admin creds
   (the v1 panel-stats `apiKey` mode was removed), so no secret is involved.
   `./provision-homepage-monitoring.sh` prunes the retired widget keys from
   `.env`; restart `podman-compose@homepage` (config changes need
   `podman-compose up -d --force-recreate`).

### Upgrade procedure

Pin every tag in `compose.yaml` (all verified to pull on the server; ghcr.io is
403-blocked — stay on docker.io); `./backup-grafana-data.sh` **before every
bump**; `podman-compose pull` + unit restart. node_exporter: bump the pinned
version in `install-node-exporter.sh` + re-run it +
`systemctl --user restart node-exporter`. Alert rules, scrape targets, probe
modules, dashboards: edit the files in git, `podman-compose restart
<service>` (or hot-reload: VM needs `podman kill -s HUP
monitoring_victoriametrics_1` after a promscrape edit — no auto timer, verified
2026-11-15; vmalert needs `podman kill -s HUP monitoring_vmalert_1` after a
`vmalert/rules/*.yml` edit — it did NOT auto-reload after a `git pull` for
~8min, verified 2026-11-18; the recording rule `vm/rules.yaml` is evaluated by
`vmalert-recording`, which auto-reloads its rule file; alertmanager watches
its config file, but blackbox-exporter does NOT reload — a new/changed probe
module needs `systemctl --user restart podman-compose@monitoring` (verified
2026-12-12: a new module answered "Unknown module" until the unit restart).

### TLS certificate expiry probes

The wildcard cert (`sseifried.link` + `*.sseifried.link`) renews via DNS-01 /
Cloudflare from Caddy — an expired CF token fails renewal **silently** (sites
keep serving the old cert until it lapses). The `blackbox_https` scrape job
(`vm/promscrape.yml`) probes the public domains from the server (it resolves
`*.sseifried.link` to itself — split DNS, verified 2026-12-12) through the
`http_2xx_302` module (`blackbox/blackbox.yml`; accepts app-level redirects —
homepage answers 307, verified 2026-12-12), and `vmalert/rules/tls.yml`
alerts on `probe_ssl_earliest_cert_expiry` < 21 d (warning) / < 7 d
(critical). Probe failures also feed `EndpointDown`. Verified against
blackbox-exporter v0.30.0 on the server 2026-12-12. Deploy after editing:
`podman kill -s HUP monitoring_victoriametrics_1` (promscrape) +
`podman kill -s HUP monitoring_vmalert_1` (rules) — see "Upgrade procedure"
above; a new/changed blackbox module needs a `podman-compose@monitoring`
unit restart — blackbox does NOT reload, verified 2026-12-12.

### Network devices (Fritzbox, TrueNAS, BMC)

LAN devices discovered by the 2026-11-15 sweep (ping + `ip neigh` + Fritzbox
PTR + service probes + mDNS) integrated into monitoring + homepage. Full
sweep result: `.1` Fritzbox 7530, `.58` TrueNAS SCALE, `.190` Supermicro BMC
(the TrueNAS box's mgmt port — MAC serial adjacent to `.58`), `.64` Shelly
Plus 1PM, `.72` Tasmota, `.31/.32/.33` BSH Home Connect appliances
(cloud-only), `.34/.36/.47/.59` IoT (HomeKit/StreamUnlimited/cloud), `.40`
workstation. `.201–.203` are Fritzbox proxy-ARP ghosts for unassigned DHCP
leases — ignore them in scans. Tier 2 (Shelly `/metrics`, tasmota-exporter,
HA Prometheus exporter) and presence tracking (homepage v2.8 has **no**
device tracker; NetAlertX would be a separate service) are out of scope.

> **Homepage groups (2026-12-01):** the TrueNAS SCALE + Supermicro BMC cards
> moved to the **Infrastructure** group (machine + OOB pairing, the PVE/AMT
> pattern, 2x2 layout); the FRITZ!Box card is the only Network-group card.
> The grouping of this section is the LAN-sweep/monitoring integration, not
> the homepage groups.

> **Sweep corrections (2026-12-01):** the original record called `.68` the
> "Proxmox host" with "PVE API :8006 firewalled from the LAN" and `.200` a
> workstation — **both wrong**. `.200` is the PVE host **fafnir** (`:8006`
> answers 200/401 from the LAN, login page title "fafnir - Proxmox Virtual
> Environment", PVE 9.2.25; probed from the homebase VM 2026-12-01) — the
> "firewalled, integration dropped" claim never applied to it. `.68` is
> alive (ping ~0.5 ms — VM-like latency, ttl 64) with **no PTR and no PVE
> API on :8006** — identity unresolved, it is NOT the hypervisor. See
> "Hypervisor (Proxmox VE + AMT)" below.

**FRITZ!Box 7530 (192.168.178.1):** WAN metrics via the
`fritzbox-stats-export` textfile timer (UPnP SOAP, unauthenticated — see
"Host processes" above). No credentials, no Bitwarden item. Fritzbox UI
prereq (Home Network → Network → Network Settings → Access Settings in the
Home Network): **"Allow access for applications"** + **"Transmit status
information over UPnP"** (already enabled — probed 2026-11-15; a firmware
update can reset them, see operations.md). Homepage card: `fritzbox` widget
(same UPnP surface, no key). This 7530 has an **Ethernet WAN uplink** — the
DSL actions return empty, so there are no sync-rate/attenuation metrics.

**TrueNAS SCALE (192.168.178.58, TrueNAS-25.10.0.8):** metrics via the
**graphite stream**: TrueNAS UI System → Advanced → **Graphite export** →
host `192.168.178.249`, port `2003`, prefix `truenas`, no TLS — collectd
PUSHes pool/disk/temp/CPU/RAM to `graphite-exporter`'s carbon port (published
to the host), which converts them (lite mapping, `graphite/mapping.conf`) and
the scrape job `graphite` reads `graphite-exporter:9102`. **25.10 removed the
built-in `/api/v2.0/prometheus` endpoint** (probed 2026-11-15: 404, no plugin
in the catalog — the 24.10 bearer scrape is dead; the "Metrics" app is the
other supported option). Metric names = graphite path with the namespace the
NAS prepends: **`scale_truenas_<name>_..._value`** (UI Graphite export:
Namespace `truenas`, Name `nas`, Prefix empty — `scale` is TrueNAS's product
namespace, probed on the live stream 2026-11-15). The stream carries
CPU/RAM/net/load/uptime/ARC/disk-ops (`cputemp`, `system_*`, `net_*`,
`truenas_arcstats_*`, `truenas_disk_stats_*`) but **no pool state and no disk
temps** (no zfs-pool/smart plugins in the 25.x graphite export) — those two
safety-critical signals come from the **JSON-RPC 2.0 over WebSocket API** via
`export-truenas-stats.sh` (textfile, see "Host processes" above): one `wss://
<host>/api/current` session per run — `auth.login_with_api_key [key]`,
`pool.query [[]]` (status ONLINE), `disk.temperatures [[], false]` →
`{dev: celsius}` (Ultrastar operating spec tops at 60C — the hot-disk alert
threshold). Params are positional **arrays** (named params → `-32600`); the
WS client is python-stdlib-only (the server has no `websockets` module).
**Migrated off the REST v2.0 compat API 2026-11-21:** TrueNAS 25.10 warns per
authentication about the deprecated REST API and **removes it in 26.04** (the
exporter's 2 calls/run produced ~2700 "deprecated REST API" authentications
per day from `192.168.178.249`). JSON-RPC is **WebSocket-only** on 25.10.8 —
HTTP POST to `/api/current` is 405, GET 400 (probed 2026-11-21) — so there is
no HTTP fallback. The API key (Bitwarden `truenas-api-key`, READONLY role,
Settings → Access → API & Scanning Keys) is now used ONLY by
`export-truenas-stats.sh` (rendered to `vm/secrets/truenas-api-key`); the
homepage card no longer needs it (see the offline-state model below).

**Offline-state model (the NAS is not always-on):** the box is powered off
intentionally, so a down NAS must show as **OFFLINE**, not an error, and a
planned shutdown must not page. The recording rule `homebase:truenas_state`
(`monitoring/vm/rules.yaml`, evaluated by the `vmalert-recording` service —
VM single-node has no `-rule=` flag; label `name="truenas"`) encodes
a 4-state availability from the blackbox probe + the IPMI chassis gauge:
`1` UP / `0` OFFLINE (intended — BMC alive, chassis off) / `-1` OFFLINE
(network — OS crash, boot loop, cable/power loss; BMC down → no series).
`ipmi_chassis_power_state` is a **plain gauge, no labels, 1=on / 0=off**
(verified on the live BMC scrape 2026-11-18) — the chassis leg is the
intentional-vs-accident discriminator. Homepage card: the native `truenas`
widget was REMOVED (it rendered a raw error when the NAS is off — homepage
widgets have no offline state); the card now uses a `customapi` widget with
`remap` (the only homepage widget that maps a numeric value to text — the
`prometheusmetric` widget has no value→text mapping, verified against the
v2.8.0 source) reading `homebase:truenas_state` → UP / OFFLINE (intended) /
OFFLINE (network), plus a `prometheusmetric` widget for pools online + max
disk temp (0 when off). Grafana `homebase-network` gained a TrueNAS-state
stat, a Chassis-power (IPMI) stat, and a TrueNAS-probe status-history
timeline. Alerts: `EndpointDown` + `TrueNASGraphiteStale` + `TrueNASStatsStale`
are suppressed while the chassis is off (planned shutdown); `TrueNASDown` on
chassis-on/network-down. Chassis-off itself is deliberately NOT alerted
(`TrueNASUnexpectedPowerLoss` removed 2026-11-19): state 0 cannot tell a
planned shutdown from a power cut (the BMC stays alive on standby power in
both), so a chassis-off page fires on every planned shutdown — and the box is
powered down regularly. The OFFLINE (intended) state is visible on the
homepage card and the Grafana stat; pool damage from a hard shutdown
surfaces as `TrueNASPoolNotOnline`.

Firewall (the NAS PUSHes to the public zone; carbon has no auth, so the rule
is source-restricted to the NAS — RustDesk `--add-port` precedent):

```bash
sudo firewall-cmd --permanent --zone=public \
  --add-rich-rule='rule family="ipv4" source address="192.168.178.58" port port="2003" protocol="tcp" accept'
sudo firewall-cmd --permanent --zone=public \
  --add-rich-rule='rule family="ipv4" source address="192.168.178.58" port port="2003" protocol="udp" accept'
sudo firewall-cmd --reload
```

**Supermicro BMC (192.168.178.190):** scrape job `ipmi` →
`ipmi-exporter:9290/ipmi?target=192.168.178.190&module=autoconf` (IPMI
LANplus over **UDP 623** — open, probed 2026-11-15; if a BMC firmware update
disables it, re-enable "IPMI over LAN" in the BMC UI). Create user
"monitoring" with **Administrator** privilege in the BMC web UI and store in
Bitwarden `bmc-ipmi` (username + password fields) → rendered to
`ipmi/ipmi.yml` (template `ipmi/ipmi.yml.example`). Homepage card:
`prometheusmetric` widget (homepage has **no** redfish/ipmi widget — checked
the v2.8 widget list) reading `ipmi_up` / max temp / min fan from VM. The
`chassis` collector's `ipmi_chassis_power_state` gauge (1=on/0=off, no labels)
is consumed by the TrueNAS offline-state recording rule (see the TrueNAS
subsection above); `ipmi_up` is per-collector (`{collector=...}`), so the
rule uses `max(ipmi_up{...})` for BMC reachability. The `dcmi` collector is
**removed** from the module (2026-11-19): the freeipmi 1.6.15 bundled in the
ipmi-exporter v1.10.1 image has no `--get-power-reading` option
(`ipmi-dcmi --usage` lists no such flag), so it failed with a session
timeout on every scrape since first deploy — the BMC itself answers fine
(`ipmi-sensors` over LANplus returns readings; sensors/chassis/sel all
`ipmi_up=1`). Power-draw wattage is therefore not collected; if ever
wanted, it needs an exporter image with newer freeipmi.

**Probes:** `blackbox_tcp` gained `192.168.178.1:49000`, `192.168.178.58:443`,
`192.168.178.190:623` (no ICMP — rootless has no CAP_NET_RAW). caddy-proxy
outbound to LAN IPs works (probed 2026-11-15; the LAN-IP warning above is
about inbound hairpin to homebase's own address).

**Grafana:** provisioned dashboard `homebase-network`
(`grafana/dashboards/network.json`).

### Hypervisor (Proxmox VE + AMT)

PVE host **fafnir** (`192.168.178.200`, PVE 9.2.25 — the Homebase VM runs on
it; node name confirmed via the PVE login page 2026-12-01). Homepage
Infrastructure group (added 2026-12-01): **Proxmox VE** + **Intel AMT**
cards, joined the same day by the **TrueNAS SCALE** + **Supermicro BMC**
cards moved from Network — four cards, 2x2 (`settings.yaml` layout
`columns: 2`: PVE+AMT / TrueNAS+BMC).

**Proxmox VE card:** native `proxmox` widget (cluster VM/LXC counts + fafnir
CPU/mem) + a `customapi` status line (`data.version` from
`/api2/json/version` — the TrueNAS customapi pattern). API token: create in
the PVE UI (Datacenter → Permissions): group `api-ro-users` + PVEAuditor on
`/` (propagate), user `homepage` (realm PAM) in that group, API token
`homepage@pam!homepage` with **Privilege Separation checked** + an explicit
API-Token permission (PVEAuditor on `/` — privilege separation makes the
token permission mandatory, a user-level grant is not enough). Secret →
Bitwarden `homepage-pve-token` (Login: username = token ID, password =
secret) → `homepage/.env` `HOMEPAGE_VAR_PVE_TOKEN_ID`/`_SECRET` (manual
provision, like the AdGuard keys). New env keys → `podman-compose up -d
--force-recreate` in `homepage/` (env is baked at container creation).
`/api2/json/version` returns **401 without the token** on PVE 9 (probed
2026-12-01) — the token is required for the status line too.

**TLS:** fafnir's cert is self-signed (curl without `-k` fails, probed
2026-12-01) and PVE does not serve the root CA over the API
(`/pve-root-ca.pem` → 404). User decision 2026-12-01:
`NODE_TLS_REJECT_UNAUTHORIZED=0` in `homepage/compose.yaml` — TLS
verification is disabled for **all** homepage server-side widget fetches
(LAN-internal endpoints only). Cleaner alternative: mount
`/etc/pve/nodes/fafnir/pve-root-ca.pem` from the PVE host +
`NODE_EXTRA_CA_CERTS` and drop the flag.

**Reachability matrix (probed 2026-12-01, all from the homebase VM):**

| Path | :8006 | :16992 (AMT) |
|------|-------|--------------|
| caddy/homepage container → `.200` | **works** (401/200) | refused (000) |
| blackbox-exporter → `.200` (any port, incl. :22) | **refused** (RST ~0.2 ms, persistent, not rate-limit) | refused |
| LAN workstation → `.200` | works (user) | works (`/logon.htm` login prompt) |

Consequences: the card widgets fetch **homepage-side** (customapi/proxmox
widget — the working path); **no blackbox probes for `.200`** (they would be
permanently red → `EndpointDown` pages); the AMT card is **link-only** (no
status widget is possible from the VM). Root cause of the blackbox refusal
unresolved (same caddy-proxy network + SNAT source as caddy, which works) —
retest before ever adding `.200` probes.

**Intel AMT:** full web UI on `:16992` (`/logon.htm` digest-auth login,
user-confirmed from the workstation 2026-12-01; Skylake-era AMT ≤ 11.0 — the
11.x "reduced UI on :16994" does not answer). Homepage cannot control AMT —
power/KVM management happens in the AMT web UI. AMT credentials: Bitwarden
`amt-admin` (username + password). AMT is not reachable from the VM (see
matrix) — if MEbx ever enables wider access, a `tcp_connect` probe on
`:16992` + a `prometheusmetric` "AMT up" line can be added (BMC pattern).

**Metrics (added 2026-12-04, reverses the earlier "no scrape — out of
scope"):** fafnir's **built-in InfluxDB metric server** PUSHes to
VictoriaMetrics — no pve-exporter, no node_exporter, no agent on the
hypervisor (the TrueNAS-graphite push model, PVE-side config only). PVE UI
Datacenter → Metric Server → Add → **InfluxDB**: protocol `http`, address
`192.168.178.249`, port `8428`, **organization empty** (selects the v1 API —
POST `/write?db=<bucket>`), bucket `proxmox`, token empty/placeholder (VM
ignores credentials), username/password empty, **Export resources: nodes,
qemu, lxc, storage** (the dashboard's four objects), min-frequency 30
(default). PVE POSTs `/write?db=...`; VM v1.156 serves Influx line protocol at
`/influx/write` AND `/write` on its :8428 (probed 2026-12-04), but VM's
:8428 is NOT published, so **Caddy** serves a dedicated `:8428` listener
(published in `caddy/compose.yaml`) as the **write-only gate**: it rewrites
`POST /write` → `/influx/write?{uri.query}` and proxies
`victoriametrics:8428`, plus **`GET /ping` passthrough** — PVE's metric-server
dialog runs `GET /ping` as its connection test and refuses to save until it
passes (VM answers 204, InfluxDB v1 health; no data, no query API —
probed 2026-12-04); everything else on that port 404s —
the TSDB's query/admin API stays unpublished (the UI is the Authelia-walled
`metrics.`). No app-layer auth (VM
ignores credentials): the gate is the firewalld rich rule source-restricted
to fafnir — the graphite `:2003` carbon precedent:

```bash
sudo firewall-cmd --permanent --zone=public \
  --add-rich-rule='rule family="ipv4" source address="192.168.178.200" port port="8428" protocol="tcp" accept'
sudo firewall-cmd --reload
```

**Hairpin is not a test path:** the rule accepts `.200` only, so curling
`192.168.178.249:8428` from homebase itself lands in the public zone with
source `.249` and is REJECTED (the hairpin warning above). Smoke-test via
the firewalld-trusted bridge: `curl -X POST 'http://10.89.0.200:8428/write?db=proxmox'
--data-binary 'system_uptime,object=nodes,host=probe uptime=123i'` → `204`;
cleanup the probe series via VM's admin API (single-node enables it by
default): `POST /api/v1/admin/series/delete` with the `host="probe"`
selector. VM's Influx mapping: single-field measurement → `system_uptime`
(requires **`-influxSkipSingleField`** on victoriametrics — the default
mapping appends `_<fieldkey>` → `system_uptime_uptime`, breaking 16060's
queries — probed on v1.156.0 2026-12-04),
multi-field → `measurement_fieldkey` (`cpustat_cpu`, `memory_memused`,
`system_used`…) with PVE's tags `host`/`nodename`/`object`/`vmid` — the
naming grafana.com dashboard **16060** queries. **PVE 9 renamed the node
uptime measurement**: node-level uptime arrives as bare
`system{object="nodes"}` (single-field; guests keep `system_uptime`) —
probed live 2026-12-04; 16060 rev 12 (PVE 8 era) queries
`system_uptime{object="nodes"}`, so the provisioned `proxmox.json` Uptime
panel uses `system{object="nodes",host=~"$node"}`. **Grafana:** provisioned
dashboard `homebase-proxmox` (`grafana/dashboards/proxmox.json` — 16060
rev 12 adapted: datasource → provisioned `victoriametrics` uid, the
`metrics` datasource variable + `__inputs` + the tag-based `links` dropdown
removed, nav bar appended, panels shifted y+3); public share added to the
nav bar trio (see "Public dashboards" above). **Alerts**
(`vmalert/rules/proxmox.yml`): `ProxmoxMetricsStale` (critical —
`absent(cpustat_cpu{object="nodes"})` 5m: hypervisor down OR broken push,
there is no scrape to `up`-check), `ProxmoxHostHighCpu` (>0.9 15m),
`ProxmoxStorageNearFull` (`system_used/system_total{object="storages"}`
>0.9 15m). The Homepage PVE card (API token) stays the live-status surface;
the dashboard is the history.

## RustDesk (Remote Support)

Self-hosted remote-desktop server ([rustdesk-server](https://github.com/rustdesk/rustdesk-server))
— ID/rendezvous (hbbs) + relay (hbbr) + tailscale subnet-router sidecar. Compose file:
`rustdesk/compose.yaml`. Unit: `podman-compose@rustdesk` (shared pattern above).

**Topology:** one pod, three containers: `hbbs` (ID server — publishes 21116/tcp+udp,
loopback 21115), `hbbr` (relay — publishes 21117/tcp), `tailscale` (userspace subnet
router advertising `192.168.178.249/32`, no published ports). No `caddy-proxy`
network — nothing is proxied: RustDesk is not HTTP and **rustdesk has NO
`*.sseifried.link` hostname** (never create one, never add anything to
`cloudflared/config.yml` — admin-tool doctrine). podman-compose names:
`rustdesk_hbbs_1`, `rustdesk_hbbr_1`, `rustdesk_tailscale_1`.

**Exposure (user decision 2026-11-14): LAN/VPN/tailnet-only.** Controlled machines
live on the LAN; the controlling laptop reaches the server over the tailnet
(tailscale sidecar, primary) or the Fritz!Box WireGuard VPN (break-glass). No port
forwarding, no public DNS record. The Cloudflare tunnel cannot carry hbbs: the client
needs TCP+UDP on the *same* host:port (21116), and tunnel ingress maps one hostname
to one service.

**Ports (verified against `rustdesk-server/docs/environment-variables.md`):**
21116/tcp+udp = ID server (registration, hole punching); 21117/tcp = relay;
21115/tcp = NAT-type test + **raw-TCP runtime console (NOT HTTP)** — the "web
console" is a Server **Pro** feature (decision revision 2026-11-15: no Caddy site,
no Authelia wall; console is loopback-only, reached from the **server host**
   (the image has no shell): `printf <cmd> | nc -q1 127.0.0.1 21115`);
   21118/21119 (web-client WebSocket) are
**not published** (upstream install docs: keep them closed). firewalld:
`21116/tcp 21116/udp 21117/tcp` permanent (LAN + VPN arrival on the public zone;
the sidecar needs none — outbound-only).

**Keypair:** hbbs auto-generates `id_ed25519`/`id_ed25519.pub` into `./data` on
first start (default key `-`) — **`working_dir: /data` is required**: the image's
WorkingDir is `/root` (probed 2026-11-15, found during first deploy), so without
it the keypair + `db_v2.sqlite3` land in the container's ephemeral writable layer
and a recreate silently rotates the keypair and loses the ID registry. The
**public** key is the client-config "Key"
(Bitwarden `rustdesk-server-key`); the private key never leaves `./data`.
`hbbr -k _` shares the same keypair → relay key validation (clients present the
Key; keyless clients are refused — deliberate hardening, the upstream docs demand
the tradeoff be chosen deliberately). `-r 192.168.178.249:21117` advertises the
relay address to clients (LAN-facing reference — LAN, VPN and tailnet clients all
reach the LAN IP via the /32 route). Baked at container creation: changing it needs
`podman-compose up -d --force-recreate`.

**Tailscale sidecar:** `TS_USERSPACE=true` (the image default; no `/dev/net/tun`,
no `NET_ADMIN` — the only Tailscale mode that works rootless, same constraint class
as HA's AF_PACKET limits), `TS_ROUTES=192.168.178.249/32` (host-only, user decision
— NOT the LAN /24), `TS_AUTH_ONCE=true`, `TS_HOSTNAME=homebase-rustdesk`,
`TS_STATE_DIR=/var/lib/tailscale` (volume `./data/tailscale`),
`TS_ENABLE_HEALTH_CHECK=true` (unauthenticated healthz on `:9002`). Auth:
`TS_AUTHKEY` from `.env.secret` (Bitwarden `tailscale-authkey` — **reusable,
NON-ephemeral**, tagged `tag:homebase`; ephemeral nodes are removed from the
tailnet shortly after disconnecting, so a persistent subnet router must use a
non-ephemeral key; tagged nodes have key expiry disabled by default). Traffic path
(probed 2026-11-15): tailnet client → tailscaled (userspace) → pod netns default
route → netavark SNAT → host LAN IP:21116/21117 — lands in the firewalld public
zone, where exactly those ports are permanently opened (the documented
"bridge → LAN IP" trap applies only to ports NOT opened there). Subnet routers
SNAT by default → hbbs sees the sidecar's source for all tailnet clients (the
console shows one shared source IP for them — expected, not a fault). ACL grants
rule gates the route:
`{ "src": ["tag:homebase", "<tailnet user>"], "dst": ["192.168.178.249"], "ip": ["*:*"] }`.
Route approval: admin console → Machines → sidecar → Subnets. Clients must accept
routes (apps: "Use Tailscale subnets"; Linux CLI: `tailscale set --accept-routes`).

**Controlled-client posture (user decision):** unattended-access **password only**
(Bitwarden `rustdesk-access-password`) — confirmation prompts off, no IP allowlist.
The server has **no authentication**: the password is the sole gate; anyone on
LAN/VPN/tailnet with it gets full control of a machine. Strong password; E2E
encryption stays on (hbbr relays ciphertext only).

**Ownership:** probed 2026-11-15 (`podman image inspect <image> --format
'{{.Config.User}}'`): empty (root) for both images → rootless Podman maps container
root to host `chef`, `data/` is host-user-owned — **no chown ritual**
(jellyfin/monitoring pattern).

**Healthchecks:** hbbs/hbbr have **no healthchecks, permanently** — probed
2026-11-15: the image has no shell at all (`podman run --entrypoint sh` → crun
"`sh` not found"; static binary), so podman-compose healthchecks (`/bin/sh -c`)
and `nc` TCP probes are impossible (cloudflared/victoriametrics trap moot). Liveness:
systemd unit + published ports; host-side probes (`nc`/`curl` exist on the
server). tailscale healthcheck (shipped): `tailscale status --peers=false` —
the image has `/bin/sh` but no wget/nc/curl (probed 2026-11-15), so the
`:9002` healthz endpoint is not reachable from inside; the CLI exits non-zero
while the node is logged out/not connected.

Data that cannot be rebuilt: `rustdesk/data/` — `id_ed25519` (PRIVATE key),
`id_ed25519.pub`, `db_v2.sqlite3` (client ID registry), `tailscale/` (node-key
state). Covered by `backup-rustdesk-data.sh` (see [operations.md](operations.md),
"RustDesk data backups"); run right after first start and **before every image
bump** (sqlite migrations are forward-only). Losing it = reconfiguring every
client (keypair rotation) + re-registering IDs.

### First run

The steps below run in the service checkout — on the server that is the
`~/src/homebase` clone.

1. Tailscale admin console (one-time): create a **reusable, NON-ephemeral** auth
   key tagged `tag:homebase` → save to Bitwarden item `tailscale-authkey`; add the
   ACL grants rule above.
2. Ownership probe + dirs (record probe output; the `Config.User` probe is repo
   doctrine):

```bash
cd rustdesk
podman image inspect docker.io/rustdesk/rustdesk-server:1.1.16 --format '{{.Config.User}}'   # probed 2026-11-15: empty (root)
podman image inspect docker.io/tailscale/tailscale:v1.104.7 --format '{{.Config.User}}'      # probed 2026-11-15: empty (root)
mkdir -p data
touch .env.secret   # stub so `up` works before the key exists; tailscale crash-loops until provisioned (authelia precedent)
```

3. Provision secrets (Bitwarden unlocked): `./provision-rustdesk-secrets.sh`
4. `podman-compose up -d` (no caddy-proxy dependency)
5. Public key: `cat data/id_ed25519.pub` → Bitwarden `rustdesk-server-key` (public
   value — the client-config "Key"). Never print `id_ed25519`.
6. Shell probe — **done 2026-11-15, FAILED**: the rustdesk-server image has no
   shell (`podman run --rm --entrypoint sh <image> -c 'command -v sh'` → crun:
   "`sh` not found"). No in-container healthcheck/console access is possible;
   hbbs/hbbr stay healthcheck-free.
7. Console probe (raw TCP, NOT HTTP) from the **server host** (21115 is
   published on loopback; host `nc` probed present):
   `printf 'help' | nc -q1 127.0.0.1 21115`
8. Tailscale probes: `podman exec rustdesk_tailscale_1 tailscale ip -4` (100.x),
   `podman exec rustdesk_tailscale_1 tailscale status` (advertised route, peer
   list); approve the route in the admin console (Machines → sidecar → Subnets).
9. Firewall (LAN + VPN arrival; the sidecar needs none):

```bash
sudo firewall-cmd --permanent --add-port=21116/tcp --add-port=21116/udp --add-port=21117/tcp
sudo firewall-cmd --reload
```

10. Traffic-path probe from a tailnet client (routes accepted): `nc -vz
    192.168.178.249 21116` (TCP), `nc -zuv 192.168.178.249 21116` (UDP),
    `nc -vz 192.168.178.249 21117`.
11. Deploy with the shared pattern above (unit: `podman-compose@rustdesk`):

```bash
podman-compose systemd
systemctl --user enable --now podman-compose@rustdesk
```

12. Back up right after first start (data/ now holds the keypair + node key):
    `./backup-rustdesk-data.sh`.

### Client setup (manual)

- **Controlled machines** (home desktop, laptop at home): RustDesk client →
  Settings → ID/Relay server: `192.168.178.249` (port 21116 default), relay empty
  (hbbs advertises it), Key = `id_ed25519.pub`; set the unattended-access password
  (Bitwarden `rustdesk-access-password`); confirmation prompts **off**
  (password-only posture, user decision).
- **Controlling machine** (work laptop): RustDesk client with the same ID server +
  key, **and** the Tailscale client with subnet routes accepted (Linux CLI:
  `tailscale set --accept-routes`). Break-glass: Fritz!Box WireGuard VPN → same
  client config.
- End-to-end probe: RustDesk Settings → Network → "Test TCP Connection / UDP NAT
  Type".

### Upgrade procedure

Pin the tags in `compose.yaml`; `./backup-rustdesk-data.sh` **before every bump**
(sqlite migrations are forward-only); `podman-compose pull` + unit restart.
`-r`/`TS_ROUTES` LAN-IP coupling: if the VM's static IP changes, update both and
`podman-compose up -d --force-recreate` (baked at container creation).

### Troubleshooting

- **UDP 21116 is load-bearing:** firewalld dropping UDP → clients show "server
  unreachable"/offline IDs while TCP probes look fine (probe `nc -zuv`).
- **Tailscale control-plane outage:** existing tailnet connections survive, **new**
  sessions may fail to negotiate → Fritz!Box WG is the break-glass transport.
- **Client without the Key** → relay refused (`hbbr -k _`).
- **Client warning "API server not set → http only"** (seen 2026-11-15 after
  first connect): the API server (`rustdesk-api`, port 21114) is a **Server
  Pro** component — OSS rustdesk-server has none, and we deliberately run
  none. The warning covers web-console login / address book / web client
  (`ws://` vs `wss://`) only; the ID/relay path is a keypair-encrypted
  proprietary protocol (E2E through the relay), no TLS/HTTPS involved.
  **Ignore** — no action, never add an API server (Pro = paid, and the
  posture is password-only, no console).

## Home Assistant (Home Automation)

Home automation platform ([home-assistant](https://www.home-assistant.io/)).
Compose file: `homeassistant/compose.yaml`. Unit: `podman-compose@homeassistant`
(shared pattern above — like Caddy/AdGuard/Homepage/Wanderer).

Single service in **Container** install mode — the only mode viable under
Podman (no Supervisor, no add-ons; MQTT, ZHA etc. come as integrations).
`network_mode: host` (like AdGuard Home) — required for local device discovery
(mDNS/SSDP/UPnP, HomeKit, inbound integrations). No host ports are opened for
LAN access: clients reach the UI only through Caddy at
`https://homeassistant.sseifried.link` (Caddy proxies
`host.containers.internal:8123`, see the AdGuard note above); `:8123`
stays closed to the LAN (no firewalld rule — by design). Auth is HA's own
OIDC login against Authelia — see "HA SSO (hass-oidc-auth)" under Authelia.

> **Rootless capability limits (expected):** `aiodhcpwatcher` (DHCP discovery) and
> `habluetooth` log `Operation not permitted` / `Missing NET_ADMIN/NET_RAW capabilities` —
> AF_PACKET in the host netns is not grantable to a rootless container, so those two
> integrations stay unavailable. mDNS/SSDP/UPnP discovery works without extra capabilities;
> do not add `cap_add` (it cannot work rootless). `exit code 100` in the entrypoint log is
> HA's normal restart request (e.g. after onboarding); a `Pending HTTP config was not
> confirmed` warning after that restart is a dropped wizard session — reload the page.

### First run

The steps below run in the service checkout — on the server that is the
`~/src/homebase` clone.

1. Deploy with the shared pattern above (unit: `podman-compose@homeassistant`):

```bash
cd homeassistant
podman-compose systemd
systemctl --user enable --now podman-compose@homeassistant
```

2. Open `https://homeassistant.sseifried.link` and complete the onboarding
   wizard — create the owner account, set the location to Vienna
   (lat 48.1680783, lon 16.3197505, `Europe/Vienna` — matches the dashboard).

3. Verify:

```bash
podman ps
curl -k https://homeassistant.sseifried.link/   # onboarding HTML
podman logs --tail=20 homeassistant_homeassistant_1
```

Logging in **through Caddy** must work — that proves `trusted_proxies` (UI-managed,
see below) lists the host IP Caddy proxies from.

### Reverse proxy (trusted_proxies)

HA sits behind Caddy with `use_x_forwarded_for: true` and
`trusted_proxies: [127.0.0.1, ::1]`. HA is `network_mode: host` and Caddy
reaches it via `host.containers.internal` (pasta relay), so HA sees the proxy
source as the host loopback — **not** the host LAN IP and **not** the
`caddy-proxy` bridge subnet (the old `192.168.178.249` / `10.89.0.0/24` values
are wrong here; a stale/missing entry shows up as login failures via the proxy,
see [operations.md](operations.md) troubleshooting).

This setting is **UI-managed**, not in `configuration.yaml`: HA migrated the
`http:` block into `.storage/http` (`yaml_migration_done`) and now ignores any
`http:` block in `configuration.yaml` (a hard error in 2027.2.0). Manage it under
**Settings → System → Network → Trusted Proxies / X-Forwarded-For**; the value
lives in `.storage/http` (gitignored, covered by `./backup-ha-config.sh`).

### Config drift (committed YAML, gitignored state)

`config/` is committed to git (AdGuard drift pattern) — **YAML files only**:

- committed: `configuration.yaml`, `scripts.yaml` (the **UI script editor's
  store**, loaded via `script: !include scripts.yaml` — UI edits rewrite it on
  the server, drift ritual applies), `scenes.yaml` (the **UI scene editor's
  store**, loaded via `scene: !include scenes.yaml` — same UI-managed pattern and
  drift ritual as scripts), `automations.yaml` (the **UI automation editor's
  store**, an `id`-keyed list loaded via `automation: !include automations.yaml`
  — same UI-managed pattern and drift ritual as scripts; the editor saves via
  `config/automation/config/<id>` → `EditAutomationConfigView`,
  `AUTOMATION_CONFIG_PATH = "automations.yaml"`, verified on 2026.12.3)
- gitignored: `.storage/` (UI-managed state: integrations, dashboards, users,
  long-lived access tokens, **and the `http:`/trusted_proxies config**) and
  `secrets.yaml` (credentials, referenced via `!secret`)

> **YAML domains in 2026.11:** empty `automation:`/`scene:`/`script:` blocks in
> `configuration.yaml` are silently ignored (verified 2026-11-21 on 2026.11.1:
> zero log activity, no entities) — the domain config must come from
> configuration.yaml, e.g. `script: !include scripts.yaml`. The UI **script**,
> **scene** and **automation** editors store their entities in `scripts.yaml` /
> `scenes.yaml` / `automations.yaml` (NOT in `.storage/`; the automation editor
> writes an `id`-keyed list), so all three files MUST be `!include`d or
> UI-created entities are silently dropped — scripts use the mapping format
> (**quote the `y` key** — bare `y` is a YAML 1.1 boolean and the UI serializer
> mangles `y:` into `'true':`, silently breaking the script).

UI changes to the committed YAML files rewrite them on the server — sync the
server files back to the workstation, review, commit, push (same ritual as
`AdGuardHome.yaml`, see [operations.md](operations.md)). `.storage/` and
`secrets.yaml` are data, not code: they are covered by `./backup-ha-config.sh`
(see [operations.md](operations.md)).

### Roborock S8 (core `roborock` integration)

The Roborock S8 vacuum runs on the **built-in core `roborock` integration** (introduced
2023.5, Silver quality, IoT class *Local Polling*) — configured **UI config-flow only**
(Settings → Devices & Services → Roborock; email + emailed verification code, region
EU/Auto). No custom_components, no HACS, no Nabu Casa, no `secrets.yaml` entry: the
config entry + auth token live in `.storage/` (gitignored, covered by
`./backup-ha-config.sh` — run it after integration changes). The community
`hass-roborock` integration is **archived upstream** (2025-03) and its `python-roborock`
library was absorbed into core — do not vendor it.

- **Connectivity:** HA → vacuum TCP `58867` + UDP `58866` (HA is `network_mode: host` →
  direct LAN unicast, no firewall change); vacuum → Roborock cloud outbound MQTT `8883`.
  The vacuum needs internet — it blocks its local API when Roborock servers are
  unreachable. Setup, map data and routines always go through the cloud; commands and
  polling prefer local.
- **Hard prerequisites:** Fritzbox static IP for the vacuum (`192.168.178.59`, integration
  docs + repo convention, [host-setup.md](host-setup.md) "Static IP address"), and a
  persistent AdGuard Home client `roborock-vacuum-a51` with filtering disabled — DNS
  filtering breaks the local handshake and forces cloud fallback (see the AdGuard section,
  "Per-client filtering exemptions").
- **Polling:** 30 s, no push from the vacuum. The cloud API is rate-limited (built-in
  limiter; abuse surfaces as an HA repair issue) — never add auto-reload-on-unavailable
  automations, avoid frequent `roborock.get_vacuum_current_position` calls.
- **Entities:** vacuum + live map image + dock/consumable sensors; app routines become
  button entities; zone/goto actions (`roborock.set_vacuum_zoned_cleaning`,
  `roborock.set_vacuum_goto_position`). Map segments → HA areas via the vacuum entity's
  gear menu ("Map vacuum segments to areas") to enable `vacuum.clean_area`.
- **Wartungs-Position script:** the dock sits in a niche behind the couch;
  `script.roborock_wartungs_position` ("Roborock Wartungs-Position") Pin&Goes
  the S8 out to the room center (`set_vacuum_goto_position` x=24241, y=28511;
  dock = 25500/25500, captured 2026-11-21 via `get_vacuum_current_position`).
  Lives in `scripts.yaml` (committed, loaded via `script: !include scripts.yaml`,
  editable in the UI editor — drift ritual); dashboard button card runs it.

### Wiener Netze Smartmeter (official API)

Smartmeter readings via the **official** Wiener Netze Smart Meter API
(`WN_SMART_METER_API`, Wiener Stadtwerke developer portal) — deliberately NOT the
wnsm scraper (DarwinsBuddy/WienerNetzeSmartmeter): wnsm re-creates the portal
Keycloak login and scrapes the private B2C gateway, broke during the June 2026
portal outage, and stores the portal **password** in HA (user decision 2026-11-19:
official-API route; fallback below).

- **Integration:** `homeassistant/config/custom_components/wiener_netze_smart_meter/`
  — KrOnAsK/Wiener-Netze-Smart-Meter-Integration **v0.3.5**, vendored **in git**
  (same ritual as auth_oidc, see "HA SSO": review the diff on every version bump
  → commit → restart `podman-compose@homeassistant`). Thin HA layer over
  tschoerk's `wiener-netze-smart-meter-api` PyPI package — HA pip-installs it
  into `config/deps/` (gitignored) at first setup, so it is NOT in the vendored
  diff: it is **pinned exactly** in `manifest.json`
  (`wiener-netze-smart-meter-api==0.1.4`) and its changelog is part of the bump
  ritual (it is the code holding the API credentials). Needs outbound HTTPS to
  pypi.org + the WSTW API gateway.
- **Config:** UI config flow (Settings → Devices & Services → Add Integration →
  "Wiener Netze Smart Meter"): client ID, client secret, API key. The entry lives
  in `.storage/core.config_entries.json` (gitignored, covered by
  `./backup-ha-config.sh`). **Reload is supported** (`async_unload_entry` present
  in v0.3.5) — credential changes need no unit restart.
- **Secrets:** Bitwarden item `wienernetze-smartmeter-api` (Login:
  username/password = developer-portal login; custom fields `client_id`,
  `client_secret`, `api_key` — `bw get <field> wienernetze-smartmeter-api`). The
  smartmeter-portal account login (client ID/secret are only viewable there) is
  the separate item `wienernetze-smartmeter-portal`.
- **API onboarding (one-time, 1–2 weeks lead):** developer-portal account at
  api-portal.wienerstadtwerke.at → create a `WN_SMART_METER_API` application →
  approval e-mail → API key in the application details → e-mail
  support.sm-portal@wienit.at linking the application to the smartmeter-portal
  account (German template in the tschoerk README) → client ID/secret appear in
  smartmeter-business.wienernetze.at/einstellungen.
- **Data:** Wiener Netze publishes measurements with a **1–2 day delay**; the
  15-min API data is bucketed into **hourly** long-term statistics
  (`wiener_netze_smart_meter:<zaehlpunkt lowercase>_hourly_energy` — the code
  lowercases the Zählpunkt) imported with correct historical timestamps. First
  setup backfills 30 days. Energy dashboard: add the hourly-energy statistic
  under Settings → Dashboards → Energy. Polling every 12 h.
- **Full-history seeding (v0.3.5 upstream bug):** the service
  `wiener_netze_smart_meter.import_all_history` (~3 years) **fails as-is** once
  the 30-day backfill exists — HA rejects external statistics that overlap the
  last imported hour (`NewExternalStatisticsValidationError`), and the service
  is not idempotent. Workaround: delete the statistic's rows first (recorder
  `delete_statistics` for the `statistic_id`), then run the service; never
  restart `podman-compose@homeassistant` mid-import. Upstream fix pending
  (docstring's "overwriting existing statistics" is false).
- **Cost tracking (optional, not configured):** the integration's Configure
  dialog accepts an hourly price sensor (e.g. EPEX Spot total price) and produces
  a `wiener_netze_smart_meter:<zaehlpunkt lowercase>_hourly_cost` statistic
  (energy × that hour's price). Caveats (v0.3.5): the price entity must report
  **per-kWh** (a per-MWh sensor mixes units 1000× between statistic and
  forecast sources), and only the first counting head of a meter is priced.
- **Fallback:** wnsm v1.9.1 (portal login, password in HA, scraper-fragile)
  exposes the same data — vendor it on demand if the official API ever dies.

### Daikin Onecta (A/C via cloud)

Daikin A/C control via the **Onecta cloud** (no local API in this integration —
cloud-only; outage ⇒ entities unavailable, local fallback is the Onecta app).

- **Integration:** `homeassistant/config/custom_components/daikin_onecta/`
  — jwillemsen/daikin_onecta **v6.2.4**, vendored **in git** (no HACS; same
  ritual as auth_oidc / Wiener Netze: fetch the tag tarball → replace the
  folder → review the diff → commit → restart `podman-compose@homeassistant`).
  v6 requires HA ≥ 2026.12 (image pinned 2026.12.2). Thin HA layer over the
  `daikin-onecta` PyPI package — HA pip-installs it into `config/deps/`
  (gitignored) at first setup, **pinned exactly** in `manifest.json`
  (`daikin-onecta==0.7.11`); the pin is part of the bump ritual. Needs
  outbound HTTPS to the Onecta API + pypi.org. Upstream has proposed folding
  the integration into HA Core — check releases/issues **before** bumping the
  HA image; if it lands in core, prefer the core integration and drop the
  vendored copy.
- **Config:** UI config flow (Settings → Devices & Services → Add
  Integration → "Daikin Onecta"): account name + OAuth client ID/secret (HA
  stores them as Application Credentials; the entry + OAuth tokens live in
  `.storage/`, gitignored, covered by `./backup-ha-config.sh`). No
  `configuration.yaml` change. One config entry per Onecta account (single
  account here).
- **Secrets:** Bitwarden item `daikin-onecta-client-secret` (Daikin developer
  portal application client ID/secret) — never in a tracked file.
- **API onboarding (one-time):** account at
  https://developer.cloud.daikineurope.com with the **same login/email as the
  Onecta app** (a different login shows zero devices) → create an application
  with redirect URI `https://homeassistant.sseifried.link/auth/external/callback`
  (the README prefers `https://my.home-assistant.io/redirect/oauth`, but that
  needs the My HA integration + linked account; the direct callback is the
  documented fallback and must match HA's `external_url` exactly) → client
  ID/secret into Bitwarden. During the OAuth dance: tick the permission
  checkbox, "I agree", then **Link account** on the redirect page.
- **Quota:** private Daikin developer accounts get **200 API calls/day**;
  default polling ≈ 55% (~110), the rest is for control commands — keep the
  default polling intervals, never add chatty automations; remaining-calls
  diagnostic sensor + System Health show usage.
- **Entities:** one climate entity per zone (+ fan/number/select/switch/sensor
  platforms as the unit advertises); actions `daikin_onecta.set_holiday_period`
  / `set_operation_mode` / schedule get/set. Energy: use the integration's
  long-term statistics (not the daily sensors — Daikin's 22:00–24:00 block
  lands after midnight) in the energy dashboard.
- **Upgrade gotcha:** v6 was a full rewrite of v5 (entity renames, presets
  `eco`/`boost`, one climate entity per zone) — migration notes only matter
  for v5→v6 upgrades; this install started fresh on v6.

### Spook (Home Assistant toolbox)

Spook adds repairs for broken references, extra automation actions/triggers,
helpers, dashboards and a health panel.

- **Integration:** `homeassistant/config/custom_components/spook/` —
  `frenck/spook` **v6.2.1**, vendored and version-pinned in git. HA ≥ 2026.12.1
  is required (this stack pins 2026.12.3). The release ZIP was verified against
  its published SHA-256; it expands to **68.32 MiB / 3,239 files**. The
  project MIT license is kept alongside the component. This follows the Git
  policy for backend custom integrations; do not install/update a second copy
  through the Marketplace.
- **Dependency:** `skia-pathops==0.9.2`, pinned in Spook's `manifest.json` and
  installed by HA into gitignored `config/deps/` at setup if not already present.
  Check HA logs for dependency installation/import errors.
- **Config:** Settings → Devices & Services → Add Integration → Spook. The
  config entry lives in `.storage/` (gitignored; covered by
  `./backup-ha-config.sh`). Back up after setup and significant changes.
- **Runtime links:** Spook creates symlinks in `custom_components/` for the
  sub-integrations under `spook/integrations/`. These are untracked runtime
  artifacts; leave them in place while Spook is installed. Removing Spook's
  config entry first lets Spook unlink them cleanly.
- **Update procedure:** check Spook's HA compatibility and release notes; fetch
  a tagged `spook.zip`, verify its SHA-256 against the release metadata, replace
  the component payload (keep the MIT license), update this version pin, review
  the full diff, run CI, deploy, and restart `podman-compose@homeassistant`.
  Updates are manual; Marketplace is not the source of truth for this copy.

### Aura domu dashboard (Marketplace card)

Full-screen dashboard built from HA **areas** — one card (`custom:aura-domu`)
auto-generates the rooms / climate / heating / energy / security / weather tabs;
tabs with no data hide themselves. Language follows the HA profile (DE
supported). No extra integrations are wired (no Waste Collection / F1 /
football), so those tabs stay hidden. Zero-config: rooms come from area
assignments; fix misfiled devices in the card's own Customise UI (no HA change).

- **Install:** built-in **Marketplace** (HA ≥ 2026.11; aura-domu is in its
  default list) — `krystianokris/aura-domu`, installed **v0.19.42** (2026-12-13)
  via Settings → Marketplace. Frontend module only — no `configuration.yaml`
  change, no vendored component.
- **Dashboard:** `https://homeassistant.sseifried.link/aura-domu` — storage
  mode, single panel view with `custom:aura-domu`. The dashboard config and the
  frontend resource are UI-managed in `.storage/` (gitignored, covered by
  `./backup-ha-config.sh` — run it after dashboard changes). The card JS lives
  in `config/www/community/aura-domu/`; `www/` is gitignored (Marketplace-managed
  runtime state, same rationale as `.storage/`).
- **Updates:** update in Marketplace, then hard-refresh the browser
  (Ctrl+Shift+R). Marketplace embeds the version in the resource `?v=`, so the
  cache busts automatically; card settings and the dashboard YAML survive
  updates. Never hand-edit `aura-domu.js`.
- **Per-device settings** (language / theme / full-screen `kiosk` / screensaver)
  are stored by the card per HA account/device — set them in the card's Settings
  UI, not in YAML.

### USB radios (future toggle)

ZHA / Zigbee2MQTT via a USB dongle needs privileged mode + device passthrough —
intentionally **not** set in the initial setup (keeps `no-new-privileges`).
To enable: attach the dongle to the VM (Proxmox USB passthrough), add
`privileged: true` and `devices: [/dev/ttyUSB0]` to the service, redeploy.

### Ownership

HA runs as root inside the container; rootless Podman maps it to the host user,
so a host-user-owned `config/` is writable — no `podman unshare chown` needed
(unlike Wanderer's uid-1000 services).

## Authelia (SSO)

Single self-hosted identity layer: **Authelia** (login portal, 2FA, OIDC IdP)
+ **OpenLDAP** (user store). Compose file: `authelia/compose.yaml`. Unit:
`podman-compose@authelia` (shared pattern above).

```
Browser (LAN/VPN, AdGuard split DNS)
  │ https://<app>.sseifried.link
  ▼
Remote (public internet, no VPN)
   │ https://wanderer|authelia.sseifried.link — ONLY these two, via Cloudflare
   │ Access (Authelia OIDC federation login) + cloudflared tunnel
   ▼
Caddy (wildcard cert)
   ├─ homepage.sseifried.link ──► homepage:3000 (native OIDC gate → Authelia)
   ├─ homeassistant.sseifried.link ──► host.containers.internal:8123 (native OIDC client → Authelia (gate))
    ├─ stirling|bookorbit|grafana ──► upstream (native OIDC clients → Authelia, no wall)
   ├─ wanderer.sseifried.link ──► wanderer:3000 (native OIDC client, no wall — LAN/VPN)
   ├─ wanderer.sseifried.link:8443 ──► forward_auth authelia:9091 (wall) ──► wanderer:3000
   │     (tunnel-only listener: cloudflared ingresses wanderer here; :8443 is
   │     NOT published on the host, so only the tunnel can reach it)
     ├─ adguard|metrics|alerts ──► forward_auth authelia:9091 (wall) ──► upstream
     ├─ jellyfin ──► jellyfin:8096 (native OIDC via the SSO-Auth plugin — the
    │     plugin runs the OIDC flow in the browser, gates on groups→homebase-admins;
    │     no wall; API/mobile clients per-request auth; internal-only)
   ├─ cockpit.sseifried.link ──► unchanged (PAM + TOTP, no Authelia, LAN/VPN-only)
   └─ authelia.sseifried.link ──► authelia:9091 (login + portal + OIDC IdP;
        internet-published via the tunnel — federation login + wall redirects)

authelia stack: authelia (9091) ── authelia-internal ── openldap (3890)
                sqlite db + openldap data in named volumes
```

Policies (`access_control` in `authelia/config/configuration.yml`):
**default deny**; `two_factor` for `group:homebase-admins` on AdGuard,
VictoriaMetrics, Alertmanager, and Wanderer (the internet-published app —
admins-only since the partner account was removed, 2026-11-08; the Wanderer
rule is evaluated only on the `:8443` tunnel listener); no rules for the
Authelia portal (its endpoints are exempt from ACL), Homepage (no
forward_auth — its own OIDC gate enforces auth: Authelia authorizes the
`homepage` OIDC client, and Homepage admits any identity Authelia
authorizes), Home Assistant (no forward_auth — gated by its OIDC client's
`authorization_policy` + the component's `roles`: only `homebase-admins` is
admitted, admins-only as the old wall rule), Stirling PDF, BookOrbit,
Grafana and Jellyfin (native OIDC clients — Jellyfin via the SSO-Auth plugin,
gated on the `groups` claim → homebase-admins — no wall). Cockpit has **no
rule and no forward_auth** — it stays outside Authelia entirely. Session cookie domain
`sseifried.link` → one login, all walled apps (true SSO). OIDC clients:
`homepage`, `homeassistant`, `stirling-pdf`, `bookorbit`, `grafana`,
`wanderer` (PocketBase app-level SSO — see "Wanderer SSO"), `jellyfin`
(SSO-Auth plugin app-level SSO — see "Jellyfin → SSO") and
`cloudflare-access` (Cloudflare Access federation — the raw client
secret goes to the Access IdP form, the argon2 digest to `.env.secret`;
`scopes: openid/email/profile`). Consent: **`consent_mode: implicit` on all
eight clients** — the consent screen never appears (user decision
2026-11-19: every client is self-hosted, confidential, single-user; `auto`
is the default and resolves to `explicit` = asks on every authorization).
Forced-consent conditions override the mode (Authelia FAQ): a granted
refresh token (`offline_access`), `prompt=consent`, `prompt=login` — the
`homepage` client therefore has **no `offline_access`/`refresh_token`
grant** (a refresh token would force the consent page on every login); its
OIDC session re-validates via a silent redirect to Authelia at the 1h
access-token lifespan (no 2FA prompt while the Authelia session is alive).
The Cloudflare Access IdP dashboard "Prompt" field must stay empty.
Second factors: **enforced** — every rule
and all eight OIDC clients run `two_factor`: a **WebAuthn passkey stored in
Bitwarden** (primary, registered from the desktop Chrome/Edge Bitwarden
extension; asserted via the vault on mobile) plus a **TOTP backup factor**,
enrolled in the login's 2FA step — see "MFA enrollment".
`enable_passkey_login` stays false: login remains password + second factor,
not passwordless. Passkeys work through the tunnel: rp_id `sseifried.link`,
real domain. Recovery: [operations.md](operations.md), "Authelia MFA
recovery".

### Auth matrix (internal exposure, verified 2026-11-14)

Rule: every internally-exposed (LAN/VPN) service is protected by **exactly
one** Authelia layer — native OIDC **or** the forward_auth wall — and no 2nd
Authelia wall is stacked on a native OIDC app.

| Service | Protection | Notes |
| --- | --- | --- |
| homepage | native OIDC | built-in gate → `homepage` client; no refresh grant (refresh forces the consent page) — silent re-auth at the 1h access-token lifespan, no 2FA prompt while the Authelia session lives |
| homeassistant | native OIDC | hass-oidc-auth, roles → homebase-admins; local form removed (OIDC-only), loopback picker break-glass |
| stirling | native OIDC | Spring Security SSO; REST API keys are per-request (no wall); `/login?all` kept — no removal flag (documented exception) |
| bookorbit | native OIDC | in-app provider; OPDS/device creds per-request (no wall); password sign-in rejected (`DISABLE_LOCAL_AUTH=true`) |
| grafana | native OIDC | generic_oauth → `grafana` client; groups→Admin role; login form disabled (`GF_AUTH_DISABLE_LOGIN_FORM`) |
| adguard | wall | two_factor + homebase-admins |
| metrics (VictoriaMetrics) | wall | two_factor + homebase-admins |
| alerts (Alertmanager) | wall | two_factor + homebase-admins |
| jellyfin | native OIDC (SSO-Auth plugin) | plugin runs the OIDC flow in the browser, gates on groups→homebase-admins; no wall; API/mobile clients authenticate per request (X-Emby-Token etc.); local form dead-ended (OIDC-only: SSO provider switch + CSS, Quick Connect off), SQL provider-flip break-glass |
| wanderer (LAN/VPN) | native OIDC | no wall on `:443`; users-collection password method OFF (OIDC-only), PocketBase superuser break-glass |
| wanderer (internet) | wall + native OIDC | `:8443` tunnel listener — the one documented double layer: the wall is the only admins-only edge enforcement for the public path (OIDC clients cannot express group rules) |
| authelia | portal | self (ACL-exempt endpoints) |
| cockpit | none — documented exception | PAM + TOTP, break-glass (explicit user decision) |
| Caddy `:80 /health` | none — informational | proxies Homepage's public healthcheck, plaintext, read-only |

Negative ACL (non-admin → 403 on walled domains) is not testable on this
single-user LDAP (only `sseifried`, a homebase-admin) — rely on the rule
syntax matching the proven adguard/status rules.

### First run

The steps below run in the service checkout — on the server that is the
`~/src/homebase` clone.

1. Provision the secrets (requires an unlocked Bitwarden CLI; the shared
   `caddy-proxy` network must exist — `./caddy/ensure_proxy_network.sh`):

```bash
cd authelia
./provision-authelia-secrets.sh
```

   The script fetches/generates the `AUTHELIA_*` secrets + the LDAP admin
   password into `.env.secret` (gitignored, mode `0600`), plus more
   entries: the argon2 digests of the Homepage, Home Assistant and
   Cloudflare Access OIDC client secrets — as
   `HOMEPAGE_OIDC_CLIENT_SECRET_HASH` / `HA_OIDC_CLIENT_SECRET_HASH` /
   `CLOUDFLARE_OIDC_CLIENT_SECRET_HASH`, injected into `configuration.yml`
   by the `template` filter (indexed `AUTHELIA_..._CLIENTS_0_...` env
   overrides are NOT supported — 4.39 rejects them), so the committed file
   keeps its placeholders — and the generated Authelia **login password**
   (`LDIF_LOGIN_PASSWORD` for `uid=sseifried`, printed on first generation:
   save it to Bitwarden as `authelia-login-password`). It also
   prints the **raw** OIDC client secrets: for `homepage/.env` as
   `HOMEPAGE_OIDC_CLIENT_SECRET`, for `homeassistant/config/secrets.yaml`
   as `ha_oidc_client_secret` (gitignored — never commit), and as the
   client secret of the Authelia OIDC IdP in the Cloudflare Access
   dashboard (see "Cloudflare Tunnel"). Save generated items to Bitwarden
   (the HA client secret is item `authelia-oidc-homeassistant-secret`, the
   Cloudflare one `authelia-oidc-cloudflare-secret`).

2. Generate the OIDC RSA signing key pair (gitignored, covered by
   `backup-authelia.sh`):

```bash
mkdir -p config/keys
podman run --rm -v "$(pwd)/config/keys:/keys" docker.io/authelia/authelia:4.39.28 \
  authelia crypto pair rsa generate --bits 2048 --directory /keys \
  --file.private-key oidc.key --file.public-key oidc.pub
```

   Then render the LDIF: `config/bootstrap.ldif` is a committed **template**
   whose `{REPLACE_ME}` `userPassword` placeholders are deployment secrets —
    `./render-ldif.sh` fills them with `{SSHA}` hashes computed from
    `.env.secret` with `python3` `hashlib` (SHA1(pw+salt)‖salt — the exact
    scheme slapd verifies; never the openldap image's `slappasswd`, whose
    output slapd 2.4.57 rejected on simple bind — 2.4.57-era diagnosis,
    kept as convention under 2.6.15, see "4.39 schema notes")
    into the gitignored `config/bootstrap.rendered.ldif`:

```bash
./render-ldif.sh
```

   The LDIF `userPassword` must be a scheme **slapd** can verify — Authelia
   authenticates by binding as the user, so OpenLDAP checks the hash, and
   the running slapd must support the scheme. The 2.4.57-era slapd could not
   verify argon2 (a bare `$argon2id$…` digest is treated as plaintext →
   login "password is wrong"); 2.6.15 ships an `argon2.so` pw module, but
   the migrated `cn=config` does not load it — the `{SSHA}` convention
   stays (existing hashes are portable, the renderer is proven). The
   `{scheme}` prefix on the placeholders makes slapd reject the unreplaced
   template, so applying it by accident fails closed. The `cn=admin` entry
   gets the hash of the LDAP admin bind password
   (`authelia-ldap-admin-password` = `LDAP_ADMIN_PASSWORD` in `.env.secret`):
   the 1.x bootstrap never created the `cn=admin` entry (it only set
   `olcRootPW` in `cn=config`), so without it every simple bind as
   `cn=admin` fails with "Invalid credentials (49)".

3. Validate the config **offline**, before the stack starts. With a missing
   `config/keys/oidc.key` (the `template` filter's `fileContent` read)
   authelia exits at startup and crash-loops (`restart: unless-stopped`), so
   validating via `podman exec` into the container started in step 4 fails
   exactly when validation is needed — while the walled apps 502. The
   `--env-file` is required: the config's secrets (session secret, storage
   encryption key, OIDC HMAC secret, and the OIDC client secret digest
   injected into the committed placeholder by the `template` filter) are
   read from `.env.secret` via env vars, and the validator hard-fails on
   missing required options:

```bash
podman run --rm --env-file .env.secret -v "$(pwd)/config:/config" \
  -e X_AUTHELIA_CONFIG_FILTERS=template \
  docker.io/authelia/authelia:4.39.28 \
  authelia config validate --config /config/configuration.yml --config.experimental.filters template
```

4. Start the stack and load the directory (the LDIF creates the `cn=admin`
   entry osixia never creates — the bind must succeed before `ldapadd` can
   run, so the rendered file from step 2 must exist).
   podman-compose **ignores**
   `depends_on: condition: service_healthy` (start ordering only), so on
   first start authelia starts while slapd is still bootstrapping, fails its
   LDAP connection, and crash-loops for ~30s until slapd answers —
   `restart: unless-stopped` self-heals it; the openldap healthcheck is for
   podman's own visibility. The LDIF is **piped from the host checkout**: the
   openldap container has no `./config` mount (only the authelia service
   binds `config/`), so `-f /config/...` inside it is "No such file":

```bash
podman-compose up -d
podman exec -i authelia_openldap_1 ldapadd -x \
  -D "cn=admin,dc=sseifried,dc=link" -W < config/bootstrap.rendered.ldif
```

   `-W` prompts for the LDAP admin password (Bitwarden item
   `authelia-ldap-admin-password`). Re-runnable with `ldapadd -c` for new
   users/groups only — it cannot change EXISTING entries (group membership
   needs `ldapmodify`, see "User management").

5. Deploy with the shared pattern (unit: `podman-compose@authelia`):

```bash
podman-compose -f compose.yaml systemd
systemctl --user enable --now podman-compose@authelia
```

6. Wire the consumers: add the Homepage auth vars to `homepage/.env`
   (see `homepage/.env.example`), restart `podman-compose@homepage`, and
   restart `podman-compose@caddy` after the Caddyfile changes (validate the
   Caddyfile first — shared pattern).

7. Verify:

```bash
curl -ki https://adguard.sseifried.link | head -n 5   # 302 → authelia.sseifried.link
podman logs --tail=20 authelia_authelia_1
```

   Then in a browser: log in at `https://authelia.sseifried.link/portal`
   (the 2FA step of a walled-app login offers TOTP + passkey registration,
   see "MFA enrollment"), open AdGuard → lands back authenticated; open
   Home Assistant → its login page redirects to Authelia → lands in HA as
   admin (**no second login** — native OIDC SSO, see "HA SSO").

### User management (LDIF ritual)

Users/groups are **gitops**: `authelia/config/bootstrap.ldif` is the source of
truth (no admin UI). Add a user → edit the LDIF, commit, push, then on the
server (from `~/src/homebase/authelia`) `./render-ldif.sh` and
`podman exec -i authelia_openldap_1
ldapadd -c -x -D "cn=admin,dc=sseifried,dc=link" -W <
config/bootstrap.rendered.ldif` — piped from the host checkout, because the openldap
container has no `./config` mount (AdGuard drift pattern: the committed file
is authoritative, the directory is the runtime copy — covered by
`backup-authelia.sh`). `ldapadd` only issues ADD ops: existing entries are
skipped by `-c`, so it **cannot grant group membership** — the `member:`
values live in the existing group entry, its add is skipped, and the new
member is silently NOT applied (the user exists, every `subject: group:...`
rule still denies it). Grant membership with `ldapmodify`:

```bash
podman exec -i authelia_openldap_1 ldapmodify -x \
  -D "cn=admin,dc=sseifried,dc=link" -W <<EOF
dn: cn=homebase-admins,ou=groups,dc=sseifried,dc=link
changetype: modify
add: member
member: uid=<uid>,ou=users,dc=sseifried,dc=link
EOF
```

Password changes = re-render (`./render-ldif.sh`) + `ldapmodify`
(`replace: userPassword` with the freshly rendered `{SSHA}` hash).

### MFA enrollment

Two factors are enforced (`two_factor` on all walled-app rules + all four
OIDC clients). The portal console offers device registration **only when a
`two_factor` policy applies to the session** — with zero registered methods
the **login's 2FA step** presents the registration prompt (the portal's
"Two factor authentication" page alone just lists the 2FA-protected apps,
it registers nothing). Enrollment therefore happens in the login flow:
open a walled app (e.g. `https://adguard.sseifried.link`), log in
(`uid=sseifried`, password = Bitwarden `authelia-login-password`), and at
the method-selection step choose **register a device**:

- **Passkey (primary):** desktop Chrome/Edge with the Bitwarden extension
  (vault unlocked, WebAuthn/passkey support enabled in the extension
  settings). Choose the WebAuthn security-key registration → description
  `Bitwarden`. Device registration requires **elevation** (4.38+): a
  one-time code is sent via the notifier — with the filesystem notifier it
  lands in `authelia/config/notifier/notification.txt` on the server. Open
  a second SSH window and `tail -f` that file **before** starting the
  ceremony (the elevation OTP TTL is ~2 minutes), submit the code promptly,
  and the browser WebAuthn picker offers **Bitwarden** — the credential is
  created inside the vault (discoverable + backup-eligible, so the mobile
  Bitwarden app can assert it after vault sync).
- **TOTP (backup):** choose the one-time-password registration → elevation
  (same OTP mechanism) → scan the QR with an authenticator app → **save the
  secret to a Bitwarden item** (`authelia-totp-sseifried`, per the existing
  convention) → confirm the code. Losing the passkey → log in with TOTP;
  losing both → CLI factor reset, see [operations.md](operations.md),
  "Authelia MFA recovery".

With factors enrolled and the `two_factor` policies active, the portal
console (avatar menu → Two factor authentication) lists the protected apps
and offers device management (register more / delete — deletes also require
elevation, OTP to the same notifier file).

Config notes (`webauthn:` in `configuration.yml`):
`attestation_conveyance_preference: 'none'` (Bitwarden self-attests); the
FIDO metadata service stays **disabled** (the Bitwarden AAGUID is not in
MDS3 — enabling `validate_entry` would likely reject registration);
`prohibit_backup_eligibility` must stay false (Bitwarden passkeys are
synced/backup-eligible). `enable_passkey_login` stays false: login remains
password + second factor, not passwordless.

Verify server-side: `authelia storage user webauthn list sseifried` (CLI
pattern in [operations.md](operations.md), "Authelia MFA recovery"; 4.39 has
no `totp list` — check TOTP in the portal UI). After enrollment run
`./backup-authelia.sh` — the sqlite DB now holds the irreplaceable factors.

### HA SSO (hass-oidc-auth)

HA is **not** walled by Caddy `forward_auth`: it is a native Authelia **OIDC
client** (like Homepage), using the vendored, pinned
[hass-oidc-auth](https://github.com/christiaangoossens/hass-oidc-auth)
integration — v1.2.1, unpacked from the release zip into
`homeassistant/config/custom_components/auth_oidc/` (tracked in git, no
HACS). The `homeassistant` client is registered in
`authelia/config/configuration.yml` (confidential + PKCE S256, argon2
digest from `.env.secret`); the HA side is the `auth_oidc:` block in
`homeassistant/config/configuration.yaml` (secret via `!secret
ha_oidc_client_secret` in gitignored `secrets.yaml`).

- **Login flow:** `features.default_redirect: true` sends browsers straight
  to Authelia; after the portal login the OIDC callback lands in HA. The
  `sseifried.link` session cookie makes it SSO: one portal login → HA.
- **Admins-only policy** (reproduces the old wall rule
  `group:homebase-admins`): `roles.admin: 'homebase-admins'` **and**
  `roles.user: 'homebase-admins'` — configuring `roles.user` makes the
  component **reject** identities in neither group.
- **Account migration (done):** `features.automatic_user_linking: true`
  (TEMPORARY) links the first OIDC login to the existing HA user whose
  username credential exactly matches the `preferred_username` claim (LDAP
  uid, e.g. `sseifried`). The owner was linked this way on 2026-11-07 and
  the flag was **removed** afterwards — the username match bypasses MFA, so
  it stays enabled only for a one-time link. Re-enable it (restart the unit)
  if a future user needs the same one-time link, then remove it again.
- **OIDC-only login (user decision 2026-11-19):** the local username/password form
  is **removed** — `homeassistant: auth_providers:` in `configuration.yaml` lists
  only `trusted_networks` (127.0.0.1/::1) + the OIDC provider (the `homeassistant`
  provider is gone). Break-glass: direct `http://127.0.0.1:8123` from the host →
  passwordless `trusted_networks` user picker (host shell = admin, the root of
  trust). Browsing the **domain** from the host does NOT auto-login: Caddy's
  `reverse_proxy host.containers.internal:8123` sets `X-Forwarded-For` to the
  host's LAN IP, not loopback, so trusted_networks does not match. Companion
  tokens, direct host access and Authelia-down recovery all run through the
  loopback picker.
- **Companion app / Bearer-token API clients:** talk to HA directly — HA
  validates its own long-lived access tokens. The old Caddyfile bypasses
  (`@companion` UA matcher, `@bearer` handle) existed only to dodge the
  wall; with the wall gone they are removed, and the "Companion UA
  spoofing" residual risk is **retired** (nothing left to evade). Keep
  long-lived tokens scoped and revocable.
- **Webhooks** (`/api/webhook/<id>`, no `Authorization` header): keep
  calling them on the LAN address (`192.168.178.249:8123`); they also work
  via the domain now that nothing walls it.
- **Exposure change:** HA's login page is reachable by anything that
  resolves the domain (LAN + VPN via split DNS — no change in *who*
  resolves it). With the local form removed (OIDC-only, 2026-11-19) there is
  no HA password surface left to brute-force; the only local surface is the
  loopback `trusted_networks` picker (host shell = admin, accepted).

**Upgrade procedure (vendored component):** fetch the release zip from the
upstream releases page → replace the contents of
`homeassistant/config/custom_components/auth_oidc/` → **review the diff**
(the `.gitleaks.toml` allowlist covers this tree, so the diff review is the
security gate) → commit → restart `podman-compose@homeassistant`. Check
upstream releases/issues **before bumping the HA core image**: the
integration injects frontend assets and can break on core updates; the loopback
`trusted_networks` picker is the fallback (host shell = admin).

### Break-glass

Authelia down = walled apps (AdGuard UI, Wanderer) unreachable (502).
Home Assistant keeps serving (native OIDC client, not walled) — only its
login redirect to Authelia fails; existing HA sessions keep working, and
the break-glass is the passwordless `trusted_networks` user picker at direct
`http://127.0.0.1:8123` from the host (the local password form is removed —
OIDC-only, 2026-11-19). Cockpit, Homepage, VPN and SSH are unaffected. Recovery: SSH in →
`systemctl --user restart podman-compose@authelia`. Lockout guard: the
passkey lives in the **Bitwarden vault** and the TOTP secret in a Bitwarden
item (`authelia-totp-sseifried`), the factor records in the sqlite DB, users
in LDAP — the factors DB and users are covered by `backup-authelia.sh`, the
`AUTHELIA_STORAGE_ENCRYPTION_KEY` that decrypts the factors DB is
**Bitwarden-only** (not in the archive): a restore needs
`./provision-authelia-secrets.sh` (unlocked vault) to recreate
`.env.secret`, see [operations.md](operations.md), "Authelia backups".
Losing both factors → [operations.md](operations.md), "Authelia MFA
recovery" (SSH CLI reset); SSH, Cockpit and the HA loopback picker stay
outside Authelia, so lockout is never total.

**OIDC-only doctrine (user decision 2026-11-19):** Authelia-down web-login
recovery = SSH: env-flip (Grafana `GF_AUTH_DISABLE_LOGIN_FORM`, BookOrbit
`DISABLE_LOCAL_AUTH`), PocketBase admin UI (Wanderer users-collection password
method), loopback picker (HA), Jellyfin CLI `--mode SeedSystem` (re-seeds the
admin via SQL provider-flip; 12.x removed `--reset-password`, SeedSystem is a
migration runner). Shell access is the root of trust. Stirling PDF
keeps `/login?all` — the app has no flag to remove it.

### 4.39 schema notes

The integration plan predates the Authelia 4.38 config rewrite; the committed
files use the current (4.39.28) schema:

- `server.trusted_proxies` **removed** — proxy trust lives in Caddy
  (`forward_auth trusted_proxies`, must match the `caddy-proxy` subnet, see
  [operations.md](operations.md) troubleshooting).
- ACL rules have no `bypass_credentials`/user-agent criteria → moot: HA is
  a native OIDC client (no wall, no bypasses) and the remaining walled apps
  need none.
- Legacy `/api/authelia/validate?rd=` endpoint → `/api/authz/forward-auth`;
  the portal URL comes from `session.cookies[].authelia_url`.
- OIDC issuer is derived from `authelia_url` (no explicit `issuer` key); the
  signing key pair is injected into `configuration.yml` via the `template`
  config filter (`fileContent` of the gitignored `config/keys/oidc.key`).
- `authelia hash-password` → `authelia crypto hash generate argon2`;
  `authelia validate` → `authelia config validate`. The CLI reads the
  password from an interactive **tty** only — stdin is NOT supported — so
  non-interactive use needs `--random` (prints plaintext + digest) or
  `--password` (transient argv).
- LDAP `userPassword` schemes: Authelia logs users in by **binding as them**,
  so SLAPD verifies the hash. LDIF passwords use `{SSHA}` —
  `./render-ldif.sh` hashes with `python3` `hashlib` (SHA1(pw+salt)‖salt,
  4-byte salt) from `.env.secret` into the gitignored rendered LDIF.
  **Never hash via the openldap image's `slappasswd`**: its `{SSHA}` payload
  is self-consistent under `slappasswd -v` (offline checks pass) but
  slapd 2.4.57 rejected it on simple bind — every user login 49s, while the
  `cn=admin` entry appeared fine because osixia 1.x's startup rewrote the
  admin password with slapd's internal pw module (diagnosed 2026-11-07:
  manual SHA1(pw+salt) ≠ payload of the image's hashes; convention kept
  under 2.6.15, whose `argon2.so` pw module is not loaded in the migrated
  `cn=config` anyway). Argon2 digests are only for the OIDC
  `client_secret`, injected into `configuration.yml` from `.env.secret` by
  the `template` filter (`{{ env "HOMEPAGE_OIDC_CLIENT_SECRET_HASH" }}` —
  indexed `AUTHELIA_..._CLIENTS_0_...` env overrides are rejected by 4.39:
  "configuration environment variable not expected"), which Authelia
  verifies itself.
- The 1.x bootstrap did not create the `cn=admin` entry (only `olcRootPW` in
  `cn=config`) — `bootstrap.ldif` adds it.
- The 1.x startup `level=error` line "Your LDAP Server supports TLS but you
  don't appear to be utilizing it" was **expected noise** (gone under
  2.6.15 — the migrated `cn=config` has no TLS attrs at all): openldap is
  reachable only from the authelia container on the internal
  `authelia-internal` network (no host ports), so plain `ldap://` carries no
  traffic beyond that bridge, and osixia's self-signed cert would add no
  real security.
- **osixia 2.x is a full rebuild** (Alpine, Go supervisor, non-root `ldap`
  user) — the 1.5.0→2.6.15 migration (2026-11-29) needed more than a tag
  bump: the 2.x defaults (`/etc/openldap/slapd.d`,
  `/var/lib/openldap/openldap-data`, slapd on 3890/6360) ignored the 1.x
  volume mounts, so the bootstrap ran against empty new paths (the MDB
  refused the slapadd — data untouched). The compose pins
  `OPENLDAP_CONF_DIR=/etc/ldap/slapd.d`, `OPENLDAP_DATA_DIR=/var/lib/ldap`
  and `OPENLDAP_URLS="ldap://:3890 ldapi:///"` (the non-root `ldap` user
  cannot bind 389 — authelia's `ldap.address` is `openldap:3890`), and the
  1.x `cn=config` was migrated **offline** (backup volume
  `openldap-migration-backup` on the server): `olcModulePath`
  `/usr/lib/ldap`→`/usr/lib/openldap`, all `olcTLS*` attrs stripped (their
  cert files live in 1.x image paths 2.x never generates; slapd exits on
  missing certs), `olcPidFile`/`olcArgsFile` → `/run/openldap/` (the 1.x
  `/var/run/slapd/` dir does not exist in 2.x and `slapd -T test` — the
  image's upgrade gate — fails on it), and the `#!@#`/`# CRC32` checksum
  trailers removed after the sed edits (slapd rejects edited files whose
  trailer no longer matches). The 1.x env scheme (`LDAP_ADMIN_PASSWORD`,
  `LDAP_LOG_LEVEL`, …) is **not consumed** by 2.x — the bootstrap uses
  `LDAP_BOOTSTRAP_*` names (root password via
  `LDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED`); the old hashes live on in
  the migrated `cn=config`, so authelia's bind is unaffected.
- The 4.39.28 rfc2307bis preset group filter ends with `!(!pwdReset=TRUE)`;
  `pwdReset` is undefined in osixia's schema set, so the clause excludes
  EVERY group — sessions get `groups=[]` and every `subject: group:...` rule
   403s (diagnosed via slapd access log, `LDAP_LOG_LEVEL: "128"` — 2.x:
   `OPENLDAP_DEBUG_LEVEL`). Override:
  `authentication_backend.ldap.groups_filter` (4.39.28 key — `group.filter`
  and `group_filter` are rejected; user-DN placeholder `{dn}` —
  `{user_identifier}` is sent literally). Fixed upstream after 4.39.28.
- No SMTP: `password_reset.disable: true` + filesystem notifier
  (`/config/notifier/notification.txt`).

## Cloudflare Tunnel (cloudflared)

Outbound-only remote access for the **work laptop** without a VPN:
a locally-managed Cloudflare Tunnel publishes **only**
`wanderer.sseifried.link`, `authelia.sseifried.link` (the portal is
required: the wall redirects there and the Access federation login lives
there) and `dash.sseifried.link` (**the Grafana public dashboards' dedicated
hostname, path-scoped to the public-dashboard routes and Authelia-walled at
the origin** — user decisions 2026-12-12 / walled 2026-12-16; no Access app
on those paths, everything else 404s at
the edge; `grafana.` itself is NOT in the tunnel) to the internet. Wanderer +
authelia are gated by **Cloudflare Access** with **Authelia OIDC federation
only** (no email-OTP). Compose file: `cloudflared/compose.yaml`.
Unit: `podman-compose@cloudflared` (shared pattern above).

```
Work laptop (public DNS, no VPN)
  │ https://wanderer.sseifried.link
  ▼
Cloudflare Edge ── Access policy (Accept + Authelia IdP login)
  │   └─ unauthenticated → Authelia portal (authelia.sseifried.link, same tunnel)
  ▼
cloudflared container (caddy-proxy) ── tunnel (outbound) ── CF Edge
  │ https://caddy:443 + originServerName (Full strict)
  ▼
Caddy ── forward_auth wall (authelia_session cookie from the federation
  │      login → passes: ONE login end to end)
  ▼
wanderer:3000 (PocketBase OIDC SSO → the Authelia button is silent, see
  "Wanderer SSO")

LAN path unchanged: AdGuard split DNS → Caddy :443 (LE wildcard cert).
```

The tunnel is a long-lived **outbound** connection from the container to the
Cloudflare edge — no host ports, no firewall rules, no ingress to the LAN.
Origin transport: cloudflared → `https://caddy:443` (or the `:8443` wall
listener for wanderer./dash.) with a per-host
`originServerName` (Full-strict) — the LE wildcard cert is publicly valid,
so no Origin CA cert and no Caddy site changes are needed; an `http://`
ingress would hit Caddy's `:80` redirect and loop at the edge.

### Ingress allowlist doctrine

`cloudflared/config.yml` is the committed, auditable public-exposure
allowlist: **wanderer + authelia + path-scoped dash**, fallback
`http_status:404`.
`cockpit`/`adguard`/`homepage`/`homeassistant`/`jellyfin`/
`stirling` are deliberately absent — **never add them** (user decision:
admin tools stay LAN/VPN-only; jellyfin/stirling additionally
gate on their own app logins, which a cookie wall could not serve).
rustdesk has **no hostname at all** (not HTTP, not proxied) — never create
a public record for it. Cockpit's exclusion is enforced 4-fold: absent
from the allowlist, 404 fallback, no public DNS record (NXDOMAIN from the
internet), TLS-only site + PAM.

**Grafana public-dashboards exception (user decision 2026-12-12, walled
2026-12-16):**
`dash.sseifried.link` is present but **path-scoped to the
public-dashboard routes only** — `^/public-dashboards/.*$` (viewer pages),
`^/public/.*$` (SPA assets), `^/api/public/.*$` (the anonymous data route) —
and its rules target the **`:8443` wall listener** (`forward_auth`,
`two_factor`/`group:homebase-admins` — the wanderer pattern: the internet
path requires an Authelia session; no Cloudflare Access app on them — see
the monitoring section, "Public dashboards"). The admin hostname
`grafana.sseifried.link` is **absent from the allowlist, has no public DNS
record, and stays LAN/VPN-only** — the separate dash. hostname keeps the
admin origin out of the public blast radius (cookie/origin isolation; public
exposure is revoked by deleting one DNS record + the dash. rules). Every
non-allowlisted path on dash. falls through to the 404 fallback at the edge
(the sole exception: `^/$` reaches Caddy to 302 to the Overview public
dashboard — the household entry URL).
**LAN mirror (required):** AdGuard rewrites `*.sseifried.link` to the LAN IP,
so LAN traffic reaches Caddy directly and bypasses the tunnel — `dash.` is
therefore a **separate path-restricted Caddy site on `:443`** (same three
prefixes, anchored `path_regexp`, everything else 404), which stays
**anonymous** — the wall exists only on the `:8443` listener the tunnel
targets, so the internet is walled and the LAN is not. Without the mirror,
dash. on the LAN served the full admin
UI (observed 2026-12-12: login page → Authelia → dead-end at grafana.). Keep
the `:443` site, the `:8443` wall listener and the tunnel rules in sync. Three gotchas, verified against
the cloudflared source (`ingress/ingress.go` + `ingress/rule.go`) — do not
"simplify" them:

- `path` is a **Go regex** (`regexp.Compile`), not a glob — `/foo/*` means
  "zero or more literal slashes", not "any suffix".
- Matching is **unanchored** (`MatchString`) — drop the `^...$` anchors and
  any path *containing* the substring gets through (e.g.
  `/api/dashboards/public-dashboards/x`).
- Dot-segment normalization runs **only for Access-protected rules**
  (VULN-141859) — so a `\.\.` → `http_status:404` deny rule goes **first**:
  `curl --path-as-is .../public-dashboards/../api/health` would otherwise
  match the allow regex and hit the origin raw (the rule also catches
  `%2e%2e` — `requestURL.Path` is percent-decoded).

Public DNS: `dash` CNAMEs to the tunnel alongside wanderer/authelia
(`cloudflared tunnel route dns homebase dash.sseifried.link`, added
2026-12-12); the same day's initial `grafana.` CNAME was **deleted** —
`grafana.` is NXDOMAIN again (its CNAME removal is a dashboard/API step:
`cloudflared tunnel route dns` has no delete). Validate any config change
with `cloudflared tunnel --config cloudflared/config.yml ingress validate`
(catch-all-last + regex compile; semantic regex errors need the functional
probes in the monitoring section).

### Workstation setup (one-time, manual)

The tunnel is created on the **workstation** (the server never receives the
account cert); install `cloudflared` there, then:

```bash
cloudflared tunnel login                      # browser → ~/.cloudflared/cert.pem
cloudflared tunnel create homebase            # → ~/.cloudflared/<uuid>.json
cloudflared tunnel route dns homebase wanderer.sseifried.link
cloudflared tunnel route dns homebase authelia.sseifried.link
# 2026-12-12 (public dashboards; the same-day grafana. CNAME was deleted):
cloudflared tunnel route dns homebase dash.sseifried.link
```

Save `cert.pem` → Bitwarden item `cloudflared-account-cert`, the credentials
JSON → `cloudflared-tunnel-credentials` (password field, single-line JSON).
`route dns` creates proxied (orange-cloud) CNAMEs — the only public DNS
records this stack ever creates.

### Cloudflare Access setup (dashboard, one-time)

1. Zero Trust (free plan, 2 users): sign up, note the team domain —
   `green-mouse-0fd5.cloudflareaccess.com`.
2. Access → Authentication → **OIDC IdPs**: add "Authelia" — issuer
   `https://authelia.sseifried.link` (discovery), client_id
   `cloudflare-access`, client secret = the RAW value printed by
   `authelia/provision-authelia-secrets.sh` (Bitwarden
   `authelia-oidc-cloudflare-secret`). Requires the portal public → do this
   after the tunnel is up.
3. Access → **Applications**: self-hosted public hostname
   `wanderer.sseifried.link` (session duration default 24h), identity
   provider: **Authelia only**, **Apply instant authentication: on**
   (single IdP → browsers redirect straight to the Authelia login, no
   Cloudflare login page).
4. Access **policy** on the app: action **Accept**, usage **Login** with
   the Authelia IdP, condition: **email domain `@sseifried.link`** — the
   only LDAP `mail` domain (single-user stack; the partner's `@gmx.at`
   address left with the account). No per-address allowlist, no
   WARP/service tokens, no email-OTP: the gate is the Authelia login
   itself (now `two_factor`) — the domain condition only mirrors the
   directory.
5. Zone → SSL/TLS → Edge Certificates → **Always Use HTTPS: on** —
   `http://<published>` requests otherwise reach the origin through the
   tunnel with `X-Forwarded-Proto: http` and the wall 400s them
   (Authelia rejects insecure redirect targets, fail-closed).

> **The Access application IS the gate:** deleting the app (or its policy)
> leaves the published tunnel hostname reachable by anyone — the tunnel
> route alone gates nothing; only the Authelia wall stays (observed
> 2026-11-08: app absent → unauthenticated edge requests hit the origin
> wall directly, no `cdn-cgi/access/login` challenge). Verify after any
> dashboard change: `curl -sI https://wanderer.sseifried.link` (public
> path) → 302 to `green-mouse-0fd5.cloudflareaccess.com/cdn-cgi/access/login/...`.

### First run (server)

1. Provision the credentials (requires an unlocked Bitwarden CLI):

```bash
cd cloudflared
./provision-cloudflared-secrets.sh
```

   Writes `credentials.json` (gitignored, mode `0600`, chowned to container
   uid 65532 via `podman unshare chown` — the image runs as nonroot uid
   65532 (the `-nonroot` variant was merged into the main tag) and rootless
   Podman maps it to a subuid that cannot read a host-user-owned 0600
   file).

2. Deploy with the shared pattern (unit: `podman-compose@cloudflared`):

```bash
podman-compose systemd
systemctl --user enable --now podman-compose@cloudflared
```

3. Verify:

```bash
podman logs --tail=50 cloudflared_cloudflared_1   # connector registered
```

   Dashboard → Networks → Tunnels → homebase → connector **online**. From a
   public network (no VPN): `dig +short wanderer.sseifried.link` →
   Cloudflare edge IPs; `curl -sI https://wanderer.sseifried.link` → 302 to
   `green-mouse-0fd5.cloudflareaccess.com`; `dig +short
   cockpit.sseifried.link adguard.sseifried.link homepage.sseifried.link
   homeassistant.sseifried.link` → **NXDOMAIN** (cockpit guarantee).

### Rollback

Dashboard: delete the public hostname(s) (DNS records) → stop the unit
(`systemctl --user disable --now podman-compose@cloudflared`). Nothing else
changes: the LAN path never depended on the tunnel.

### Federation notes

- **Federation-only**: Authelia down ⇒ remote access down (Access cannot
  authenticate). LAN, VPN, SSH, Cockpit unaffected — break-glass unchanged.
- The portal is internet-published (inherent: the wall redirects + the
  federation login live there). The login page is the public auth surface;
  Authelia `regulation` rate-limits it. Second factors are **enforced**
  (`two_factor` on every rule and OIDC client — Bitwarden passkey + TOTP
  backup, see "MFA enrollment").
- Session lifetime: Access 24h vs `authelia_session` 12h/2h inactivity → the
  wall re-prompts at the portal after Authelia expiry. Expected.
- PKCE: the `cloudflare-access` client requires `S256`; if the federation
  test shows Access sends no PKCE, drop `require_pkce`.
- Claims hydration: Access reads claims from the **ID token** and never calls
  the UserInfo endpoint (known CF bug — Authelia guide
  `integration/openid-connect/clients/cloudflare-zerotrust/`, tested
  v4.39.28). 4.39's minimal ID token carries no email, so the federation
  login fails with "User email was not returned" unless the client keeps
  `claims_policy: 'cloudflare-access'` (id_token: `email`, `email_verified`,
  `preferred_username` — the documented escape hatch, PR #61). Do not remove.
- Real client IPs: cloudflared sends `X-Forwarded-For`; Caddy trusts the
  `caddy-proxy` CIDR (`servers { trusted_proxies static 10.89.0.0/24 }` in
  the Caddyfile global block — 2.11 IP-range-source syntax;
  `trusted_proxies_static` is not a 2.11.7 option name) so Authelia
  `regulation` ip-mode bans are per client, not per shared tunnel source.
- `cert.pem` + credentials JSON are account-level secrets: Bitwarden-only,
  0600, gitignored; gitleaks guards the repo.
