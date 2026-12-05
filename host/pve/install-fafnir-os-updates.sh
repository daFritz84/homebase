#!/usr/bin/env bash
set -euo pipefail

## Install the Debian OS update policy on the Proxmox VE hypervisor fafnir
## (docs/host-setup.md "Proxmox host (fafnir) OS updates"):
##   - pve-enterprise repo -> pve-no-subscription (unlicensed PVE),
##   - unattended-upgrades: Debian-Security origins ONLY — PVE repo packages
##     (pve-manager, pve-proxy, Ceph) stay the manual layer, a PVE update is
##     a human call,
##   - needrestart report-only,
##   - the fafnir-apt-stats influx PUSH exporter + systemd SYSTEM timer
##     (fafnir has no scrape; it pushes to homebase's Caddy :8428 gate).
## No auto-reboot (locked decision 2026-12-05): kernel updates surface as
## apt_reboot_required{host="fafnir"} -> Telegram.
##
## Run as ROOT on fafnir. The script needs the repo's host/ tree next to it
## (apt drop-ins in ../apt/, shared installer in the parent dir), so from the
## homebase VM (chef) — rm -rf FIRST, scp into an existing directory NESTS
## the copy and the re-run would silently install the stale first copy:
##   ssh root@fafnir 'rm -rf /root/homebase-host'
##   scp -r ~/src/homebase/host root@fafnir:/root/homebase-host
##   ssh root@fafnir 'bash /root/homebase-host/pve/install-fafnir-os-updates.sh'

cd "$(dirname "$(readlink -f "$0")")"

[ "$(id -u)" -eq 0 ] || { echo "[ERR] run as root on fafnir"; exit 1; }
command -v apt-get >/dev/null || { echo "[ERR] not a Debian/apt host"; exit 1; }
[ -f ../apt/50unattended-upgrades ] || {
  echo "[ERR] ../apt/ drop-ins not found — copy the repo host/ tree first (see header)"; exit 1; }
[ -f ../install-apt-policy.sh ] || {
  echo "[ERR] ../install-apt-policy.sh not found — copy the repo host/ tree first (see header)"; exit 1; }

. /etc/os-release
CODENAME="${VERSION_CODENAME}"
echo "[*] Debian codename: ${CODENAME}"

# Guard BEFORE any mutation: the no-subscription repo we write references
# this keyring; if it is absent (old PVE layout keeps keys in
# /etc/apt/trusted.gpg.d/), apt-get update would fail AFTER the enterprise
# repo is already disabled, leaving fafnir with a broken apt (review
# 2026-12-05).
KEYRING=/usr/share/keyrings/proxmox-archive-keyring.gpg
[ -s "${KEYRING}" ] || {
  echo "[ERR] PVE keyring ${KEYRING} missing — check the PVE version/layout"; exit 1; }

echo "[*] Repo: disable pve-enterprise, enable pve-no-subscription (backup first)"
BK="/root/homebase-repo-backup-$(date +%Y%m%d%H%M%S)"
mkdir -p "${BK}"
for f in pve-enterprise.sources pve-enterprise.list pve-no-subscription.sources; do
  if [ -e "/etc/apt/sources.list.d/${f}" ]; then
    cp -a "/etc/apt/sources.list.d/${f}" "${BK}/"
  fi
done
echo "[*] Originals backed up to ${BK}"

# Idempotent for a PRE-MIGRATED host (fafnir 2026-12-05: enterprise fully
# commented, no-subscription in proxmox.sources). Appending "Enabled: no" to
# a comment-only .sources file creates a Types-less stanza that breaks ALL
# of apt ("Malformed stanza 1 ... (type)"), and writing our repo file next
# to an existing no-subscription entry duplicates the suite.
if [ -f /etc/apt/sources.list.d/pve-enterprise.sources ]; then
  PES=/etc/apt/sources.list.d/pve-enterprise.sources
  if ! grep -q '^[[:space:]]*Types:' "${PES}"; then
    echo "[*] pve-enterprise.sources fully commented (already disabled)"
  elif grep -q '^Enabled: no' "${PES}"; then
    echo "[*] pve-enterprise.sources already disabled"
  else
    sed -i 's/^Enabled: yes/Enabled: no/' "${PES}"
    grep -q '^Enabled:' "${PES}" || printf 'Enabled: no\n' >> "${PES}"
  fi
fi
if [ -f /etc/apt/sources.list.d/pve-enterprise.list ]; then
  sed -i 's/^deb /# deb /' /etc/apt/sources.list.d/pve-enterprise.list
fi
if grep -rqs '^[[:space:]]*Components:[[:space:]]*pve-no-subscription' \
     /etc/apt/sources.list.d/*.sources; then
  echo "[*] pve-no-subscription repo already present (not writing our own file)"
else
  cat > /etc/apt/sources.list.d/pve-no-subscription.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: ${CODENAME}
Components: pve-no-subscription
Signed-by: ${KEYRING}
EOF
fi

# Validate the swap; on failure restore the originals so fafnir's apt is
# never left in the broken half-swapped state (review 2026-12-05).
echo "[*] apt update (validates the repo swap; restores on failure)"
if ! apt-get update -qq; then
  cp -a "${BK}/." /etc/apt/sources.list.d/
  [ -f "${BK}/pve-no-subscription.sources" ] || \
    rm -f /etc/apt/sources.list.d/pve-no-subscription.sources
  echo "[ERR] apt-get update failed after repo swap — originals restored from ${BK}"
  exit 1
fi

# Shared sequence: unattended-upgrades (security-only origins), needrestart
# report-only, apt-daily timers, dry-run self-test — identical to the VM.
bash ../install-apt-policy.sh ../apt nosudo

echo "[*] Installing the fafnir-apt-stats push exporter + system timer"
install -m 0755 fafnir-apt-stats.sh /usr/local/bin/fafnir-apt-stats.sh
cat > /etc/systemd/system/fafnir-apt-stats.service <<'EOF'
[Unit]
Description=Push fafnir apt update state to homebase VictoriaMetrics (influx :8428)

[Service]
Type=oneshot
# Least privilege (review 2026-12-05): every input is world-readable
# (apt lists, dpkg status, stamps, uname) and the only output is an
# outbound curl — the VM twin runs as chef, root buys nothing here.
User=nobody
# Fat pending set + 20s push can outlast the 90s default; a killed run
# skips the push and freezes the series (AptPushStale stays blind).
TimeoutStartSec=300
ExecStart=/usr/local/bin/fafnir-apt-stats.sh
EOF
cat > /etc/systemd/system/fafnir-apt-stats.timer <<'EOF'
[Unit]
Description=Push fafnir apt update state every 6h

[Timer]
OnBootSec=5min
OnUnitActiveSec=6h

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now fafnir-apt-stats.timer

echo "[*] Self-test: one push (verify in VM: apt_updates_available{host=\"fafnir\"})"
/usr/local/bin/fafnir-apt-stats.sh

echo
echo "[OK] fafnir OS update policy installed."
echo "    Verify: systemctl list-timers fafnir-apt-stats.timer apt-daily*.timer"
echo "    Docs: docs/operations.md \"OS (Debian) updates\""
