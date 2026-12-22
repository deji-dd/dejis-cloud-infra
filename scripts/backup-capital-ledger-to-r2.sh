#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Hourly money-state subset backup: the Sentinel capital tables -> Cloudflare R2.
#
# This is the fund's "who owns what, and why" state: books/settings, investors
# and lots, the signed cash/unit ledger, positions, orders/fills/outcomes,
# payouts/withdrawals/payment intents, reconciliation issues, audit, access,
# alert state, plus the capital:* worker_state rows (engine/payment/
# reconciliation cursors and alert cooldowns). The nightly cluster dump still
# covers everything; this adds hourly restore points under its own prefix.
#
# Design notes:
#  * Subset only: pg_dump is given the explicit table list below. It includes
#    schema, constraints, indexes and rows for those tables, not the rest of
#    sentinel_db. worker_state is included, then its COPY data is filtered to
#    worker_id LIKE 'capital:%' so other workers' state never lands in this
#    backup or gets overwritten by a restore.
#  * Its own R2 prefix, capital-ledger/hourly/, with its own retention.
#    Default: 720 hourly archives (~30 days).
#  * Same integrity chain as the cluster backup: MD5-verified upload to
#    <name>.partial, promote only after verification, never prune before that.
#  * Size tripwire against the newest hourly archive. A shrinking ledger is a
#    red flag. If the shrink is intentional, verify the dump and re-run once
#    with --rebaseline.
#  * Discord embeds: every failure alerts immediately with the failed stage,
#    exit code and reason. Success posts on the first successful run of each
#    UTC day (detected from the hourly prefix, so a missed/failed first run
#    still gets its success confirmation later). Alerting is best-effort and
#    never changes the backup exit status; the webhook URL is read from
#    DISCORD_WEBHOOK_URL and never logged.
# ==============================================================================

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." 2>/dev/null && pwd || pwd)"

# shellcheck source=scripts/lib/backup-common.sh
source "${SCRIPT_DIR}/lib/backup-common.sh"

# Load .env if present
if [ -f "${REPO_DIR}/.env" ]; then
  set -a
  source "${REPO_DIR}/.env"
  set +a
elif [ -f "./.env" ]; then
  set -a
  source "./.env"
  set +a
fi

# Database settings
CONTAINER_NAME="${POSTGRES_CONTAINER:-postgres}"
DB_USER="${POSTGRES_USER:-postgres}"
LEDGER_DB="${LEDGER_DB:-sentinel_db}"

# Fund money-state tables. Everything needed to answer "who owns what, and why"
# after a restore. Keep this list in sync with the capital schema; the tiny
# alert tables and the filtered capital:* workers are included on purpose.
LEDGER_TABLES=(
  capital_books
  capital_book_configs
  capital_investors
  capital_investor_contacts
  capital_investments
  capital_transactions
  capital_positions
  capital_orders
  capital_fills
  capital_order_outcomes
  capital_payout_obligations
  capital_withdrawal_requests
  capital_withdrawal_quotes
  capital_payment_intents
  capital_reconciliation_issues
  capital_audit_log
  capital_access
  capital_alert_subscriptions
  capital_alert_delivery
  worker_state
)
WORKER_STATE_PREFIX="${WORKER_STATE_PREFIX:-capital:}"

# R2 settings
R2_REMOTE="${R2_REMOTE:-r2}"
R2_BUCKET="${R2_BUCKET:-dejis-cloud-backups}"
R2_BASE="${R2_REMOTE}:${R2_BUCKET}"
LEDGER_PREFIX="${LEDGER_PREFIX:-capital-ledger/hourly}"
KEEP_HOURLY="${R2_KEEP_LEDGER_HOURLY:-720}"

# Per-run paths
STAMP="$(date +'%Y-%m-%d_%H-%M-%S')"
FILENAME="capital_ledger_${STAMP}.sql.gz"
STAGING="$(mktemp -d /tmp/ledgerbackup.XXXXXX)"
LOCAL_FILE="${STAGING}/${FILENAME}"
R2_DAILY="${R2_BASE}/${LEDGER_PREFIX}/${FILENAME}"
R2_PARTIAL="${R2_DAILY}.partial"
RCLONE_OPTS=(--s3-no-check-bucket)

# ------------------------------------------------------------- CLI + alerts
# Usage: backup-capital-ledger-to-r2.sh [--rebaseline]
#
#   --rebaseline  Accept a dump smaller than 50% of the previous hourly archive
#                 as the new size baseline. Only after confirming the drop is
#                 intentional.
REBASELINE=0
for arg in "$@"; do
  case "${arg}" in
    --rebaseline) REBASELINE=1 ;;
    -h|--help)
      echo "Usage: backup-capital-ledger-to-r2.sh [--rebaseline]"
      echo "  --rebaseline  accept a smaller-than-usual dump as the new baseline"
      exit 0
      ;;
    *)
      echo "Unknown argument: ${arg}" >&2
      echo "Usage: backup-capital-ledger-to-r2.sh [--rebaseline]" >&2
      exit 2
      ;;
  esac
