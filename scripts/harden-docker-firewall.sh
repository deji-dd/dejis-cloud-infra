#!/usr/bin/env bash
# Harden Docker's published-port ingress with a persistent DOCKER-USER rule.
#
# Context (security audit 2026-12-24, C5): Docker inserts its own DNAT/ACCEPT
# rules before UFW, so any container port published on 0.0.0.0 bypasses the
# host firewall (UFW's default-deny never sees it). The app ports are being
# rebound to 127.0.0.1; this chain is defence-in-depth so a future accidental
# `ports: "3002:3002"` is still not reachable from the public internet.
#
# What it does: creates the DEJIS-DOCKER-INGRESS chain and jumps to it first
# from DOCKER-USER (IPv4 and IPv6). It RETURNs only for:
#   - already established/related flows (replies to container egress);
#   - loopback (lo);
#   - the tailnet (tailscale0) — private admin access stays possible, matching
#     UFW's existing `allow on tailscale0` policy;
#   - traffic entering from Docker's own bridges (docker0, br-*) so containers
#     can still reach the internet and other containers.
# Everything else (i.e. new connections arriving on the public interface, or
# any other interface) is DROPped. Container egress is unaffected.
#
# Usage (as root):
#   ./scripts/harden-docker-firewall.sh apply   # add/replace rules now
#   ./scripts/harden-docker-firewall.sh remove  # remove chain + its jump
#   ./scripts/harden-docker-firewall.sh status  # print current rules
#
# Persistence: systemd/system/dejis-docker-firewall.service runs `apply`
# after docker.service at boot. Install/enable it manually (see README
# "Host firewall: DOCKER-USER default drop").
#
# Rollback: `remove`, or `systemctl disable --now dejis-docker-firewall`.
# Only the DEJIS-DOCKER-INGRESS chain and its DOCKER-USER jumps are touched;
# any other DOCKER-USER rules are preserved.

set -euo pipefail

readonly CHAIN="DEJIS-DOCKER-INGRESS"
# Ingress that stays allowed. Keep in sync with the host's network layout:
#   lo          host-local / loopback traffic
#   tailscale0  private admin tailnet (UFW already allows it)
#   docker0     default Docker bridge
#   br-+        user-defined Docker bridge networks (sentinel_*, etc.)
readonly ALLOW_INGRESS=(lo tailscale0 docker0 'br-+')

readonly IPTABLES="${IPTABLES:-iptables}"
readonly IP6TABLES="${IP6TABLES:-ip6tables}"

usage() {
  sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

# Print the iptables command that can operate on a family's DOCKER-USER chain,
# or return 1 if that family is unavailable / Docker has not created the chain.
family_tool() {
  local family="$1" tool
  if [ "$family" = 4 ]; then
    tool="$IPTABLES"
  else
    tool="$IP6TABLES"
  fi
  command -v "$tool" >/dev/null 2>&1 || return 1
  "$tool" -w 5 -S DOCKER-USER >/dev/null 2>&1 || return 1
  printf '%s\n' "$tool"
}

apply_family() {
  local family="$1" tool
  tool="$(family_tool "$family")" || {
    echo "==> IPv$family: DOCKER-USER unavailable, skipping"
    return 0
  }

  # Rebuild our chain from scratch. `-N` is idempotent with `|| true`.
  "$tool" -w 5 -N "$CHAIN" 2>/dev/null || true
  "$tool" -w 5 -F "$CHAIN"

  # Replies to connections initiated by containers must keep working.
  "$tool" -w 5 -A "$CHAIN" -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
  local iface
  for iface in "${ALLOW_INGRESS[@]}"; do
    "$tool" -w 5 -A "$CHAIN" -i "$iface" -j RETURN
  done
  "$tool" -w 5 -A "$CHAIN" -j DROP

  # Make sure our jump is the first rule in DOCKER-USER. Remove any previous
  # jumps first so re-runs cannot stack duplicates.
  while "$tool" -w 5 -C DOCKER-USER -j "$CHAIN" 2>/dev/null; do
    "$tool" -w 5 -D DOCKER-USER -j "$CHAIN"
  done
  "$tool" -w 5 -I DOCKER-USER 1 -j "$CHAIN"

  echo "==> IPv$family: installed DOCKER-USER jump -> $CHAIN"
}

remove_family() {
  local family="$1" tool
  tool="$(family_tool "$family")" || {
    echo "==> IPv$family: DOCKER-USER unavailable, nothing to remove"
    return 0
  }

  while "$tool" -w 5 -C DOCKER-USER -j "$CHAIN" 2>/dev/null; do
    "$tool" -w 5 -D DOCKER-USER -j "$CHAIN"
  done
  if "$tool" -w 5 -S "$CHAIN" >/dev/null 2>&1; then
    "$tool" -w 5 -F "$CHAIN" || true
    "$tool" -w 5 -X "$CHAIN"
    echo "==> IPv$family: removed $CHAIN"
  else
    echo "==> IPv$family: $CHAIN not present"
  fi
}

show_family() {
  local family="$1" tool
  tool="$(family_tool "$family")" || {
    echo "==> IPv$family: DOCKER-USER unavailable"
    return 0
  }
  echo "==> IPv$family DOCKER-USER:"
  "$tool" -w 5 -S DOCKER-USER
  echo "==> IPv$family $CHAIN:"
  "$tool" -w 5 -S "$CHAIN" 2>/dev/null || echo "(chain not present)"
}

main() {
  local action="${1:-apply}"
  case "$action" in
    apply)
      apply_family 4
      apply_family 6
      echo
      echo "Ingress to Docker-published ports is now allowed only from: lo, tailscale0, docker0, br-*."
      echo "Verify from an external host that formerly public ports no longer answer."
      ;;
    remove)
      remove_family 4
      remove_family 6
      echo "DOCKER-USER ingress filtering removed (Docker's default published-port behaviour restored)."
      ;;
    status)
      show_family 4
      show_family 6
      ;;
    -h|--help|help)
      usage 0
      ;;
    *)
      echo "Unknown action: $action (expected apply|remove|status)" >&2
      usage 1
      ;;
  esac
}

main "$@"
