#!/usr/bin/env bash
# Install herdr-always-open for the current user (Linux, macOS). No root needed.
#
#   ./install.sh                  install and start (systemd user service, else XDG autostart)
#   ./install.sh --linger         also start at boot, before you log in (loginctl enable-linger)
#   ./install.sh --no-start       install but do not start now
#   ./install.sh --files-only     write files only, run no systemctl (packaging, tests)
#   ./install.sh --dry-run        print what would happen
set -euo pipefail

START=1; LINGER=0; FILES_ONLY=0; DRY=0
for a in "$@"; do
  case "$a" in
    --no-start) START=0 ;;
    --linger) LINGER=1 ;;
    --files-only) FILES_ONLY=1 ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
data="${XDG_DATA_HOME:-$HOME/.local/share}/herdr-always-open"
conf="${XDG_CONFIG_HOME:-$HOME/.config}/herdr-always-open"
bindir="$HOME/.local/bin"
unitdir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
autostart="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"

step() { echo "  - $*"; }
run()  { if [ "$DRY" = 1 ]; then echo "    (dry-run) $*"; else "$@"; fi; }

echo "herdr-always-open: install"

py="$(command -v python3 || true)"
[ -n "$py" ] || { echo "python3 is required (3.8 or newer)." >&2; exit 1; }
"$py" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' \
  || { echo "python3 3.8 or newer is required (found $("$py" --version 2>&1))." >&2; exit 1; }

hc="$(command -v hc || true)"
if [ -z "$hc" ]; then
  for c in "$HOME/.local/bin/hc" "$HOME/.herdr/bin/hc" /usr/local/bin/hc; do [ -x "$c" ] && { hc="$c"; break; }; done
fi
[ -n "$hc" ] || echo "  ! hc (herdr-core) was not found. Install Herdr first, or set \"hc_path\" in $conf/config.json afterwards." >&2

# 1. program
step "copy program to $data"
run mkdir -p "$data" "$bindir"
run install -m 0755 "$here/herdr_always_open.py" "$data/herdr_always_open.py"
run ln -sf "$data/herdr_always_open.py" "$bindir/herdr-always-open"

# 2. config (never overwrite yours)
if [ -f "$conf/config.json" ]; then
  step "keep your existing $conf/config.json"
else
  step "create $conf/config.json"
  run mkdir -p "$conf"
  if [ "$DRY" != 1 ]; then
    # Record the absolute hc path: systemd's PATH is shorter than your shell's.
    HC="$hc" "$py" - "$here/config.default.json" "$conf/config.json" <<'PY'
import json, os, sys
cfg = json.load(open(sys.argv[1]))
if os.environ.get("HC"):
    cfg["hc_path"] = os.environ["HC"]
json.dump(cfg, open(sys.argv[2], "w"), indent=2)
PY
  fi
fi

# 3. start at login
use_systemd=0
if [ "$FILES_ONLY" != 1 ] && command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  use_systemd=1
fi

if [ "$use_systemd" = 1 ] || [ "$FILES_ONLY" = 1 ]; then
  step "write systemd user unit $unitdir/herdr-always-open.service"
  run mkdir -p "$unitdir"
  if [ "$DRY" != 1 ]; then
    sed -e "s|@PYTHON@|$py|g" -e "s|@SCRIPT@|$data/herdr_always_open.py|g" \
      "$here/herdr-always-open.service" > "$unitdir/herdr-always-open.service"
  fi
fi

if [ "$use_systemd" = 1 ]; then
  run systemctl --user daemon-reload
  if [ "$START" = 1 ]; then
    step "enable and (re)start the service"
    run systemctl --user enable herdr-always-open.service
    # restart, not "enable --now": an upgrade must replace the daemon that is already running
    run systemctl --user restart herdr-always-open.service
  else
    step "enable the service (not started)"
    run systemctl --user enable herdr-always-open.service
  fi
  if [ "$LINGER" = 1 ]; then
    step "enable linger so it starts at boot"
    run loginctl enable-linger "$USER"
  fi
elif [ "$FILES_ONLY" != 1 ]; then
  step "no systemd user session found: using XDG autostart ($autostart)"
  run mkdir -p "$autostart"
  if [ "$DRY" != 1 ]; then
    cat > "$autostart/herdr-always-open.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=herdr-always-open
Comment=Restart Herdr pane programs after a reboot
Exec="$py" "$data/herdr_always_open.py" run
Terminal=false
X-GNOME-Autostart-enabled=true
EOF
  fi
  if [ "$START" = 1 ]; then
    step "start the daemon now"
    if [ "$DRY" != 1 ]; then nohup "$py" "$data/herdr_always_open.py" run >/dev/null 2>&1 & disown || true; fi
  fi
fi

echo
echo "Done. Check it with:  $bindir/herdr-always-open status"
echo "Log: ${XDG_STATE_HOME:-$HOME/.local/state}/herdr-always-open/log.txt"
case ":$PATH:" in *":$bindir:"*) ;; *) echo "Note: $bindir is not on your PATH." ;; esac
