#!/usr/bin/env bash
# Build and launch the simulator with the wallet environment baked in:
# the nwc backend selected, the Wallet tab first. PDA_PREFS is pinned (the
# config path otherwise depends on XDG_CONFIG_HOME, which some environments
# set), and the connection lives next to it: ~/.config/pda/wallet.nwc.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

./build.sh
PDA_PREFS="${HOME}/.config/pda/prefs.conf" \
PDA_WALLET_BACKEND=nwc PDA_START_TAB=5 exec ./build/pda "$@"
