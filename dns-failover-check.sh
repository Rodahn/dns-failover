#!/bin/bash
#
# dns-failover-check.sh — pick the best reachable DNS server for the
# default-route link and make systemd-resolved use it.
#
# Policy: candidates are tried in order; the first one that answers its probe
# with the expected answer wins. DHCP advertises the last-resort resolver
# (192.168.8.2), so this unit *promotes* a host to the filtering resolver
# (192.168.8.8) while it works, and lets it fall back when it does not.
#
# Idempotent: it reconciles on every run, so a DHCP renewal that resets the
# link's DNS is corrected on the next tick. It never edits configuration files
# and never restarts systemd-resolved.
#
# Modes:
#   (none)     apply the decision (default; needs root)
#   --check    probe and report, change nothing
#   --dry-run  probe, report the decision and the action it would take
#
# Exit codes:
#   0  current state is what policy wants (or a change was applied and verified)
#   2  no candidate answered; the link was left untouched
#   3  a change was attempted but could not be applied/verified
#
set -uo pipefail

CONF=${DNS_FAILOVER_CONF:-/etc/dns-failover.conf}

# Defaults (a config file may override them; see dns-failover.conf.example).
#   "ip|probe-name|expected-answer"  — "any" accepts any non-empty answer
CANDIDATES=(
    "192.168.8.8|freya.lan.bastionestate.com|192.168.8.8"
    "192.168.8.2|freya.lan.bastionestate.com|192.168.8.8"
)
TIMEOUT=1
TRIES=1
STATE_DIR=/var/lib/dns-failover
STATE_FILE=$STATE_DIR/state
LOCK_FILE=/run/dns-failover.lock
MODE=apply

usage() {
    cat <<'EOF'
usage: dns-failover-check.sh [--check|--dry-run]

  --check    probe the candidates and report; change nothing
  --dry-run  report the decision and the action that would be taken

Environment:
  DNS_FAILOVER_CONF  alternate config file (default /etc/dns-failover.conf)
  IFACE              force the interface instead of deriving it from the route
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check)   MODE=check ;;
        --dry-run) MODE=dry-run ;;
        -h|--help) usage; exit 0 ;;
        *) echo "dns-failover-check.sh: unknown option '$1'" >&2; usage >&2; exit 64 ;;
    esac
    shift
done

# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"

log() {
    logger -t dns-failover "$*" 2>/dev/null
    printf '%s\n' "$*"
}

die() {
    log "ERROR: $*"
    exit 3
}

# One instance at a time. The timer is serialised by systemd, manual runs are not.
if [ "$MODE" = apply ] && command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE" || die "cannot open lock file $LOCK_FILE"
    flock -n 9 || { log "another run is active; skipping"; exit 0; }
fi

# Interface carrying the traffic to the candidates; a VPN default route would
# otherwise be picked up instead of the LAN link.
detect_iface() {
    if [ -n "${IFACE:-}" ]; then
        printf '%s' "$IFACE"
        return
    fi
    local c ip dev
    for c in "${CANDIDATES[@]}"; do
        ip=${c%%|*}
        dev=$(ip -4 route get "$ip" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
        if [ -n "$dev" ]; then
            printf '%s' "$dev"
            return
        fi
    done
    ip -4 route show default 2>/dev/null | awk '/default/ {print $5; exit}'
}

# probe <ip> <name> <expected>; success only when the answer is the expected one
probe() {
    local ip=$1 name=$2 expect=$3 out
    out=$(dig +short +timeout="$TIMEOUT" +tries="$TRIES" @"$ip" "$name" 2>/dev/null) || return 1
    [ -n "$out" ] || return 1
    if [ "$expect" = any ]; then
        return 0
    fi
    printf '%s\n' "$out" | grep -qxF "$expect"
}

# link_dns <iface> -> space-separated server list ("" when none)
link_dns() {
    resolvectl dns "$1" 2>/dev/null | sed -n 's/^[^:]*: *//p' | tr -s ' ' | sed 's/^ *//; s/ *$//'
}

set_dns() {
    resolvectl dns "$1" "$2" >/dev/null 2>&1 || die "resolvectl dns $1 $2 failed"
    resolvectl flush-caches >/dev/null 2>&1 || true
}

record_state() {
    [ "$MODE" = apply ] || return 0
    install -d -m 0755 "$STATE_DIR" 2>/dev/null || return 0
    printf '%s\n' "$1" > "$STATE_FILE" 2>/dev/null || true
}

IF=$(detect_iface)
[ -n "$IF" ] || die "no interface found (no route to any candidate, no default route)"

if ! ip link show "$IF" 2>/dev/null | grep -q 'state UP'; then
    log "$IF is not up; nothing to do"
    exit 0
fi
if ! ip -4 addr show "$IF" 2>/dev/null | grep -q 'inet '; then
    log "$IF has no IPv4 address; nothing to do"
    exit 0
fi

chosen=""
probe_name=""
probe_expect=""
for c in "${CANDIDATES[@]}"; do
    ip=${c%%|*}
    rest=${c#*|}
    name=${rest%%|*}
    expect=${rest#*|}
    if probe "$ip" "$name" "$expect"; then
        chosen=$ip
        probe_name=$name
        probe_expect=$expect
        break
    fi
done

cur=$(link_dns "$IF")
prev=$(cat "$STATE_FILE" 2>/dev/null || true)

case "$MODE" in
    check)
        if [ -z "$chosen" ]; then
            log "no candidate answered; link $IF is on: ${cur:-none}"
            exit 2
        fi
        log "best reachable candidate: $chosen (link $IF is on: ${cur:-none})"
        exit 0
        ;;
    dry-run)
        if [ -z "$chosen" ]; then
            log "no candidate answered; would leave link $IF on: ${cur:-none}"
            exit 2
        fi
        if [ "$cur" = "$chosen" ]; then
            log "already on $chosen"
            exit 0
        fi
        log "DRY RUN: would run resolvectl dns $IF $chosen (was: ${cur:-none})"
        exit 0
        ;;
esac

if [ -z "$chosen" ]; then
    log "no candidate answered; leaving link $IF on: ${cur:-none}"
    record_state none
    exit 2
fi

if [ "$cur" = "$chosen" ]; then
    if [ -n "$prev" ] && [ "$prev" != none ] && [ "$prev" != "$chosen" ]; then
        log "restored $IF to $chosen (it had drifted or DHCP reset it)"
    fi
    record_state "$chosen"
    exit 0
fi

set_dns "$IF" "$chosen"
now=$(link_dns "$IF")
[ "$now" = "$chosen" ] || die "set $chosen on $IF but resolvectl reports '${now:-none}'"

# End-to-end confirmation through the stub (127.0.0.53). A warning only: the
# switch has already been verified above and must not be rolled back on one
# slow lookup.
stub=$(dig +short +timeout="$TIMEOUT" +tries="$TRIES" "$probe_name" 2>/dev/null)
if [ -n "$probe_expect" ] && [ "$probe_expect" != any ] \
   && ! printf '%s\n' "$stub" | grep -qxF "$probe_expect"; then
    log "warning: stub lookup for $probe_name did not return $probe_expect after switching to $chosen"
fi

log "switched $IF from ${cur:-none} to $chosen (probe $probe_name answered)"
record_state "$chosen"
exit 0
