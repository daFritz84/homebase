#!/usr/bin/env bash
set -euo pipefail

## podman-container-watchdog.sh — restart crashed containers in running pods.
##
## podman-compose does NOT enforce container restart policies, and the
## podman-compose@<project> unit stays `active` when a container exits — the
## unit's main process is podman-compose, which does not watch container
## exits. Observed 2026-12-16: victoriametrics panicked on ENOSPC (root disk
## full 2026-12-13, freed by fstrim) and sat Exited for 2.5 days while the
## monitoring unit reported active and the pod sat Degraded; the whole alert
## chain (vmalert/alertmanager/blackbox) died with VM, so nothing paged.
##
## Crash-vs-intentional discriminator: a deliberately stopped stack has its
## POD stopped (systemctl --user stop -> ExecStop -> podman pod stop — the
## break-glass flows rely on this), so only containers in a Running/Degraded
## pod (infra up) are considered. Exit codes 0/130/143 (clean exit,
## SIGINT/SIGTERM — `podman stop`, podman-compose recreate churn) are treated
## as intentional and skipped; 137 (SIGKILL) is restarted ONLY when the
## OOMKilled flag says it was an OOM kill (a real crash) — a plain
## `podman stop`/`kill` escalation (observed in testing: PID 1 without a
## SIGTERM handler ignores the signal, podman escalates after 10s) is
## intentional. Everything else (panic, OOM) is a crash.
## Containers outside a pod are out of scope (node-exporter is a host binary
## with systemd Restart=on-failure).
##
## Idempotent; safe to run on a timer. Driven by
## systemd/user/podman-container-watchdog.{service,timer} (every 5m).
## Run as the service user (chef), no sudo; needs podman.

command -v podman >/dev/null || { echo "[ERR] podman not found"; exit 1; }

# SAFETY: a failed pod inventory must never restart anything — bail.
if ! pods="$(podman pod ps --format '{{.Name}} {{.Status}}' 2>/dev/null)"; then
  echo "[skip] podman pod ps failed; not watching"
  exit 0
fi

restarted=0
while read -r pod status; do
  [ -z "${pod:-}" ] && continue
  # Only pods whose infra is up: Running, or Degraded (some containers down).
  # Exited/Stopped/Created pods = deliberate stop (break-glass) — never touch.
  case "${status}" in
    Running|Degraded) : ;;
    *) continue ;;
  esac
  if ! exited="$(podman ps -a --filter "pod=${pod}" --filter status=exited \
      --format '{{.Names}}' 2>/dev/null)"; then
    echo "[skip] podman ps -a failed for pod ${pod}"
    continue
  fi
  [ -z "${exited}" ] && continue
  while read -r c; do
    [ -z "${c}" ] && continue
    if ! state="$(podman inspect "${c}" --format '{{.State.ExitCode}} {{.State.OOMKilled}}' 2>/dev/null)"; then
      state="? false"
    fi
    ec="${state%% *}"
    oom="${state##* }"
    case "${ec}" in
      0|130|143) continue ;;  # clean exit / SIGINT / SIGTERM — intentional
    esac
    # 137 = SIGKILL: restart only for an OOM kill (a crash); a stop/kill
    # escalation is intentional.
    if [ "${ec}" = "137" ] && [ "${oom}" != "true" ]; then
      continue
    fi
    echo "$(date -Is) restarting crashed container ${pod}/${c} (exit ${ec})"
    if podman start "${c}"; then
      restarted=$((restarted + 1))
    else
      echo "[ERR] failed to start ${pod}/${c}"
    fi
  done <<< "${exited}"
done <<< "${pods}"

echo "crashed containers restarted: ${restarted}"