done

DISCORD_WEBHOOK_URL="${DISCORD_WEBHOOK_URL:-}"
BACKUP_STAGE="preflight"
FAILURE_REASON=""
REBASELINED=0
PREV_SIZE=""
LOCAL_SIZE=""
LOCAL_MD5=""
TOTAL_ROWS="0"
WORKER_ROWS="0"

cleanup() { rm -rf "${STAGING}"; }

fail() {
  FAILURE_REASON="$1"
  shift
  printf '%s\n' "$@" >&2
  exit 1
}

on_exit() {
  local rc=$?
  cleanup
  if [ "${rc}" -ne 0 ]; then
    local fields=(
      "Stage" "${BACKUP_STAGE}" true
      "Exit code" "${rc}" true
    )
    if [ -n "${FAILURE_REASON}" ]; then
      fields+=("Reason" "${FAILURE_REASON}" false)
    fi
    fields+=("Log" '`/var/log/capital-ledger-backup.log`' false)
    notify_discord_embed "🚨 Capital ledger backup failed" "${DISCORD_COLOR_FAILURE}" \
      "Hourly capital money-state subset → Cloudflare R2" "${fields[@]}"
  else
    # One success embed per UTC day: only the first archive promoted today
    # triggers it. Count exact, promoted filenames so leftover .partial objects
    # cannot suppress the day's success message.
    local day today_count archive baseline
    day="$(date -u +'%Y-%m-%d')"
    today_count="$(rclone lsf "${R2_BASE}/${LEDGER_PREFIX}/" 2>/dev/null \
      | grep -Ec "^capital_ledger_${day}_[0-9]{2}-[0-9]{2}-[0-9]{2}\\.sql\\.gz$" || true)"
    if [ "${today_count}" = "1" ]; then
      archive="$(printf '`%s`\n%s' "${FILENAME}" "$(human_size "${LOCAL_SIZE}")")"
      if [ -n "${PREV_SIZE}" ] && [ "${PREV_SIZE}" -gt 0 ] 2>/dev/null; then
        baseline="$(printf '%s vs %s previous' \
          "$(human_size "${LOCAL_SIZE}")" "$(human_size "${PREV_SIZE}")")"
      else
        baseline="No previous hourly object — tripwire skipped"
      fi
      if [ "${REBASELINED}" = "1" ]; then
        baseline="${baseline}"$'\n'"⚠️ Baseline reset for this run via \`--rebaseline\`"
      fi
      local fields=(
        "Contents" "\`${LEDGER_DB}\` · ${#LEDGER_TABLES[@]} tables · worker_state \`${WORKER_STATE_PREFIX}*\`" false
        "Archive" "${archive}" false
        "Rows" "${TOTAL_ROWS} total · ${WORKER_ROWS} worker_state" true
        "Size check" "${baseline}" false
      )
      notify_discord_embed "✅ Capital ledger backup completed" "${DISCORD_COLOR_SUCCESS}" \
        "Hourly capital money-state subset → Cloudflare R2" "${fields[@]}"
    else
      echo "==> Success notification skipped (${today_count} archive(s) for ${day}; the first successful run of the UTC day sends the success embed)."
    fi
  fi
}
trap on_exit EXIT

# ---------------------------------------------------------------- preflight
if ! command -v rclone >/dev/null 2>&1; then
  fail "rclone not found in PATH" "==> ERROR: rclone not found in PATH. Aborting."
fi
# awk must consume the whole version output: piping it to `head -1` closes the
# pipe early and `set -o pipefail` turns rclone's SIGPIPE into a random
# preflight failure.
RCLONE_VER="$(rclone version 2>/dev/null | awk 'NR==1 {print $2}' | tr -d 'v')"
RCLONE_MAJOR="${RCLONE_VER%%.*}"
RCLONE_MINOR="$(echo "${RCLONE_VER}" | cut -d. -f2)"
if [ "${RCLONE_MAJOR:-0}" -lt 1 ] 2>/dev/null || \
   { [ "${RCLONE_MAJOR:-0}" -eq 1 ] && [ "${RCLONE_MINOR:-0}" -lt 70 ]; } 2>/dev/null; then
  fail "rclone ${RCLONE_VER} is too old (needs >= 1.70)" \
    "==> ERROR: rclone ${RCLONE_VER} is too old to upload to R2 (needs >= 1.70)."
