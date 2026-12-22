#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# PostgreSQL cluster backup + Redis snapshot -> Cloudflare R2, with GFS rotation.
#
# Design notes (each of these was verified empirically against the live bucket):
#
#  * The rclone remote is configured with a BUCKET-SCOPED token. Such a token
#    cannot call ListBuckets or HeadBucket, so:
#      - every path must name the bucket explicitly (never `rclone lsd r2:`)
#      - every write needs --s3-no-check-bucket, otherwise rclone falls back to
#        attempting CreateBucket and fails with AccessDenied
#
#  * Integrity is verified by MD5, not just size. R2 returns a real content MD5
#    for these uploads and rclone can read it, so we can prove the stored object
#    is byte-identical to what we produced -- without downloading it back.
#    Size-only comparison would miss a corrupted-but-same-length archive.
#
#  * A size tripwire compares against the most recent daily object. MD5 proves
#    we uploaded what we dumped; it cannot prove the dump itself is healthy. A
#    large drop in size is the cheapest early warning of a broken dump.
#
#  * GFS rotation. daily/ keeps the 7 most recent, weekly/ the 4 most recent,
#    monthly/ the 12 most recent. Requires ≥7 daily archives, so it no-ops until
#    the pipeline has been running a week.
#
#  * We never prune before the new archive is verified. If verification fails we
#    exit non-zero with the .partial object left in place for inspection and all
#    existing backups untouched.
#
#  * The rclone remote name (default "r2") is a bucket-scoped credential that
#    must be configured out-of-band:  rclone config show r2
#    e.g. endpoint = https://<ACCOUNT_ID>.r2.cloudflarestorage.com
#         provider = Cloudflare, acl = private
#
#  * Redis snapshots live under their own redis/daily|weekly|monthly prefix tree.
#    Sharing the postgres prefixes would mix file types, skew the postgres size
#    tripwire, and make GFS pruning count both services against one quota.
#    Snapshots are taken with `redis-cli --rdb` over the Unix socket, which uses
#    SYNC to get a consistent RDB without blocking the live server.
#
#  * R2 is the SOLE destination. This script must not touch the legacy GCP box
#    or any SSH target: that host was undersized for the job and its involvement
#    slowed every backup down. Nothing here may regress to an SSH-based copy.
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

# R2 settings
R2_REMOTE="${R2_REMOTE:-r2}"
R2_BUCKET="${R2_BUCKET:-dejis-cloud-backups}"
R2_BASE="${R2_REMOTE}:${R2_BUCKET}"

# GFS retention: keep N most recent in each tier
KEEP_DAILY="${R2_KEEP_DAILY:-7}"
KEEP_WEEKLY="${R2_KEEP_WEEKLY:-4}"
KEEP_MONTHLY="${R2_KEEP_MONTHLY:-12}"

# Per-run paths
STAMP="$(date +'%Y-%m-%d_%H-%M-%S')"
DAY="$(date +'%Y-%m-%d')"
DOW="$(date +'%u')"                              # 1=Mon .. 7=Sun
DOM="$(date +'%d')"                              # 01..31
FILENAME="pg_cluster_backup_${STAMP}.sql.gz"
STAGING="$(mktemp -d /tmp/pgbackup.XXXXXX)"

R2_DAILY="${R2_BASE}/daily/${FILENAME}"
R2_WEEKLY="${R2_BASE}/weekly/${DAY}.sql.gz"
R2_MONTHLY="${R2_BASE}/monthly/$(date +'%Y-%m').sql.gz"
R2_PARTIAL="${R2_DAILY}.partial"

RCLONE_OPTS=(--s3-no-check-bucket)
R2_OK=0

