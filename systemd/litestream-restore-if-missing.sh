#!/usr/bin/env bash
#
# Restore hours' SQLite database from litestream, but only if no local copy
# already exists. Safe to run on every deploy/provision — a no-op once the
# database exists. Run as the `litestream` user, with HOURS_DB_PATH set
# (sourced from the shared /etc/litestream/litestream.env).

set -euo pipefail

: "${HOURS_DB_PATH:?HOURS_DB_PATH must be set}"

DB_FILE="${HOURS_DB_PATH}/hours.sqlite"

if [[ -f "${DB_FILE}" ]]; then
  echo "Existing database found at ${DB_FILE} ($(stat -c %s "${DB_FILE}") bytes) — skipping restore"
  exit 0
fi

echo "No existing database at ${DB_FILE} — restoring from litestream"
litestream restore -v -if-replica-exists "${DB_FILE}"

if [[ -f "${DB_FILE}" ]]; then
  chmod 660 "${DB_FILE}"
fi

rm -f "${DB_FILE}.tmp-wal" "${DB_FILE}.tmp-shm"

echo "Restore complete"
