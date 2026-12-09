#!/usr/bin/env bash
# System install of the `fips` daemon - the PDA's mesh backend (plan B).
# The same recipe runs on the desktop and on the Pi: vendor install + the
# PDA's own config + the `fips` group + the public test mesh.
#
#   sudo tools/fips_system_install.sh [dist-dir]
#
# Run it from a SYSTEM terminal. An IDE-integrated terminal is a flatpak
# sandbox with no sudo - it cannot install anything.
#
# What it does on top of the vendor install.sh:
#   * writes /etc/fips/fips.yaml (marker: managed-by) with:
#       - persistent identity -> /etc/fips/fips.key, a stable npub
#       - node.native_api.enabled: true  (the app's door into the daemon;
#         experimental and OFF by default upstream)
#       - leaf only, UDP 0.0.0.0:2121, no tun
#       - Nostr rendezvous (tier 2): node.rendezvous.nostr.enabled +
#         transports.udp.advertise_on_nostr with public: false -> the node
#         publishes a udp:nat advert (NO ip in it) to the default relays, so
#         a configured peer can reach it by npub alone across NATs
#       - static peer: the public test mesh, test-us01.fips.network:2121
#         (static DNS only - nothing to resolve for a stable server)
#       - cross-peer with the dev daemon (127.0.0.1:2133) when
#         ~/.config/fips/fips.pub exists - static LAN addr first, then a
#         "nat" hole-punch address, then via_nostr advert endpoints; that is
#         what lets a host-side PDA instance and an IDE-side PDA instance
#         talk to each other, and what will let a laptop on another network
#         find this machine by npub
#   * adds the invoking user to the `fips` group (the sockets are
#     root:fips 0770 - without the group the app gets "daemon busy")
#   * restarts fips.service and waits for /run/fips/api.sock
#
# The app needs no environment afterwards: its socket resolution
# (src/chat/fips.c resolve_paths) and the daemon's agree - /run/fips when
# that directory exists, $XDG_RUNTIME_DIR/fips otherwise.
#
# Idempotent: re-running refreshes the managed config and restarts.
# The vendor dist is expected at <project>/fips-dist/fips-<ver>-linux-*
# (on the Pi, untar linux-aarch64.tar.gz there; pass the dir as $1 or
# FIPS_DIST to override).
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
note() { echo "  -> $*"; }

[[ $(id -u) -eq 0 ]] || die "run with sudo, from a system terminal"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# --- vendor distribution ------------------------------------------------------
DIST="${FIPS_DIST:-${1:-}}"
if [[ -z "$DIST" ]]; then
    for d in "$PROJECT_ROOT"/fips-dist/fips-*-linux-*; do
        if [[ -x "$d/fips" && -f "$d/install.sh" ]]; then DIST="$d"; break; fi
    done
fi
[[ -n "${DIST:-}" && -x "$DIST/fips" && -f "$DIST/install.sh" ]] ||
    die "vendor dist not found under $PROJECT_ROOT/fips-dist - untar fips-*-linux-*.tar.gz there (or pass the dir)"

echo "== vendor install ($DIST) =="
"$DIST/install.sh"

# --- who the dev daemon belongs to -------------------------------------------
DEV_USER="${SUDO_USER:-}"
DEV_HOME=""
if [[ -n "$DEV_USER" && "$DEV_USER" != "root" ]]; then
    DEV_HOME="$(getent passwd "$DEV_USER" | cut -d: -f6)"
fi

CROSS_PEER=""
if [[ -n "$DEV_HOME" && -f "$DEV_HOME/.config/fips/fips.pub" ]]; then
    DEV_NPUB="$(tr -d '[:space:]' < "$DEV_HOME/.config/fips/fips.pub")"
    CROSS_PEER="
  - npub: \"$DEV_NPUB\"
    alias: \"dev-sandbox\"
    addresses:
      - transport: udp
        addr: \"127.0.0.1:2133\"
      - transport: udp
        addr: \"nat\"
    via_nostr: true
    connect_policy: auto_connect"
