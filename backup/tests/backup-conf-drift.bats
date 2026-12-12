#!/usr/bin/env bats

## Drift guard for backup/backup.conf SERVICES — the file itself declares
## (backup.conf:33-36) that the list is the single source of truth for
## run-weekly-backups.sh and export-backup-stats.sh, and that drift means a
## service silently loses its BackupStale coverage. These tests make drift a
## CI failure instead.

CONF="${BATS_TEST_DIRNAME}/../backup.conf"
REPO="${BATS_TEST_DIRNAME}/../.."

## Services with irreplaceable data per AGENTS.md "Services" (authelia LDAP
## users + sqlite factors, wanderer data, jellyfin data, stirling user DB +
## storage, bookorbit pgvector + app, HA .storage, rustdesk keypair,
## grafana sqlite + alertmanager state, homepage config). Deliberate
## exclusions with a documented owner: adguard-home + monitoring compose
## config (git), cloudflared credentials + all .env* (Bitwarden), bookorbit
## /srv/books (rclone mirror to the Share).
EXPECTED="authelia wanderer jellyfin stirling-pdf bookorbit homeassistant \
rustdesk monitoring homepage"

@test "SERVICES matches the expected irreplaceable-data set (no silent additions/removals)" {
  mapfile -t actual < <(sed -nE 's/^[[:space:]]+"([^:]+):.*/\1/p' "${CONF}")
  [ "$(printf '%s\n' "${EXPECTED}" | tr ' ' '\n' | sort)" = \
     "$(printf '%s\n' "${actual[@]}" | sort)" ]
}

@test "every SERVICES entry has a backup-*.sh script in its service dir" {
  mapfile -t entries < <(sed -nE 's/^[[:space:]]+"([^"]+):([^"]+)".*/\1/p' "${CONF}")
  local entry svc
  for entry in "${entries[@]}"; do
    svc="${entry}"
    [ -n "$(find "${REPO}/${svc}" -maxdepth 1 -name 'backup-*.sh' -print -quit)" ] \
      || { echo "no backup-*.sh in ${svc}/" >&2; false; }
  done
}

@test "archive prefixes are unique (local prune matches on prefix)" {
  mapfile -t prefixes < <(sed -nE 's/^[[:space:]]+"[^:]+:([^"]+)".*/\1/p' "${CONF}")
  [ "$(printf '%s\n' "${prefixes[@]}" | sort -u | wc -l)" -eq "${#prefixes[@]}" ]
}