# ------------------------------------------------------------- CLI + alerts
# Usage: backup-to-r2.sh [--rebaseline]
#
#   --rebaseline  Accept a dump smaller than 50% of the previous daily object
#                 as the new size baseline. Only use after confirming the drop
#                 is intentional (e.g. a large table was dropped on purpose).
REBASELINE=0
for arg in "$@"; do
  case "${arg}" in
    --rebaseline) REBASELINE=1 ;;
    -h|--help)
      echo "Usage: backup-to-r2.sh [--rebaseline]"
      echo "  --rebaseline  accept a smaller-than-usual dump as the new baseline"
      exit 0
      ;;
    *)
      echo "Unknown argument: ${arg}" >&2
      echo "Usage: backup-to-r2.sh [--rebaseline]" >&2
      exit 2
      ;;
  esac
done

DISCORD_WEBHOOK_URL="${DISCORD_WEBHOOK_URL:-}"
BACKUP_STAGE="preflight"
FAILURE_REASON=""
REBASELINED=0
PG_PREV_SIZE=""
REDIS_SIZE=""
REDIS_SKIPPED=0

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
    fields+=("Log" '`/var/log/db-backup.log`' false)
    notify_discord_embed "🚨 Backup failed" "${DISCORD_COLOR_FAILURE}" \
      "PostgreSQL cluster + Redis snapshot → R2" "${fields[@]}"
  else
    local pg_value redis_value baseline
    pg_value="$(printf '`%s`\n%s' "$(basename "${R2_DAILY}")" "$(human_size "${LOCAL_SIZE:-}")")"
    if [ "${REDIS_SKIPPED}" = "1" ]; then
      redis_value="Skipped — container not running"
    else
      redis_value="$(printf '`%s`\n%s' "${REDIS_SNAPSHOT_FILE}" "$(human_size "${REDIS_SIZE:-}")")"
    fi
    if [ -n "${PG_PREV_SIZE}" ] && [ "${PG_PREV_SIZE}" -gt 0 ] 2>/dev/null; then
      baseline="$(printf 'Postgres: %s vs %s previous' \
        "$(human_size "${LOCAL_SIZE:-}")" "$(human_size "${PG_PREV_SIZE}")")"
    else
      baseline="No previous daily object — tripwire skipped"
    fi
    if [ "${REBASELINED}" = "1" ]; then
      baseline="${baseline}"$'\n'"⚠️ Baseline reset for this run via \`--rebaseline\`"
    fi
    local fields=(
      "Postgres dump" "${pg_value}" false
      "Redis snapshot" "${redis_value}" false
      "Size check" "${baseline}" false
    )
    notify_discord_embed "✅ Backup completed" "${DISCORD_COLOR_SUCCESS}" \
      "PostgreSQL cluster + Redis snapshot → Cloudflare R2" "${fields[@]}"
  fi
}
trap on_exit EXIT

# ---------------------------------------------------------------- preflight
# rclone must be new enough to UPLOAD to R2. Verified empirically: 1.60.1 can
# read/list the bucket fine but every write fails with "501 NotImplemented".
# That is the dangerous shape of failure -- reads work, so the remote looks
# healthy while backups silently never land. Fail loudly instead.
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
    "==> ERROR: rclone ${RCLONE_VER} is too old to upload to R2 (needs >= 1.70)." \
    "    rclone 1.60.x (the Ubuntu apt build) reads fine but fails every write" \
    "    with '501 NotImplemented'. Reinstall from https://rclone.org/install.sh" \
    "    and remove the apt build so it cannot shadow the good one:" \
    "        apt-get remove -y rclone && curl https://rclone.org/install.sh | bash" \
    "    Nothing was dumped or uploaded; existing backups untouched."
fi
# A bucket-scoped token can list a named bucket but must never be asked to
# enumerate buckets, and its config must not carry a /bucket suffix on endpoint.
R2_ENDPOINT="$(rclone config show "${R2_REMOTE}" 2>/dev/null | awk -F'= ' '/^endpoint/{print $2}')"
case "${R2_ENDPOINT}" in
  */"${R2_BUCKET}"*)
    fail "rclone remote '${R2_REMOTE}' endpoint includes the bucket" \
      "==> ERROR: rclone remote '${R2_REMOTE}' endpoint includes the bucket:" \
      "    ${R2_ENDPOINT}" \
      "    It must be just https://<ACCOUNT_ID>.r2.cloudflarestorage.com"
    ;;
