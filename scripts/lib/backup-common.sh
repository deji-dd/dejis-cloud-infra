#!/usr/bin/env bash
# Shared formatting and Discord alerting helpers for the backup scripts.
# Source this file; do not execute it directly.

# Discord embed colours (decimal RGB).
DISCORD_COLOR_SUCCESS=3066993   # green
DISCORD_COLOR_FAILURE=15158332  # red
DISCORD_COLOR_WARNING=15844367  # amber

# human_size <bytes> -> "124.17 MiB (130,204,917 bytes)"
# Non-numeric input is passed through unchanged so alerts can still be sent.
human_size() {
  awk -v b="${1:-}" 'BEGIN {
    if (b !~ /^[0-9]+$/) { printf "%s", b; exit }
    n = b; commas = ""
    while (length(n) > 3) {
      commas = "," substr(n, length(n) - 2) commas
      n = substr(n, 1, length(n) - 3)
    }
    exact = n commas
    split("B KiB MiB GiB TiB PiB", unit, " ")
    i = 1; value = b + 0
    while (value >= 1024 && i < 6) { value /= 1024; i++ }
    if (i == 1) printf "%s bytes", exact
    else printf "%.2f %s (%s bytes)", value, unit[i], exact
  }'
}

# notify_discord_embed <title> <color> <description> [<name> <value> <inline>]...
#
# Posts one Discord embed. Alerting is best-effort: a missing webhook, jq/curl
# missing, or a non-2xx response only logs a warning and never changes the
# backup's exit status. The webhook URL is never printed.
notify_discord_embed() {
  local title="$1" color="$2" description="$3"
  shift 3
  local url="${DISCORD_WEBHOOK_URL:-}"

  if [ -z "${url}" ]; then
    echo "==> Discord notification skipped (DISCORD_WEBHOOK_URL not set)."
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    echo "==> WARNING: curl not found; Discord notification skipped." >&2
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "==> WARNING: jq not found; Discord notification skipped." >&2
    return 0
  fi

  local fields="[]" name value inline
  while [ "$#" -ge 3 ]; do
    name="$1" value="$2" inline="${3:-false}"
    shift 3
    case "${inline}" in true|false) ;; *) inline=false ;; esac
    if ! fields="$(printf '%s' "${fields}" | jq -c \
        --arg n "${name:0:256}" --arg v "${value:0:1024}" \
        --argjson i "${inline}" \
        '. + [{name: $n, value: $v, inline: $i}]')"; then
      echo "==> WARNING: could not build Discord embed fields." >&2
      return 0
    fi
  done

  local payload
  if ! payload="$(jq -n \
      --arg title "${title:0:256}" \
      --arg description "${description:0:4096}" \
      --argjson color "${color}" \
      --argjson fields "${fields}" \
      --arg footer "dejis-cloud · $(hostname)" \
      --arg timestamp "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" \
      '{username: "dejis-cloud backup", allowed_mentions: {parse: []},
        embeds: [{title: $title, description: $description, color: $color,
                  fields: $fields, footer: {text: $footer},
                  timestamp: $timestamp}]}')"; then
    echo "==> WARNING: could not build Discord payload." >&2
    return 0
  fi

  local status
  status="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
    -H 'Content-Type: application/json' -d "${payload}" "${url}" \
    2>/dev/null || true)"
  case "${status}" in
    200|204) echo "==> Discord notification sent (${status})." ;;
    *) echo "==> WARNING: Discord notification failed (HTTP ${status:-?})." >&2 ;;
  esac
  return 0
}
