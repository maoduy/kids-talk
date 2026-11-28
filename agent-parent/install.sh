#!/bin/bash
# Install / update the parents' computer program (Linux, GNOME). Run as yourself (Bố or Mẹ), not as root.
#   ./install.sh kidstalk:…     (the pairing code from the web app: Cài đặt → Ứng dụng của bố mẹ → Tạo mã)
#   ./install.sh                (update the code only)
# Remove: systemctl --user disable --now kids-talk-parent; rm -rf ~/.local/share/kids-talk ~/.config/kids-talk/parent.json \
#         ~/.local/share/applications/kids-talk.desktop ~/.config/autostart/kids-talk.desktop
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" != 0 ] || { echo "Run as your own user, not root" >&2; exit 1; }
APP=$HOME/.local/share/kids-talk/app
CONF=$HOME/.config/kids-talk/parent.json
UNIT=$HOME/.config/systemd/user/kids-talk-parent.service

command -v notify-send >/dev/null || { echo "Missing notify-send: sudo apt install libnotify-bin" >&2; exit 1; }
command -v pw-play >/dev/null || command -v paplay >/dev/null || echo "warning: no pw-play/paplay, the ring will be silent" >&2
command -v google-chrome >/dev/null || command -v chromium >/dev/null || command -v chromium-browser >/dev/null \
  || echo "warning: no Chrome/Chromium: calls open in the default browser (asks for the mic the first time)" >&2

install -d -m 700 "$(dirname "$CONF")" "$HOME/.local/share/kids-talk"
install -d "$APP" "$(dirname "$UNIT")"
install -m 755 kids_talk_parent.py "$APP/"
install -m 644 call.html icon.png "$APP/"

if [ $# -ge 1 ]; then
  # kidstalk:<base64url JSON {u: relay, t: app token, k: family key, w: 'bo'|'me'}>
  python3 - "$1" "$CONF" <<'PY'
import base64, json, os, sys
code = sys.argv[1].removeprefix('kidstalk:')
j = json.loads(base64.urlsafe_b64decode(code + '=' * (-len(code) % 4)))
assert j.get('r') == 'p' and j['t'].startswith('pt_'), 'not a code for the parents (Cài đặt → Ứng dụng của bố mẹ)'
fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps({'url': j['u'], 'token': j['t'], 'key': j.get('k') or '', 'who': j.get('w', 'bo'), 'port': 8766}).encode())
os.close(fd)
print('paired as', j.get('n') or j.get('w'), '→', j['u'])
PY
fi
[ -f "$CONF" ] || { echo "missing $CONF: run ./install.sh kidstalk:…" >&2; exit 1; }
chmod 600 "$CONF"
if grep -q '"key": "[^"]' "$CONF"; then
  python3 -c 'import cryptography' 2>/dev/null || { echo "Encryption is on: sudo apt install python3-cryptography" >&2; exit 1; }
fi

cat > "$UNIT" <<UNITEOF
[Unit]
Description=Gọi điện - Nhắn tin con (máy tính của bố mẹ)
PartOf=graphical-session.target
After=graphical-session.target

[Service]
ExecStart=/usr/bin/python3 $APP/kids_talk_parent.py
Restart=always
RestartSec=5
Nice=5

[Install]
WantedBy=graphical-session.target
UNITEOF
# The app (the parents' web app in its own window, no browser): app grid, dock, opens at login.
URL_HOST=$(python3 -c 'import json,sys,urllib.parse; print(urllib.parse.urlsplit(json.load(open(sys.argv[1]))["url"]).hostname)' "$CONF")
DESK=$HOME/.local/share/applications/kids-talk.desktop
install -d "$(dirname "$DESK")" "$HOME/.config/autostart"
cat > "$DESK" <<DESKEOF
[Desktop Entry]
Type=Application
Name=Gọi điện - Nhắn tin con
Comment=Nhắn tin, gọi điện và xem máy của con
Exec=/usr/bin/python3 $APP/kids_talk_parent.py --window
Icon=$APP/icon.png
Terminal=false
Categories=Network;Chat;
StartupWMClass=chrome-${URL_HOST}__-Default
DESKEOF
cp "$DESK" "$HOME/.config/autostart/kids-talk.desktop"
# Pinned to the dock, once (if Bố/Mẹ unpins it, an update does not pin it again).
PINNED=$HOME/.local/share/kids-talk/pinned
if [ ! -e "$PINNED" ] && command -v gsettings >/dev/null; then
  python3 - <<'PY' && touch "$PINNED"
import ast, subprocess
cur = ast.literal_eval(subprocess.run(['gsettings', 'get', 'org.gnome.shell', 'favorite-apps'], capture_output=True, text=True, check=True).stdout.strip().removeprefix('@as '))
if 'kids-talk.desktop' not in cur:
    subprocess.run(['gsettings', 'set', 'org.gnome.shell', 'favorite-apps', str(cur + ['kids-talk.desktop'])], check=True)
PY
fi
systemctl --user daemon-reload
systemctl --user enable kids-talk-parent.service
systemctl --user restart kids-talk-parent.service
echo "App: Gọi điện - Nhắn tin con (dock, app grid; opens at login)"
echo "Running. Test the ring: python3 $APP/kids_talk_parent.py --test-ring · Log: journalctl --user -u kids-talk-parent -f"