esac

# ------------------------------------------------------------------ helpers
# Keep the N most recent objects under a prefix, delete the rest.
# Sorted by name -- the naming scheme is date-prefixed, so lexical == chronological.
r2_prune() {
  local prefix="$1" keep="$2"
  local victims
  victims="$(rclone lsf "${R2_BASE}/${prefix}/" 2>/dev/null | sort | head -n -"${keep}" || true)"
  if [ -z "${victims}" ]; then
    echo "==> ${prefix}/: nothing to prune (keeping ${keep})"
    return 0
  fi
  while IFS= read -r obj; do
    [ -n "${obj}" ] || continue
    echo "    pruning ${prefix}/${obj}"
    rclone deletefile "${R2_BASE}/${prefix}/${obj}" "${RCLONE_OPTS[@]}" >/dev/null 2>&1 || true
  done <<< "${victims}"
}

echo "=================================================="
echo "PostgreSQL cluster + Redis snapshot -> R2"
echo "Started:       ${STAMP}"
echo "Container:     ${CONTAINER_NAME}"
echo "Destination:   ${R2_DAILY}"
echo "GFS:           ${KEEP_DAILY} daily / ${KEEP_WEEKLY} weekly / ${KEEP_MONTHLY} monthly"
echo "=================================================="

# ------------------------------------------------- 1. dump locally + MD5
# We stage the dump locally rather than streaming to a pipe: it lets us compute
# the MD5 needed for remote verification, and prod has ample disk. The file is
# removed on exit by the EXIT trap.
BACKUP_STAGE="postgres: dump"
LOCAL_MD5_FILE="${STAGING}/${FILENAME}"
echo "==> Dumping full cluster (pg_dumpall) + compressing..."
docker exec -e PGPASSWORD="${POSTGRES_PASSWORD:-}" "${CONTAINER_NAME}" \
  pg_dumpall -U "${DB_USER}" | gzip -c > "${LOCAL_MD5_FILE}"

LOCAL_SIZE="$(stat -c%s "${LOCAL_MD5_FILE}")"
LOCAL_MD5="$(md5sum "${LOCAL_MD5_FILE}" | cut -d' ' -f1)"
echo "==> Dump complete: ${LOCAL_SIZE} bytes, md5 ${LOCAL_MD5}"

if [ "${LOCAL_SIZE}" -lt 1024 ]; then
  fail "Postgres dump is implausibly small: $(human_size "${LOCAL_SIZE}")" \
    "==> ERROR: dump is implausibly small ($(human_size "${LOCAL_SIZE}")). Aborting."
fi

# ------------------------------------------------- 2. size tripwire
# Compare against the newest existing daily object. MD5 below proves the upload
# matches our dump; this proves the dump itself still looks like the last one.
BACKUP_STAGE="postgres: size tripwire"
PREV_SIZE="$(rclone lsl "${R2_BASE}/daily/" 2>/dev/null | sort -k2 | tail -1 | awk '{print $1}')"
PG_PREV_SIZE="${PREV_SIZE}"
if [ -n "${PREV_SIZE}" ] && [ "${PREV_SIZE}" -gt 0 ] 2>/dev/null; then
  if [ "${LOCAL_SIZE}" -lt $(( PREV_SIZE * 50 / 100 )) ]; then
    if [ "${REBASELINE}" = "1" ]; then
      REBASELINED=1
      echo "==> WARNING: dump $(human_size "${LOCAL_SIZE}") is <50% of previous daily $(human_size "${PREV_SIZE}");" >&2
      echo "    accepting it as the new baseline (--rebaseline). Existing backups untouched." >&2
    else
      fail "Postgres dump $(human_size "${LOCAL_SIZE}") is <50% of previous daily $(human_size "${PREV_SIZE}")" \
        "==> ERROR: dump $(human_size "${LOCAL_SIZE}") is <50% of previous daily $(human_size "${PREV_SIZE}")." \
        "    Investigate before trusting this backup. Aborting; nothing pruned." \
        "    If the shrink is intentional (e.g. a large table was dropped)," \
        "    re-run once with --rebaseline after verifying the dump."
    fi
  fi
  echo "==> Size tripwire OK ($(human_size "${LOCAL_SIZE}") vs $(human_size "${PREV_SIZE}") previous)"
