#!/usr/bin/env bash
set -euo pipefail

## Install the Debian OS update policy on the homebase VM (docs/host-setup.md
## "Unattended security updates"): security-only unattended-upgrades,
## needrestart report-only, root apt-daily timers. No auto-reboot (locked
## decision 2026-12-05) — kernel updates surface as apt_reboot_required ->
## Telegram (monitoring/vmalert/rules/updates.yml).
##
## The policy sequence (packages, drop-ins, timers, self-test) lives in
## install-apt-policy.sh — shared with the fafnir installer so the hosts
## cannot drift. host/apt/ is the source of truth for the drop-in content.
##
## Run on the SERVER as chef (sudo is used for the system writes):
##   ./install-os-updates.sh

cd "$(dirname "$(readlink -f "$0")")"

command -v apt-get >/dev/null || { echo "[ERR] not a Debian/apt host"; exit 1; }
command -v sudo >/dev/null || { echo "[ERR] sudo not found"; exit 1; }

./install-apt-policy.sh apt sudo

echo
echo "[OK] OS update policy installed."
echo "    Verify: sudo unattended-upgrade --dry-run --debug"
echo "    Next: monitoring/export-apt-stats.sh once, then"
echo "          ../systemd/install-user-units.sh && systemctl --user enable --now \\"
echo "              apt-stats-export.timer"