fi
R2_ENDPOINT="$(rclone config show "${R2_REMOTE}" 2>/dev/null | awk -F'= ' '/^endpoint/{print $2}')"
case "${R2_ENDPOINT}" in
  */"${R2_BUCKET}"*)
    fail "rclone remote '${R2_REMOTE}' endpoint includes the bucket" \
      "==> ERROR: rclone remote '${R2_REMOTE}' endpoint includes the bucket:" \
      "    ${R2_ENDPOINT}" \
      "    It must be just https://<ACCOUNT_ID>.r2.cloudflarestorage.com"
    ;;
esac

case "${LEDGER_DB}" in
  *[!a-zA-Z0-9_]*) fail "invalid LEDGER_DB name: ${LEDGER_DB}" "==> ERROR: invalid LEDGER_DB: ${LEDGER_DB}" ;;
esac

echo "=================================================="
echo "Hourly capital money-state subset -> R2"
echo "Started:       ${STAMP} UTC"
echo "Source:        ${LEDGER_DB} (${#LEDGER_TABLES[@]} tables)"
echo "Destination:   ${R2_DAILY}"
echo "Retention:     ${KEEP_HOURLY} hourly archives"
echo "=================================================="

# ----------------------------------------------------------- 1. dump subset
BACKUP_STAGE="ledger: dump"
echo "==> Dumping ${#LEDGER_TABLES[@]} money-state tables + compressing..."
PG_DUMP_ARGS=()
for t in "${LEDGER_TABLES[@]}"; do
  PG_DUMP_ARGS+=(--table="public.${t}")
done

