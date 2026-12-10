#!/usr/bin/env bash
set -euo pipefail

# Force C locale for the WHOLE script. The apt-cache policy parser below
# matches English keywords ("Candidate:", "Version table"); a non-English host
# locale (this VM is de_DE) translates them ("Installationskandidat:",
# "Versionstabelle"), every package block fails to match, and the counts
# silently freeze at 0 (probed 2026-12-10: 15 stable-security samba pkets
# pending, Grafana + AptSecurityPending showed 0). `apt list` was already
# guarded inline; `apt-cache policy` was not.
export LC_ALL=C

## apt-stats textfile exporter — the Debian OS-update source (pending
## security/main counts, reboot-required, cache freshness, new-stable-
## available).
##
## Runs as chef (NO sudo): reads only world-readable inputs — the apt cache
## via `apt list --upgradable` + `apt-cache policy` (root's cache, refreshed
## daily by the root apt-daily.timer), dpkg status mtime, the apt update
## stamp, uname. Writes apt.prom to node_exporter's textfile dir (the
## export-podman-stats.sh pattern); node_exporter exposes apt_* on :9100.
##
## Driven by systemd/user/apt-stats-export.{service,timer} (every 6h).
## Alerts on these series: monitoring/vmalert/rules/updates.yml.
## fafnir (no scrape) emits the same series via influx push
## (host/pve/fafnir-apt-stats.sh) — keep the metric contract in sync.

TEXTFILE_DIR="${TEXTFILE_DIR:-${HOME}/.local/share/node-exporter/textfile}"
mkdir -p "${TEXTFILE_DIR}"

command -v apt-get >/dev/null || { echo "[ERR] apt-get not found"; exit 1; }
command -v python3 >/dev/null || { echo "[ERR] python3 not found"; exit 1; }

# Upgradable package names (apt list is locale-sensitive -> force C).
upgradable="$(LC_ALL=C apt list --upgradable 2>/dev/null | awk -F/ '/upgradable/ {print $1}')"

# Candidate version + origin URIs for ALL upgradable packages in ONE
# apt-cache policy invocation (a single cache load). The per-package loop
# re-loads the whole apt cache N times and can exceed the unit's
# TimeoutStartSec on a fat pending set (review 2026-12-05); a killed run
# leaves the previous apt.prom frozen and alert-blind. xargs -r: empty
# list -> no invocation.
policy="$(printf '%s\n' "${upgradable}" | xargs -r apt-cache policy)"

# Installed kernel packages: distro kernels by name, PVE kernels by name
# (pve-kernel-* only *Provides* linux-image-*, so a name-only match misses
# them — include the pattern; harmless on the VM where it matches nothing).
kernel_pkgs="$(
  dpkg-query -W -f='${Package}\t${Version}\n' 'linux-image-[0-9]*' 2>/dev/null || true
  dpkg-query -W -f='${Package}\t${Version}\n' 'pve-kernel-*' 2>/dev/null || true
)"

# Cache freshness: newest mtime among the apt lists Release/InRelease files
# (written by every `apt update`). NOT the legacy
# /var/lib/apt/periodic/update-success-stamp — that stamp was written by
# apt.systemd.daily, which apt 2.9+ removed; on Debian 13 (this host) it
# never exists, STAMP would be 0 and AptCacheStale would fire forever
# (review 2026-12-05). 0 = genuinely missing data (rule fires, correctly).
stamp="$(find /var/lib/apt/lists -maxdepth 1 -type f \
  \( -name '*_InRelease' -o -name '*_Release' \) -printf '%T@\n' 2>/dev/null | \
  cut -d. -f1 | sort -n | tail -1 || true)"
stamp="${stamp:-0}"
dpkg_mtime="$(stat -c %Y /var/lib/dpkg/status 2>/dev/null || echo 0)"
running="$(uname -r)"
if [ -f /run/reboot-required ]; then reboot_file=1; else reboot_file=0; fi

# New stable codename (network probe). On fetch failure the metric is OMITTED
# (exporter liveness is AptMetricsStale's job, not this probe's) — the
# `|| true` keeps a pipefail-killed curl from aborting the whole export.
stable_codename="$(curl -fsS --max-time 15 \
  https://deb.debian.org/debian/dists/stable/Release 2>/dev/null | \
  awk '/^Codename:/ {print $2; exit}' || true)"
os_codename="$(. /etc/os-release && echo "${VERSION_CODENAME}")"

out="$(mktemp)"
trap 'rm -f "${out}"' EXIT

POLICY="${policy}" KERNEL_PKGS="${kernel_pkgs}" STAMP="${stamp}" \
DPKG_MTIME="${dpkg_mtime}" RUNNING="${running}" REBOOT_FILE="${reboot_file}" \
STABLE_CODENAME="${stable_codename}" OS_CODENAME="${os_codename}" \
python3 > "${out}" <<'PY'
import os
import re

def upstream(v):
    # "1:6.12.44-1" / "6.12.44+deb13-amd64" -> "6.12.44" (strip epoch, cut
    # at the first '-' or '+'). maxsplit as kwarg: positional is deprecated
    # in Python 3.13 (server trixie) and warns into the journal.
    v = v.split(':', 1)[-1]
    return re.split(r'[-+]', v, maxsplit=1)[0]

def vkey(v):
    return tuple(int(x) for x in v.split('.') if x.isdigit())

security = 0
main = 0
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
    # Candidate served from the security archive -> security. Modern Debian
    # serves it as deb.debian.org/debian-security (suite <codename>-security);
    # security.debian.org is the legacy host. (A package whose candidate comes
    # from main but that also has an older security entry in the table is
    # counted as security; rare, and the count is a reminder either way.)
    if 'debian-security' in tail or 'security.debian.org' in tail:
        security += 1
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

print('apt_updates_available{component="security"} %d' % security)
print('apt_updates_available{component="main"} %d' % main)
print('apt_reboot_required %d' % reboot)
print('apt_cache_last_update_timestamp_seconds %s' % os.environ['STAMP'])
print('apt_dpkg_last_apply_timestamp_seconds %s' % os.environ['DPKG_MTIME'])

sc = os.environ['STABLE_CODENAME'].strip()
oc = os.environ['OS_CODENAME'].strip()
if sc:
    print('debian_new_stable_available{codename="%s"} %d' % (sc, 1 if sc != oc else 0))
PY

# Atomic replace (node_exporter reads the dir on each scrape).
mv -f "${out}" "${TEXTFILE_DIR}/apt.prom"
trap - EXIT
echo "[+] wrote ${TEXTFILE_DIR}/apt.prom ($(grep -c '^apt_\|^debian_' "${TEXTFILE_DIR}/apt.prom") series)"
