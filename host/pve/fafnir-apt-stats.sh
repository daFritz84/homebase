#!/usr/bin/env bash
set -euo pipefail

# Force C locale for the WHOLE script. The apt-cache policy parser below
# matches English keywords ("Candidate:", "Version table"); a non-English host
# locale translates them and every package block fails to match, freezing the
# counts at 0 (the VM hit this on de_DE, probed 2026-12-10). fafnir is C/en so
# it is unaffected today, but keep in sync with monitoring/export-apt-stats.sh.
export LC_ALL=C

## fafnir (Proxmox VE hypervisor) apt-stats PUSH exporter — runs as ROOT on
## fafnir, installed + timed by host/pve/install-fafnir-os-updates.sh.
##
## fafnir has no scrape (docs/services.md "Hypervisor (Proxmox VE + AMT)"):
## metrics ride the existing Influx push path — POST line protocol to the
## Caddy :8428 write-only gate on homebase (firewalld source-restricted to
## 192.168.178.200; VM keeps the bare measurement name via
## -influxSkipSingleField, tags become labels).
##
## Series emitted (metric contract shared with the VM textfile exporter
## monitoring/export-apt-stats.sh — keep in sync):
##   apt_updates_available{host="fafnir",component="security"|"main"|"pve"}
##   apt_reboot_required{host="fafnir"}
##   apt_cache_last_update_timestamp_seconds{host="fafnir"}
## Alerts: monitoring/vmalert/rules/updates.yml (AptPushStale covers a dead
## push path; the component="pve" count is the manual PVE-update reminder).

PUSH_URL="http://192.168.178.249:8428/write?db=homebase"

command -v apt-get >/dev/null || { echo "[ERR] not a Debian/apt host"; exit 1; }
command -v python3 >/dev/null || { echo "[ERR] python3 not found"; exit 1; }
command -v curl >/dev/null || { echo "[ERR] curl not found"; exit 1; }

upgradable="$(LC_ALL=C apt list --upgradable 2>/dev/null | awk -F/ '/upgradable/ {print $1}')"

# ONE apt-cache policy invocation for ALL upgradable packages (a single
# cache load; the per-package loop re-loads the cache N times and can
# exceed the unit's TimeoutStartSec — fafnir's pending set is the largest
# in the fleet). xargs -r: empty list -> no invocation.
policy="$(printf '%s\n' "${upgradable}" | xargs -r apt-cache policy)"

# PVE kernels install as pve-kernel-<v>-<p>-pve and only *Provide*
# linux-image-* — a name-only linux-image match silently misses them, which
# would keep apt_reboot_required at 0 through every kernel update.
kernel_pkgs="$(
  dpkg-query -W -f='${Package}\t${Version}\n' 'linux-image-[0-9]*' 2>/dev/null || true
  dpkg-query -W -f='${Package}\t${Version}\n' 'pve-kernel-*' 2>/dev/null || true
)"

# Cache freshness: newest mtime among the apt lists Release/InRelease files
# (the legacy /var/lib/apt/periodic/update-success-stamp is gone on trixie —
# apt 2.9+ removed apt.systemd.daily; STAMP=0 would fire AptCacheStale
# forever — review 2026-12-05).
stamp="$(find /var/lib/apt/lists -maxdepth 1 -type f \
  \( -name '*_InRelease' -o -name '*_Release' \) -printf '%T@\n' 2>/dev/null | \
  cut -d. -f1 | sort -n | tail -1 || true)"
stamp="${stamp:-0}"
running="$(uname -r)"
if [ -f /run/reboot-required ]; then reboot_file=1; else reboot_file=0; fi

lines="$(POLICY="${policy}" KERNEL_PKGS="${kernel_pkgs}" STAMP="${stamp}" \
RUNNING="${running}" REBOOT_FILE="${reboot_file}" python3 <<'PY'
import os
import re

def upstream(v):
    v = v.split(':', 1)[-1]
    return re.split(r'[-+]', v, maxsplit=1)[0]

def vkey(v):
    return tuple(int(x) for x in v.split('.') if x.isdigit())

security = 0
main = 0
pve = 0
# re.M is required: without it `$` only matches end-of-string and the split
# yields ONE merged block (probed 2026-12-05).
blocks = re.split(r'\n(?=\S+:$)', os.environ['POLICY'], flags=re.M)
for b in blocks:
    m = re.search(r'^\s+Candidate:\s+(\S+)', b, re.M)
    if not m:
        continue
    cand = m.group(1)
    if cand in ('(none)', 'none'):
        continue
    vt = b.find('Version table')
    idx = b.find(cand, vt) if vt != -1 else -1
    tail = b[idx:] if idx != -1 else ''
    # security: deb.debian.org/debian-security (modern) / security.debian.org
    # (legacy); pve: the PVE archive (download.proxmox.com / repo.proxmox.com).
    if 'debian-security' in tail or 'security.debian.org' in tail:
        security += 1
    elif 'proxmox' in tail:
        pve += 1
    else:
        main += 1

reboot = 1 if os.environ['REBOOT_FILE'] == '1' else 0
running = upstream(os.environ['RUNNING'])
vers = []
for line in os.environ['KERNEL_PKGS'].splitlines():
    parts = line.split('\t')
    if len(parts) == 2:
        vers.append(upstream(parts[1]))
if vers:
    newest = max(vers, key=vkey)
    if vkey(newest) > vkey(running):
        reboot = 1

# -influxSkipSingleField on the VM skips the FIELD KEY: lines must be
# "measurement,tag=v key=value ts" — a bare value is rejected with
# "missing field value" (HTTP 400, probed 2026-12-05).
print('apt_updates_available,host=fafnir,component=security value=%d' % security)
print('apt_updates_available,host=fafnir,component=main value=%d' % main)
print('apt_updates_available,host=fafnir,component=pve value=%d' % pve)
print('apt_reboot_required,host=fafnir value=%d' % reboot)
print('apt_cache_last_update_timestamp_seconds,host=fafnir value=%s' % os.environ['STAMP'])
PY
)"

# Influx line protocol needs a timestamp (ns); append it to every line.
# --retry: a transient 5xx must not cost a 6h data gap + a false
# AptPushStale — observed 2026-12-16: after the monitoring restart Caddy's
# DNS cache dialed the OLD victoriametrics container IP for ~1h (502s on the
# :8428 gate); the timer's next run 6h later would have been the first
# recovery chance. --max-time covers the whole operation incl. retries.
ts="$(date +%s%N)"
printf '%s\n' "${lines}" | sed "s/\$/ ${ts}/" | \
  curl -fsS --retry 3 --retry-delay 10 --retry-connrefused --max-time 60 \
    --data-binary @- "${PUSH_URL}"
echo "[+] pushed fafnir apt stats to ${PUSH_URL}"
