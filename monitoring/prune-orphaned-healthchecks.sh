#!/usr/bin/env bash
set -euo pipefail

## prune-orphaned-healthchecks.sh — remove Podman's transient systemd-run
## healthcheck units whose container no longer exists.
##
## podman-compose 1.3.0 (and quadlet) run each container's healthcheck as a
## transient systemd **user** unit pair named after the container ID:
##   <64-hex-container-id>-<hash>.{service,timer}
##   Description=[systemd-run] /usr/bin/podman healthcheck run <id>
## When the container is removed (a recreate: `podman-compose up -d`, a unit
## restart, recreate churn during an image migration), podman does NOT reliably
## stop that timer. It keeps firing every <interval> against the dead ID, exits
## 125 ("no such container"), systemd marks the .service `failed`, and the
## SystemdUnitFailed rule (monitoring/vmalert/rules/system.yml, for: 5m) pages
## Telegram for a unit that is not a real service. Observed 2026-11-29 after the
## authelia openldap 1.5→2.6 recreate churn (the old openldap container's timer
## leaked and fired every 16s for ~25 min).
##
## This script lists the transient healthcheck units, extracts each unit's
## container ID (the leading 64 hex chars of the unit name), and for any ID
## absent from `podman ps -a` stops the timer + service and clears the failed
## state. Idempotent; safe to run on a timer. Driven by
## systemd/user/prune-orphaned-healthchecks.{service,timer} (every 2m, inside
## the rule's 5m `for` window so the spurious alert never fires).
## Run as the service user (chef), no sudo; needs podman + systemctl.

runtime="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
transient="${runtime}/systemd/transient"

command -v podman >/dev/null || { echo "[ERR] podman not found"; exit 1; }
[ -d "${transient}" ] || exit 0

# Full 64-hex IDs of every container podman still knows about (running+stopped).
# `--no-trunc` is REQUIRED: `podman ps --format {{.ID}}` truncates to 12 chars,
# which never matches the 64-hex unit-name prefix and would flag every live unit
# as orphaned. SAFETY: a failed/empty inventory must NEVER mass-prune, so bail.
if ! existing="$(podman ps -a --no-trunc --format '{{.ID}}' 2>/dev/null)"; then
  echo "[skip] podman ps -a failed; not pruning"
  exit 0
fi
existing="$(printf '%s\n' "${existing}" | sort -u)"
if [ -z "${existing}" ]; then
  echo "[skip] podman reports no containers; not pruning"
  exit 0
fi

pruned=0
for unitfile in "${transient}"/*.service; do
  [ -e "${unitfile}" ] || continue
  name="$(basename "${unitfile}" .service)"
  # transient healthcheck units are <64hex>-<hash>; the container ID is the
  # leading 64 hex chars. Skip anything not starting with hex.
  case "${name}" in
    [0-9a-f]*) : ;;
    *) continue ;;
  esac
  # only the healthcheck units (their Description/ExecStart names the binary).
  grep -qi 'healthcheck' "${unitfile}" || continue
  cid="${name:0:64}"
  grep -qx "${cid}" < <(printf '%s\n' "${existing}") && continue
  # orphaned: stop the timer + service, then clear the failed state.
  systemctl --user stop "${name}.timer" "${name}.service" 2>/dev/null || true
  systemctl --user reset-failed "${name}.service" 2>/dev/null || true
  echo "pruned orphaned healthcheck unit ${name} (container ${cid:0:12} gone)"
  pruned=$((pruned + 1))
done

echo "orphaned healthcheck units pruned: ${pruned}"