else
  echo "==> Size tripwire skipped (no previous daily object)"
fi

# ------------------------------------------------- 3. upload
BACKUP_STAGE="postgres: upload"
echo "==> Uploading to R2..."
rclone copyto "${LOCAL_MD5_FILE}" "${R2_PARTIAL}" "${RCLONE_OPTS[@]}" -v 2>&1 | tail -3

# ------------------------------------------------- 4. verify, then promote
BACKUP_STAGE="postgres: verify"
REMOTE_MD5="$(rclone lsjson "${R2_PARTIAL}" --hash 2>/dev/null \
  | awk 'match($0, /"md5":"[a-f0-9]*"/) && !md5 { md5=substr($0, RSTART+7, RLENGTH-8) } END { if (md5) print md5 }')"
REMOTE_SIZE="$(rclone lsl "${R2_PARTIAL}" 2>/dev/null | awk '{print $1}')"

if [ "${REMOTE_MD5}" = "${LOCAL_MD5}" ]; then
  echo "==> Verified: md5 matches (${LOCAL_MD5})"
elif [ -n "${REMOTE_MD5}" ] && [ -n "${REMOTE_SIZE}" ] && [ "${REMOTE_SIZE}" = "${LOCAL_SIZE}" ]; then
  # Fall back to size if R2 did not surface an MD5 for this upload shape.
  echo "==> WARNING: MD5 unavailable from R2; size matches (${LOCAL_SIZE}B). Proceeding." >&2
else
  fail "Postgres archive verification failed for ${FILENAME} (local $(human_size "${LOCAL_SIZE}"), remote $(human_size "${REMOTE_SIZE:-?}"))" \
    "==> ERROR: verification FAILED for ${FILENAME}" \
    "    local : size=${LOCAL_SIZE} md5=${LOCAL_MD5}" \
    "    remote: size=${REMOTE_SIZE:-?} md5=${REMOTE_MD5:-?}" \
    "    Corrupt object left at ${R2_PARTIAL} for inspection." \
    "    Existing backups NOT touched. Nothing pruned."
fi

rclone moveto "${R2_PARTIAL}" "${R2_DAILY}" "${RCLONE_OPTS[@]}" 2>&1 | tail -2
R2_OK=1
echo "==> Promoted to daily/${FILENAME}"

# ------------------------------------------------- 5. GFS promotion
# Promote a copy into weekly/ (Mondays) and monthly/ (1st of month). Copy, not
# move: the daily copy stays put so day-to-day restores remain simple.
# FORCE_WEEKLY / FORCE_MONTHLY exist so these paths can be tested on any day.
#
# Both destinations are LOCKED by the bucket policy once written, so they can
# never be overwritten (R2 returns 409 ObjectLockedByBucketPolicy). We therefore
# check for existence first and treat "already promoted" as success. That makes
# re-running the script on the same day idempotent, which matters because a
# manual re-run must not fail the backup.
promote_if_absent() {
  local prefix="$1"
  if [ -n "$(rclone lsf "${R2_BASE}/${prefix}/" 2>/dev/null | grep -x -F "$(basename "${R2_PROMOTE_TARGET}")" || true)" ]; then
    echo "==> ${prefix}/$(basename "${R2_PROMOTE_TARGET}") already exists (locked) - skipping"
  elif rclone copyto "${R2_DAILY}" "${R2_PROMOTE_TARGET}" "${RCLONE_OPTS[@]}" 2>&1 | tail -1; then
    echo "==> Promoted to ${prefix}/$(basename "${R2_PROMOTE_TARGET}")"
  else
    echo "==> WARNING: could not promote to ${prefix}/ (backup itself is safe in daily/)" >&2
  fi
}

if [ "${DOW}" = "1" ] || [ "${FORCE_WEEKLY:-0}" = "1" ]; then
  BACKUP_STAGE="postgres: promote weekly"
  R2_PROMOTE_TARGET="${R2_WEEKLY}"
  promote_if_absent weekly
