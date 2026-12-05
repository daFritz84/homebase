#!/usr/bin/env bash
set -euo pipefail

## Shared apt-policy install sequence — the SINGLE source of truth for both
## Debian hosts. host/install-os-updates.sh (VM, chef+sudo) and
## host/pve/install-fafnir-os-updates.sh (fafnir, root) call this, so the
## drop-in list and the dry-run self-test can never drift between the hosts
## (a 4th drop-in added to host/apt/ lands on both hosts automatically —
## review 2026-12-05).
##
## Usage: install-apt-policy.sh <dropin-dir> [sudo|nosudo]
##   dropin-dir : directory holding 50unattended-upgrades, 20auto-upgrades,
##                90needrestart-report-only.conf (the repo's host/apt/)
##   2nd arg    : "sudo" (VM, run as chef) or "nosudo" (fafnir, run as root)

dropin_dir="${1:?usage: install-apt-policy.sh <dropin-dir> [sudo|nosudo]}"
priv="${2:-sudo}"

[ -f "${dropin_dir}/50unattended-upgrades" ] || {
  echo "[ERR] drop-ins not found in ${dropin_dir}"; exit 1; }

if [ "${priv}" = "sudo" ]; then SUDO=(sudo)
elif [ "${priv}" = "nosudo" ]; then SUDO=()
else echo "[ERR] 2nd arg must be 'sudo' or 'nosudo'"; exit 1; fi

echo "[*] Installing unattended-upgrades + needrestart"
"${SUDO[@]}" apt-get update -qq
"${SUDO[@]}" apt-get install -y -qq unattended-upgrades needrestart

echo "[*] Installing apt drop-ins from git (REPLACES package-shipped files)"
"${SUDO[@]}" install -m 0644 "${dropin_dir}/50unattended-upgrades" \
  /etc/apt/apt.conf.d/50unattended-upgrades
"${SUDO[@]}" install -m 0644 "${dropin_dir}/20auto-upgrades" \
  /etc/apt/apt.conf.d/20auto-upgrades
"${SUDO[@]}" install -d /etc/needrestart/conf.d
"${SUDO[@]}" install -m 0644 "${dropin_dir}/90needrestart-report-only.conf" \
  /etc/needrestart/conf.d/90homebase-report-only.conf

echo "[*] Enabling the root apt-daily timers (cache refresh + unattended run)"
"${SUDO[@]}" systemctl enable --now apt-daily.timer apt-daily-upgrade.timer

echo "[*] Self-test: dry-run (must PARSE; a config parse error is fatal)"
# Capture, then gate: the old pipeline (grep | head || true) swallowed the
# 2026-12-05 "Unable to parse Allowed-Origins" crash and reported success.
out="$("${SUDO[@]}" unattended-upgrade --dry-run --debug 2>&1 || true)"
if printf '%s' "${out}" | grep -qiE 'unable to parse|traceback|not enough values'; then
  printf '%s\n' "${out}" | grep -iE 'unable to parse|traceback|not enough values' | head -5
  echo "[ERR] unattended-upgrade cannot parse the drop-ins — fix host/apt/ and re-run"
  exit 1
fi
printf '%s\n' "${out}" | grep -iE 'allowed|whitelist|blacklist|not allowed' | head -40 || true
