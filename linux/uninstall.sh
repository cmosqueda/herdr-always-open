#!/usr/bin/env bash
# Remove herdr-always-open. Keeps your saved state and config unless --purge.
#   ./uninstall.sh [--purge] [--files-only]
set -euo pipefail

PURGE=0; FILES_ONLY=0
for a in "$@"; do
  case "$a" in
    --purge) PURGE=1 ;;
    --files-only) FILES_ONLY=1 ;;
    -h|--help) sed -n '2,3p' "$0"; exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

data="${XDG_DATA_HOME:-$HOME/.local/share}/herdr-always-open"
conf="${XDG_CONFIG_HOME:-$HOME/.config}/herdr-always-open"
state="${XDG_STATE_HOME:-$HOME/.local/state}/herdr-always-open"
unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/herdr-always-open.service"
desktop="${XDG_CONFIG_HOME:-$HOME/.config}/autostart/herdr-always-open.desktop"

echo "herdr-always-open: uninstall"
if [ "$FILES_ONLY" != 1 ] && command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  systemctl --user disable --now herdr-always-open.service 2>/dev/null && echo "  - stopped and disabled the service" || true
fi
if [ -f "$unit" ]; then rm -f "$unit"; echo "  - removed $unit"; fi
if [ "$FILES_ONLY" != 1 ] && command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  systemctl --user daemon-reload || true
fi
if [ -f "$desktop" ]; then rm -f "$desktop"; echo "  - removed $desktop"; fi

# Stop only a daemon started from this install (autostart fallback), never other python processes.
if [ "$FILES_ONLY" != 1 ]; then
  pkill -f "$data/herdr_always_open.py run" 2>/dev/null && echo "  - stopped the daemon" || true
fi

rm -f "$HOME/.local/bin/herdr-always-open"
rm -rf "$data"
echo "  - removed the program"

if [ "$PURGE" = 1 ]; then
  rm -rf "$conf" "$state"
  echo "  - deleted $conf and $state"
else
  echo "  (kept your config in $conf and saved state in $state; add --purge to delete them)"
fi