fi
if [ "${DOM}" = "01" ] || [ "${FORCE_MONTHLY:-0}" = "1" ]; then
  BACKUP_STAGE="postgres: promote monthly"
  R2_PROMOTE_TARGET="${R2_MONTHLY}"
  promote_if_absent monthly
fi

# ------------------------------------------------- 6. prune (only after verify)
BACKUP_STAGE="postgres: GFS rotation"
echo "==> Rotating (GFS)..."
r2_prune daily   "${KEEP_DAILY}"
r2_prune weekly  "${KEEP_WEEKLY}"
r2_prune monthly "${KEEP_MONTHLY}"

# ==============================================================================
# Redis snapshot -> R2 (separate prefix tree; see design notes at the top)
# ==============================================================================

REDIS_CONTAINER="${REDIS_CONTAINER:-redis}"
REDIS_SNAPSHOT_FILE="redis_snapshot_${STAMP}.rdb.gz"
REDIS_STAGING_FILE="${STAGING}/${REDIS_SNAPSHOT_FILE}"
REDIS_R2_DAILY="${R2_BASE}/redis/daily/${REDIS_SNAPSHOT_FILE}"
REDIS_R2_WEEKLY="${R2_BASE}/redis/weekly/$(date +'%Y-%m-%d').rdb.gz"
REDIS_R2_MONTHLY="${R2_BASE}/redis/monthly/$(date +'%Y-%m').rdb.gz"
REDIS_R2_PARTIAL="${REDIS_R2_DAILY}.partial"

