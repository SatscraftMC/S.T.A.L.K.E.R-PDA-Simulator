#!/usr/bin/env bash
# User-level `fips` daemon for the sandboxed-IDE environment: plan B's
# sibling for a place with no root and a private /run.
#
#   tools/fips_user_start.sh          # start (idempotent), print the sockets
#
# WHY THIS EXISTS: the IDE runs inside a flatpak sandbox with its own /run
# and its own XDG_RUNTIME_DIR, so it can never see the host's /run/fips
# sockets from fips_system_install.sh. The daemon and the PDA app resolve
# the socket with the SAME chain - /run/fips, then $XDG_RUNTIME_DIR/fips,
# then /tmp/fips-api.sock - so a plain user-level daemon started here lands
# on $XDG_RUNTIME_DIR/fips/api.sock and the app finds it with zero
# environment, exactly like the system install.
#
# ONLY inside the IDE sandbox. On the host and on the Pi run
# fips_system_install.sh instead. Never run this script in two places at
# once: they share ~/.config/fips/fips.key (one npub) and the network
# namespace, and a duplicate npub on the mesh is a real fault.
#
# Config:  ~/.config/fips/fips.yaml   (key: fips.key, log: fips.log)
# Ports:   UDP 2133 - 2121 is the system daemon, 2131/2132 the live test
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
note() { echo "  -> $*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"                       # the app dir
PROJECT_ROOT="$(cd "$ROOT/.." && pwd)"

CONFIG_DIR="${FIPS_USER_CONFIG_DIR:-$HOME/.config/fips}"
CONFIG="$CONFIG_DIR/fips.yaml"
LOG="$CONFIG_DIR/fips.log"
PIDFILE="$CONFIG_DIR/fips.pid"
UDP_PORT=2133

# --- binaries: FIPS_BIN, then the project dist, then PATH ---------------------
FIPS_BIN="${FIPS_BIN:-}"
FIPSC="${FIPSCTL_BIN:-}"
if [[ -z "$FIPS_BIN" ]]; then
    for d in "$PROJECT_ROOT"/fips-dist/fips-*-linux-*; do
        if [[ -x "$d/fips" ]]; then FIPS_BIN="$d/fips"; FIPSC="$d/fipsctl"; break; fi
    done
fi
if [[ -z "$FIPS_BIN" ]] && command -v fips >/dev/null 2>&1; then
    FIPS_BIN="$(command -v fips)"
    FIPSC="$(command -v fipsctl || true)"
fi
[[ -n "$FIPS_BIN" && -x "$FIPS_BIN" ]] ||
    die "no fips binary - untar fips-<ver>-linux-*.tar.gz into $PROJECT_ROOT/fips-dist/"
FIPSC="${FIPSC:-$(dirname "$FIPS_BIN")/fipsctl}"

# --- socket paths, the daemon's own resolution chain --------------------------
ctl_sock() {
    if [[ -d /run/fips ]]; then echo /run/fips/control.sock
    elif [[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR}" ]]; then echo "$XDG_RUNTIME_DIR/fips/control.sock"
    else echo /tmp/fips-control.sock; fi
}
api_sock() {
    if [[ -d /run/fips ]]; then echo /run/fips/api.sock
    elif [[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR}" ]]; then echo "$XDG_RUNTIME_DIR/fips/api.sock"
    else echo /tmp/fips-api.sock; fi
}
CTL="$(ctl_sock)"
API="$(api_sock)"

alive() { [[ -x "$FIPSC" ]] && "$FIPSC" -s "$CTL" show status >/dev/null 2>&1; }

if alive; then
    echo "already running:"
    echo "  api   $API"
    echo "  ctl   $CTL"
    echo "  npub  $(cat "$CONFIG_DIR/fips.pub" 2>/dev/null || echo '?')"
    exit 0
fi

mkdir -p "$CONFIG_DIR"

# --- config (written once; edit by hand afterwards) ---------------------------
if [[ ! -f "$CONFIG" ]]; then
    # cross-peer with the system daemon, when it exists (host view or the
    # sandbox's /run/host view of the host /etc)
    SYSTEM_PUB=""
    for p in /run/host/etc/fips/fips.pub /etc/fips/fips.pub; do
        if [[ -f "$p" ]]; then SYSTEM_PUB="$(tr -d '[:space:]' < "$p")"; break; fi
    done
    CROSS_PEER=""
    if [[ -n "$SYSTEM_PUB" ]]; then
        CROSS_PEER="
  - npub: \"$SYSTEM_PUB\"
    alias: \"system\"
    addresses:
      - transport: udp
        addr: \"127.0.0.1:2121\"
    connect_policy: auto_connect"
    fi
    cat > "$CONFIG" <<EOF
# managed-by: fips_user_start.sh - written once; edit by hand afterwards
node:
  identity:
    persistent: true          # $CONFIG_DIR/fips.key -> stable npub
  leaf_only: true
  native_api:
    enabled: true             # the PDA app's door (upstream: experimental, off)
dns:
  enabled: false              # the system daemon owns ::1:5354
tun:
  enabled: false
transports:
  udp:
    bind_addr: "0.0.0.0:$UDP_PORT"   # 2121 = system, 2131/2132 = live test
peers:
  - npub: "npub1qmc3cvfz0yu2hx96nq3gp55zdan2qclealn7xshgr448d3nh6lks7zel98"
    alias: "test-us01"        # the public test mesh
    addresses:
      - transport: udp
        addr: "test-us01.fips.network:2121"
    connect_policy: auto_connect${CROSS_PEER}
EOF
    note "wrote $CONFIG"
fi

# --- start --------------------------------------------------------------------
# setsid: a plain `nohup ... &` stays in this shell's process group, and the
# harness SIGTERMs the group when the command that started it ends (observed
# once - the daemon died 7 s after launch). A new session survives that.
setsid nohup "$FIPS_BIN" -c "$CONFIG" >>"$LOG" 2>&1 < /dev/null &
echo $! > "$PIDFILE"

for _ in $(seq 1 20); do
    [[ -S "$CTL" ]] && break
    sleep 0.5
done
[[ -S "$CTL" ]] || die "control socket $CTL never appeared - tail $LOG"

echo "fips is up (dev daemon):"
echo "  api   $API"
echo "  ctl   $CTL"
echo "  npub  $(cat "$CONFIG_DIR/fips.pub" 2>/dev/null || echo '(pending first start)')"
echo "  port  udp $UDP_PORT, mesh test-us01.fips.network:2121"
echo "  log   $LOG"
sleep 1
if [[ -x "$FIPSC" ]]; then
    PEERS=$("$FIPSC" -s "$CTL" show status 2>/dev/null |
            python3 -c "import sys,json; print(json.load(sys.stdin).get('peer_count','?'))" 2>/dev/null || echo '?')
    echo "  peers $PEERS (takes a few seconds to dial the public mesh)"
fi
