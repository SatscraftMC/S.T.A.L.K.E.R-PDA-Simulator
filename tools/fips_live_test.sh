#!/usr/bin/env bash
# Live FIPS test: two local daemons + tools/fips_peer.py + the real app.
# Proves the FIPS carrier against the real native datagram API (not the mock).
#
#   tools/fips_live_test.sh              # start daemons if needed, run once
#   FIPS_BIN=/path/to/fips tools/fips_live_test.sh
#
# Daemons (when this script starts them) live under /tmp/opencode/fipsd/{a,b}.
# Re-run safely: leftover daemons are reused if their control sockets answer.
# Test ports are 2131/2132 - 2121 belongs to the system daemon
# (tools/fips_system_install.sh) and 2133 to the dev daemon
# (tools/fips_user_start.sh); everything shares one network namespace.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${FIPS_TEST_DIR:-/tmp/opencode/fipsd}"
# the project dist first (survives a wiped /tmp), then the scratch copy
if [[ -z "${FIPS_BIN_DIR:-}" ]]; then
    for d in "$ROOT/../fips-dist"/fips-*-linux-* "$WORK"/fips-*-linux-*; do
        if [[ -x "$d/fips" ]]; then BIN_DIR="$d"; break; fi
    done
fi
BIN_DIR="${FIPS_BIN_DIR:-${BIN_DIR:-}}"
FIPS_BIN="${FIPS_BIN:-$BIN_DIR/fips}"
FIPSC="${FIPSCTL_BIN:-$BIN_DIR/fipsctl}"
APP="${PDA_TEST_BUILD:-$ROOT/build/pda}"
LOGDIR="${FIPS_TEST_LOGDIR:-/tmp/opencode}"
DURATION=20

A_NPUB="npub1x5c49sr6t4feecz26kdgg805n6g7d4jm3pnf2v3hgnkccrnaj3jqds34g3"
B_NPUB="npub17qvq4ygshdkqqah0h5ax80t75jaakg97w7z3ek0utjts4jax622qeqrcl3"

die() { echo "FAIL: $*" >&2; exit 1; }
note() { echo "  PASS  $*"; }

[[ -x "$APP" ]] || die "build the app first: $ROOT/build.sh"
[[ -x "$FIPS_BIN" ]] || die "fips binary not found at $FIPS_BIN (set FIPS_BIN)"

mkdir -p "$WORK/a" "$WORK/b" "$LOGDIR"

# --- identity + config (once) ------------------------------------------------
gen_node() {
  local dir=$1 port=$2 peer_npub=$3 peer_port=$4
  if [[ ! -f "$dir/fips.key" ]]; then
    "$FIPSC" keygen -d "$dir" -f >/dev/null
  fi
  local npub
  npub=$(cat "$dir/fips.pub")
  cat > "$dir/fips.yaml" <<EOF
node:
  identity:
    persistent: true
  control:
    socket_path: $dir/control.sock
  native_api:
    enabled: true
    socket_path: $dir/api.sock
  leaf_only: true
tun:
  enabled: false
dns:
  enabled: false
transports:
  udp:
    bind_addr: "127.0.0.1:$port"
peers:
  - npub: "$peer_npub"
    addresses:
      - transport: udp
        addr: "127.0.0.1:$peer_port"
    connect_policy: auto_connect
EOF
  echo "$npub"
}

alive() {
  "$FIPSC" -s "$1" show status >/dev/null 2>&1
}

A_NPUB=$(gen_node "$WORK/a" 2131 "$B_NPUB" 2132)
B_NPUB=$(gen_node "$WORK/b" 2132 "$A_NPUB" 2131)
# rewrite peer npubs now that both keys exist on first run
gen_node "$WORK/a" 2131 "$B_NPUB" 2132 >/dev/null
gen_node "$WORK/b" 2132 "$A_NPUB" 2131 >/dev/null

if ! alive "$WORK/a/control.sock"; then
  RUST_LOG=info "$FIPS_BIN" -c "$WORK/a/fips.yaml" >"$WORK/a.log" 2>&1 &
  echo $! > "$WORK/a.pid"
fi
if ! alive "$WORK/b/control.sock"; then
  RUST_LOG=info "$FIPS_BIN" -c "$WORK/b/fips.yaml" >"$WORK/b.log" 2>&1 &
  echo $! > "$WORK/b.pid"
fi

# wait for the mesh
for i in $(seq 1 30); do
  pa=$("$FIPSC" -s "$WORK/a/control.sock" show status 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin).get('peer_count',0))" 2>/dev/null || echo 0)
  pb=$("$FIPSC" -s "$WORK/b/control.sock" show status 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin).get('peer_count',0))" 2>/dev/null || echo 0)
  [[ "$pa" -ge 1 && "$pb" -ge 1 ]] && break
  sleep 0.5
done
[[ "${pa:-0}" -ge 1 && "${pb:-0}" -ge 1 ]] || die "daemons did not peer (a=$pa b=$pb); see $WORK/*.log"
note "two daemons meshed (a peers=$pa, b peers=$pb)"

# --- peer + app ---------------------------------------------------------------
PEER_LOG="$LOGDIR/fips_peer_live.log"
APP_LOG="$LOGDIR/chat_fips_live.log"
rm -f "$PEER_LOG" "$APP_LOG"

python3 "$ROOT/tools/fips_peer.py" \
  --api "$WORK/b/api.sock" --ctl "$WORK/b/control.sock" \
  --peer "$A_NPUB" --local-port 4600 --remote-port 4600 \
  --message "anyone got the drop coords" --sender ROOK \
  --duration "$DURATION" >"$PEER_LOG" 2>&1 &
PEER=$!
sleep 0.5
grep -q "listening" "$PEER_LOG" || { cat "$PEER_LOG" >&2; die "peer did not listen"; }

PDA_PREFS="$LOGDIR/fips_live_prefs/prefs.conf" \
PDA_FIPS_SOCK="$WORK/a/api.sock" \
PDA_FIPS_CTL="$WORK/a/control.sock" \
PDA_START_TAB=1 PDA_DEBUG=1 PDA_NAME=Satscraft \
PDA_TEST_SEND="hello from the real mesh" \
PDA_TEST_SEND_IN=4 \
"$APP" >"$APP_LOG" 2>&1 &
APP_PID=$!

cleanup() {
  kill "$APP_PID" "$PEER" 2>/dev/null || true
  wait "$APP_PID" "$PEER" 2>/dev/null || true
}
trap cleanup EXIT

# wait for the exchange (both directions)
ok_in=0 ok_out=0
end=$((SECONDS + 15))
while (( SECONDS < end )); do
  grep -q "recv via FIPS from ROOK: anyone got the drop coords" "$APP_LOG" 2>/dev/null && ok_in=1
  grep -q "from app: hello from the real mesh" "$PEER_LOG" 2>/dev/null && ok_out=1
  (( ok_in && ok_out )) && break
  sleep 0.3
done

[[ $ok_in -eq 1 ]] || { echo "--- app log ---"; grep -E '\[fips\]|\[chat\]' "$APP_LOG" || true; die "app did not receive over FIPS"; }
note "app received over FIPS: anyone got the drop coords"

[[ $ok_out -eq 1 ]] || { echo "--- peer log ---"; cat "$PEER_LOG"; die "peer did not receive the app's message"; }
note "peer received from app: hello from the real mesh"

echo
echo "live FIPS check passed"