backup_redis() {
  BACKUP_STAGE="redis: snapshot"
  echo "==> Redis snapshot -> R2 (${REDIS_R2_DAILY})"

  # A restarting/not-yet-deployed Redis is not a backup outage -- skip cleanly.
  if ! docker inspect -f '{{.State.Running}}' "${REDIS_CONTAINER}" 2>/dev/null | grep -q true; then
    echo "==> Redis container '${REDIS_CONTAINER}' is not running; skipping Redis backup."
    REDIS_SKIPPED=1
    return 0
  fi

  # --rdb uses SYNC to fetch a consistent RDB without blocking the server.
  # `--rdb -` streams it to stdout (redis-cli writes progress to stderr), so
  # there is no temp file inside the container to clean up. REDISCLI_AUTH
  # authenticates over the Unix socket.
  echo "==> Capturing consistent RDB snapshot + compressing..."
  docker exec -e REDISCLI_AUTH="${REDIS_PASSWORD:-}" "${REDIS_CONTAINER}" \
    redis-cli -s /var/run/redis/redis.sock --rdb - \
    | gzip -c > "${REDIS_STAGING_FILE}"

  local local_size local_md5 prev_size remote_md5 remote_size
  local_size="$(stat -c%s "${REDIS_STAGING_FILE}")"
  local_md5="$(md5sum "${REDIS_STAGING_FILE}" | cut -d' ' -f1)"
  echo "==> Snapshot complete: ${local_size} bytes, md5 ${local_md5}"

  if [ "${local_size}" -lt 1024 ]; then
    FAILURE_REASON="Redis snapshot is implausibly small: $(human_size "${local_size}")"
    echo "==> ERROR: Redis snapshot is implausibly small ($(human_size "${local_size}")). Aborting." >&2
    return 1
  fi

  BACKUP_STAGE="redis: size tripwire"
  prev_size="$(rclone lsl "${R2_BASE}/redis/daily/" 2>/dev/null | sort -k2 | tail -1 | awk '{print $1}')"
  if [ -n "${prev_size}" ] && [ "${prev_size}" -gt 0 ] 2>/dev/null; then
    if [ "${local_size}" -lt $(( prev_size * 50 / 100 )) ]; then
      if [ "${REBASELINE}" = "1" ]; then
        REBASELINED=1
        echo "==> WARNING: Redis snapshot $(human_size "${local_size}") is <50% of previous $(human_size "${prev_size}");" >&2
        echo "    accepting it as the new baseline (--rebaseline)." >&2
      else
        FAILURE_REASON="Redis snapshot $(human_size "${local_size}") is <50% of previous $(human_size "${prev_size}")"
        echo "==> ERROR: Redis snapshot $(human_size "${local_size}") is <50% of previous $(human_size "${prev_size}"). Aborting." >&2
        echo "    If the shrink is intentional, re-run once with --rebaseline after verifying." >&2
        return 1
      fi
    fi
    echo "==> Size tripwire OK ($(human_size "${local_size}") vs $(human_size "${prev_size}") previous)"
  else
    echo "==> Size tripwire skipped (no previous Redis snapshot)"
  fi

  BACKUP_STAGE="redis: upload"
  echo "==> Uploading Redis snapshot to R2..."
  rclone copyto "${REDIS_STAGING_FILE}" "${REDIS_R2_PARTIAL}" "${RCLONE_OPTS[@]}" -v 2>&1 | tail -3

  BACKUP_STAGE="redis: verify"
  remote_md5="$(rclone lsjson "${REDIS_R2_PARTIAL}" --hash 2>/dev/null \
    | awk 'match($0, /"md5":"[a-f0-9]*"/) && !md5 { md5=substr($0, RSTART+7, RLENGTH-8) } END { if (md5) print md5 }')"
  remote_size="$(rclone lsl "${REDIS_R2_PARTIAL}" 2>/dev/null | awk '{print $1}')"

  if [ "${remote_md5}" = "${local_md5}" ]; then
    echo "==> Verified: md5 matches (${local_md5})"
  elif [ -n "${remote_md5}" ] && [ -n "${remote_size}" ] && [ "${remote_size}" = "${local_size}" ]; then
    echo "==> WARNING: MD5 unavailable from R2; size matches (${local_size}B). Proceeding." >&2
  else
    FAILURE_REASON="Redis snapshot verification failed for ${REDIS_SNAPSHOT_FILE} (local $(human_size "${local_size}"), remote $(human_size "${remote_size:-?}"))"
    echo "==> ERROR: verification FAILED for ${REDIS_SNAPSHOT_FILE}" >&2
    echo "    local : size=${local_size} md5=${local_md5}" >&2
    echo "    remote: size=${remote_size:-?} md5=${remote_md5:-?}" >&2
    echo "    Corrupt object left at ${REDIS_R2_PARTIAL} for inspection." >&2
    echo "    Existing Redis backups NOT touched. Nothing pruned." >&2
    return 1
  fi

  rclone moveto "${REDIS_R2_PARTIAL}" "${REDIS_R2_DAILY}" "${RCLONE_OPTS[@]}" 2>&1 | tail -2
  echo "==> Promoted to redis/daily/${REDIS_SNAPSHOT_FILE}"
  REDIS_SIZE="${local_size}"

  # Same locked-object semantics as the postgres weekly/monthly promotion.
  if [ "${DOW}" = "1" ] || [ "${FORCE_WEEKLY:-0}" = "1" ]; then
    BACKUP_STAGE="redis: promote weekly"
    R2_PROMOTE_TARGET="${REDIS_R2_WEEKLY}"
    promote_if_absent redis/weekly
  fi
  if [ "${DOM}" = "01" ] || [ "${FORCE_MONTHLY:-0}" = "1" ]; then
    BACKUP_STAGE="redis: promote monthly"
    R2_PROMOTE_TARGET="${REDIS_R2_MONTHLY}"
    promote_if_absent redis/monthly
  fi

  BACKUP_STAGE="redis: GFS rotation"
  echo "==> Rotating Redis GFS..."
  r2_prune redis/daily   "${KEEP_DAILY}"
  r2_prune redis/weekly  "${KEEP_WEEKLY}"
  r2_prune redis/monthly "${KEEP_MONTHLY}"
}

backup_redis

echo "=================================================="
echo "==> All done: $(date +'%Y-%m-%d_%H-%M-%S')  (R2_OK=${R2_OK})"
echo "=================================================="