fi

# --- the managed config -------------------------------------------------------
CFG=/etc/fips/fips.yaml
if [[ -f "$CFG" ]] && ! grep -q "managed-by: fips_system_install.sh" "$CFG"; then
    cp -a "$CFG" "$CFG.pre-pda"
    note "existing config backed up to $CFG.pre-pda"
fi

cat > "$CFG" <<EOF
# managed-by: fips_system_install.sh - re-run that script to refresh
node:
  identity:
    persistent: true          # /etc/fips/fips.key -> stable npub across boots
  leaf_only: true
  native_api:
    enabled: true             # the PDA app's door (upstream: experimental, off)
  rendezvous:
    nostr:
      enabled: true           # tier 2: resolve configured peers + publish advert
      policy: open            # sweep every advert in OUR namespace (auto-link devices)
      app: "stalker-pda.v1"   # private namespace: others' default-namespace nodes
                              # reject our protocol tag and vice versa; plaintext
                              # in the advert (scoping, not a secret - peers.allow
                              # is the bouncer)
      share_local_candidates: true
                              # RFC1918/ULA addrs in traversal offers: same-LAN
                              # devices pair directly instead of hairpinning
                              # through the router's own public IP (measured
                              # not to hairpin here). Remote punch unaffected.
      # advertise defaults to true
dns:
  enabled: true               # stock: <npub>.fips on ::1:5354 (fips-dns.service)
tun:
  enabled: false              # the PDA needs no TUN datapath
transports:
  udp:
    bind_addr: "0.0.0.0:2121"
    advertise_on_nostr: true  # publish our endpoint for via_nostr peers
    public: false             # behind home NAT -> advertises udp:nat (no IP in the advert)
peers:
  - npub: "npub1qmc3cvfz0yu2hx96nq3gp55zdan2qclealn7xshgr448d3nh6lks7zel98"
    alias: "test-us01"        # the public test mesh (stable DNS; nothing to resolve)
    addresses:
      - transport: udp
        addr: "test-us01.fips.network:2121"
    connect_policy: auto_connect${CROSS_PEER}
EOF
note "wrote $CFG"

# --- group + service ----------------------------------------------------------
if [[ -n "$DEV_USER" && "$DEV_USER" != "root" ]]; then
    usermod -aG fips "$DEV_USER"
    note "user '$DEV_USER' added to group fips (re-login, or newgrp fips, to pick it up)"
fi

systemctl restart fips.service
systemctl start fips-dns.service 2>/dev/null ||
    note "fips-dns.service did not start - harmless (.fips shortnames unused)"

for _ in $(seq 1 20); do
    [[ -S /run/fips/api.sock && -S /run/fips/control.sock ]] && break
    sleep 0.5
done
[[ -S /run/fips/api.sock ]] ||
    die "socket never appeared - journalctl -u fips -n 50"

echo
echo "== fips is up =="
echo "  npub  $(cat /etc/fips/fips.pub 2>/dev/null || echo '(pending first start)')"
echo "  api   /run/fips/api.sock   (root:fips, 0770)"
echo "  ctl   /run/fips/control.sock"
echo "  mesh  test-us01.fips.network:2121 (public test mesh)"
fipsctl -s /run/fips/control.sock show status 2>/dev/null | head -20 || true
if [[ -n "$DEV_HOME" && ! -f "$DEV_HOME/.config/fips/fips.pub" ]]; then
    echo
    echo "  note: the dev daemon has never run here - re-run this script after"
    echo "        tools/fips_user_start.sh once, to add the local cross-peer"
fi
echo
echo "Launch the PDA from a system terminal: the FIPS badge now reads"
echo "'mesh port 4600' with no environment. (Inside the IDE sandbox use"
echo "tools/fips_user_start.sh instead - that /run is not this /run.)"
