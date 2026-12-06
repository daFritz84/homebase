#!/usr/bin/env bash
# Install the user-scope systemd units tracked in this repo:
# the podman-network-online gate and the podman-compose@ drop-in that
# orders every compose unit behind it. Idempotent; run as the service
# user (chef), no sudo.
set -euo pipefail

src="$(cd "$(dirname "${BASH_SOURCE[0]}")/user" && pwd)"
dest="${HOME}/.config/systemd/user"

install -d "${dest}/podman-compose@.service.d"
ln -sfn "${src}/podman-network-online.service" "${dest}/podman-network-online.service"
ln -sfn "${src}/podman-compose@.service.d/network-online.conf" \
  "${dest}/podman-compose@.service.d/network-online.conf"
# navidrome: gate the unit on the cache disk (podman auto-creates missing
# bind sources -> without the gate a cache-disk outage lands the 20G rclone
# VFS cache on the root FS; docs/host-setup.md "Cache disk (/srv/cache)")
install -d "${dest}/podman-compose@navidrome.service.d"
ln -sfn "${src}/podman-compose@navidrome.service.d/mounts.conf" \
  "${dest}/podman-compose@navidrome.service.d/mounts.conf"
ln -sfn "${src}/node-exporter.service" "${dest}/node-exporter.service"
ln -sfn "${src}/podman-stats-export.service" "${dest}/podman-stats-export.service"
ln -sfn "${src}/podman-stats-export.timer" "${dest}/podman-stats-export.timer"
ln -sfn "${src}/fritzbox-stats-export.service" "${dest}/fritzbox-stats-export.service"
ln -sfn "${src}/fritzbox-stats-export.timer" "${dest}/fritzbox-stats-export.timer"
ln -sfn "${src}/truenas-stats-export.service" "${dest}/truenas-stats-export.service"
ln -sfn "${src}/truenas-stats-export.timer" "${dest}/truenas-stats-export.timer"
ln -sfn "${src}/backup-all.service" "${dest}/backup-all.service"
ln -sfn "${src}/backup-all.timer" "${dest}/backup-all.timer"
ln -sfn "${src}/backup-verify.service" "${dest}/backup-verify.service"
ln -sfn "${src}/backup-verify.timer" "${dest}/backup-verify.timer"
ln -sfn "${src}/prune-orphaned-healthchecks.service" "${dest}/prune-orphaned-healthchecks.service"
ln -sfn "${src}/prune-orphaned-healthchecks.timer" "${dest}/prune-orphaned-healthchecks.timer"
ln -sfn "${src}/apt-stats-export.service" "${dest}/apt-stats-export.service"
ln -sfn "${src}/apt-stats-export.timer" "${dest}/apt-stats-export.timer"

systemctl --user daemon-reload
systemctl --user enable podman-network-online.service

# The node-exporter + podman-stats-export + fritzbox-stats-export +
# truenas-stats-export + backup-all + backup-verify + apt-stats-export units
# are symlinked but NOT auto-enabled: node-exporter needs the binary
# (monitoring/install-node-exporter.sh) in place first, or it crash-loops, the
# backup timers need restic + provisioned secrets + `restic init`
# (backup/install-restic.sh, docs/operations.md "Backups"), and
# apt-stats-export is only useful once node-exporter runs (it writes
# apt.prom to node_exporter's textfile dir; the OS policy itself is
# host/install-os-updates.sh). Enable them after that setup:
#   systemctl --user enable --now node-exporter podman-stats-export.timer \
#     fritzbox-stats-export.timer truenas-stats-export.timer \
#     backup-all.timer backup-verify.timer apt-stats-export.timer
#
# The prune-orphaned-healthchecks.timer has no extra prerequisites (podman +
# systemctl are always present) and is safe to enable immediately:
#   systemctl --user enable --now prune-orphaned-healthchecks.timer
