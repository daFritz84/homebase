# homebase

Homeserver setup centered around rootless [Podman](https://podman.io/), managed with
systemd user units, [Cockpit](https://cockpit-project.org/) and Podman Desktop.

This repository contains the compose files and configuration for the services running on `homebase`.
The full setup guide lives in [`docs/`](docs/) — this README is a quick entry point.

## Services

| Service    | Compose file                       | Purpose                                    |
| ---------- | ---------------------------------- | ------------------------------------------ |
| Caddy      | `caddy/compose.yaml`              | Reverse proxy + TLS (LE DNS-01/Cloudflare) |
| AdGuard Home | `adguard-home/compose.yaml`        | DNS server with blocking & filtering       |
| Homepage   | `homepage/compose.yaml`             | Service dashboard                          |
| Wanderer   | `wanderer/compose.yaml`             | Self-hosted trail database                 |
| Jellyfin   | `jellyfin/compose.yaml`             | Media server (movies & TV, VAAPI)          |
| Stirling PDF | `stirling-pdf/compose.yaml`       | PDF editor & processor (merge, OCR, sign, convert) |
| BookOrbit | `bookorbit/compose.yaml`            | Self-hosted reading space (ebooks, audiobooks, comics, PDFs) |
| Music Player | `music-player/compose.yaml`       | subsonic-player web client for the Storage Share Music app (browse/search/playback; no playlists) |
| Monitoring | `monitoring/compose.yaml` + node_exporter/podman-stats units | GitOps observability: VictoriaMetrics + Grafana + blackbox + Alertmanager (endpoints, host & container metrics) |
| Home Assistant | `homeassistant/compose.yaml`      | Home automation platform                 |
| Authelia     | `authelia/compose.yaml`           | SSO: login portal, 2FA, OIDC, forward-auth wall |
| Cloudflare Tunnel | `cloudflared/compose.yaml`     | Remote access (Access + Authelia federation) — wanderer + portal only |
| Cockpit    | host package (apt)                  | Web management: systemd units, logs, containers |

## Quick start

```bash
# create the shared proxy network (required by caddy and all services)
./caddy/ensure_proxy_network.sh

# unlock Bitwarden CLI (the provisioning scripts read from it)
bw login
export BW_SESSION="$(bw unlock --raw)"

# provision secret files
cd caddy && ACME_EMAIL="you@example.com" ./provision-caddy-secrets.sh

# pull and start a service (caddy is a local build: official builder + Cloudflare DNS plugin)
podman-compose build && podman-compose up -d

# run it as a systemd user unit (shared pattern, see docs/services.md)
systemctl --user enable --now podman-compose@caddy

# stop a service
podman-compose down
```

See [`docs/host-setup.md`](docs/host-setup.md) for the full installation and configuration guide,
[`docs/services.md`](docs/services.md) for the service setup, and
[`docs/operations.md`](docs/operations.md) for the update procedure.

## Documentation

- [`docs/host-setup.md`](docs/host-setup.md) — provision the host: Proxmox VM & iGPU passthrough, Debian base, packages, firewall, static IP, Podman, Git deploy keys, Bitwarden CLI
- [`docs/services.md`](docs/services.md) — deploy the stack: shared podman-compose systemd pattern, Caddy, Cockpit, AdGuard Home, Wanderer, Music (Nextcloud Music on Storage Share), Music Player (subsonic-player), Jellyfin, Stirling PDF, BookOrbit, Monitoring, RustDesk, Home Assistant, Authelia (SSO), Cloudflare Tunnel
- [`docs/operations.md`](docs/operations.md) — operate the stack: update procedure, data backups, inspiration
- [`homepage/config/README.md`](homepage/config/README.md) — Homepage dashboard configuration
- [`docs/podman.md`](docs/podman.md) — Podman cheatsheet

## License

See [LICENSE](LICENSE).