# worker_state holds every worker's state; keep only the capital:* rows. The
# filter runs on the pg_dump stream so schema and data come from one consistent
# snapshot. COPY text never spans lines, so the first tab-separated column is
# always worker_id.
docker exec -e PGPASSWORD="${POSTGRES_PASSWORD:-}" "${CONTAINER_NAME}" \
  pg_dump -U "${DB_USER}" -d "${LEDGER_DB}" "${PG_DUMP_ARGS[@]}" \
  --lock-wait-timeout=30000 \
  | awk -v prefix="${WORKER_STATE_PREFIX}" '
      /^COPY public\.worker_state \(/ { in_ws = 1; saw_ws = 1; print; next }
      in_ws {
        if ($0 == "\\.") { in_ws = 0; print; next }
        if (index($0, prefix) == 1) { print }
        next
      }
      { print }
      END { if (!saw_ws) exit 3 }
    ' \
  | gzip -c > "${LOCAL_FILE}"

LOCAL_SIZE="$(stat -c%s "${LOCAL_FILE}")"
LOCAL_MD5="$(md5sum "${LOCAL_FILE}" | cut -d' ' -f1)"
echo "==> Dump complete: $(human_size "${LOCAL_SIZE}"), md5 ${LOCAL_MD5}"

if [ "${LOCAL_SIZE}" -lt 1024 ]; then
  fail "Capital ledger dump is implausibly small: $(human_size "${LOCAL_SIZE}")" \
    "==> ERROR: dump is implausibly small ($(human_size "${LOCAL_SIZE}")). Aborting."
fi

# Refuse a dump that silently matched no table (pg_dump -t can exit 0 with an
# empty archive if a table name is wrong). Verify every requested table has a
# COPY block, and that worker_state kept its capital:* rows.
gzip -dc "${LOCAL_FILE}" > "${STAGING}/dump.sql"
MISSING_TABLES=""
for t in "${LEDGER_TABLES[@]}"; do
  if ! grep -q "^COPY public\.${t} (" "${STAGING}/dump.sql"; then
    MISSING_TABLES="${MISSING_TABLES:+${MISSING_TABLES}, }${t}"
  fi
done
if [ -n "${MISSING_TABLES}" ]; then
  fail "Dump is missing COPY data for: ${MISSING_TABLES}" \
    "==> ERROR: dump has no COPY block for: ${MISSING_TABLES}. Aborting."
fi
TOTAL_ROWS="$(awk '/^COPY public\./ { in_copy = 1; next } in_copy && $0 == "\\." { in_copy = 0; next } in_copy { n++ } END { print n + 0 }' "${STAGING}/dump.sql")"
WORKER_ROWS="$(awk '/^COPY public\.worker_state \(/ { in_ws = 1; next } in_ws && $0 == "\\." { in_ws = 0; next } in_ws { n++ } END { print n + 0 }' "${STAGING}/dump.sql")"
if [ "${WORKER_ROWS}" -lt 1 ]; then
  fail "Dump contains no worker_state rows starting with ${WORKER_STATE_PREFIX}" \
    "==> ERROR: worker_state has no ${WORKER_STATE_PREFIX}* rows in the dump. Aborting."
fi
echo "==> Verified subset: ${#LEDGER_TABLES[@]} tables, ${TOTAL_ROWS} rows (${WORKER_ROWS} filtered worker_state rows)"

# ------------------------------------------------------------ 2. size tripwire
# Compare against the newest existing hourly object. An append-only finance
# ledger should not shrink; a drop means the dump is suspect.
BACKUP_STAGE="ledger: size tripwire"
PREV_SIZE="$(rclone lsl "${R2_BASE}/${LEDGER_PREFIX}/" 2>/dev/null | sort -k2 | tail -1 | awk '{print $1}')"
if [ -n "${PREV_SIZE}" ] && [ "${PREV_SIZE}" -gt 0 ] 2>/dev/null; then
  if [ "${LOCAL_SIZE}" -lt $(( PREV_SIZE * 50 / 100 )) ]; then
    if [ "${REBASELINE}" = "1" ]; then
      REBASELINED=1
      echo "==> WARNING: dump $(human_size "${LOCAL_SIZE}") is <50% of previous hourly $(human_size "${PREV_SIZE}");" >&2
      echo "    accepting it as the new baseline (--rebaseline). Existing backups untouched." >&2
    else
      fail "Capital ledger dump $(human_size "${LOCAL_SIZE}") is <50% of previous hourly $(human_size "${PREV_SIZE}")" \
        "==> ERROR: dump $(human_size "${LOCAL_SIZE}") is <50% of previous hourly $(human_size "${PREV_SIZE}")." \
        "    Investigate before trusting this backup. Aborting; nothing pruned." \
        "    If the shrink is intentional, verify the dump and re-run once with --rebaseline."
    fi
  fi
  echo "==> Size tripwire OK ($(human_size "${LOCAL_SIZE}") vs $(human_size "${PREV_SIZE}") previous)"
else
  echo "==> Size tripwire skipped (no previous hourly object)"
fi

# ---------------------------------------------------------------- 3. upload
BACKUP_STAGE="ledger: upload"
echo "==> Uploading to R2..."
rclone copyto "${LOCAL_FILE}" "${R2_PARTIAL}" "${RCLONE_OPTS[@]}" -v 2>&1 | tail -3

# ------------------------------------------------------- 4. verify + promote
BACKUP_STAGE="ledger: verify"
REMOTE_MD5="$(rclone lsjson "${R2_PARTIAL}" --hash 2>/dev/null \
  | awk 'match($0, /"md5":"[a-f0-9]*"/) && !md5 { md5=substr($0, RSTART+7, RLENGTH-8) } END { if (md5) print md5 }')"
REMOTE_SIZE="$(rclone lsl "${R2_PARTIAL}" 2>/dev/null | awk '{print $1}')"

if [ "${REMOTE_MD5}" = "${LOCAL_MD5}" ]; then
  echo "==> Verified: md5 matches (${LOCAL_MD5})"
elif [ -n "${REMOTE_MD5}" ] && [ -n "${REMOTE_SIZE}" ] && [ "${REMOTE_SIZE}" = "${LOCAL_SIZE}" ]; then
  echo "==> WARNING: MD5 unavailable from R2; size matches ($(human_size "${LOCAL_SIZE}")). Proceeding." >&2
else
  fail "Capital ledger archive verification failed for ${FILENAME} (local $(human_size "${LOCAL_SIZE}"), remote $(human_size "${REMOTE_SIZE:-?}"))" \
    "==> ERROR: verification FAILED for ${FILENAME}" \
    "    local : size=${LOCAL_SIZE} md5=${LOCAL_MD5}" \
    "    remote: size=${REMOTE_SIZE:-?} md5=${REMOTE_MD5:-?}" \
    "    Corrupt object left at ${R2_PARTIAL} for inspection." \
    "    Existing ledger backups NOT touched. Nothing pruned."
fi

rclone moveto "${R2_PARTIAL}" "${R2_DAILY}" "${RCLONE_OPTS[@]}" 2>&1 | tail -2
echo "==> Promoted to ${LEDGER_PREFIX}/${FILENAME}"

# -------------------------------------------------------------- 5. rotation
BACKUP_STAGE="ledger: rotation"
echo "==> Rotating hourly ledger archives (keeping ${KEEP_HOURLY})..."
VICTIMS="$(rclone lsf "${R2_BASE}/${LEDGER_PREFIX}/" 2>/dev/null | sort | head -n -"${KEEP_HOURLY}" || true)"
if [ -z "${VICTIMS}" ]; then
  echo "==> ${LEDGER_PREFIX}/: nothing to prune (keeping ${KEEP_HOURLY})"
else
  while IFS= read -r obj; do
    [ -n "${obj}" ] || continue
    echo "    pruning ${LEDGER_PREFIX}/${obj}"
    rclone deletefile "${R2_BASE}/${LEDGER_PREFIX}/${obj}" "${RCLONE_OPTS[@]}" >/dev/null 2>&1 || true
  done <<< "${VICTIMS}"
fi

echo "=================================================="
echo "==> All done: $(date +'%Y-%m-%d_%H-%M-%S') UTC"
echo "=================================================="
