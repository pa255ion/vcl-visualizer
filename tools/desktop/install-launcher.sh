#!/bin/sh
# Add VCL Desktop to the application menu (this user only), pointing at this
# checkout. Run it again if the checkout moves; remove with --remove.
#   tools/desktop/install-launcher.sh [--remove]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
apps="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
entry="$apps/vcl-desktop.desktop"
if [ "${1:-}" = "--remove" ]; then
  rm -f "$entry"
  echo "removed $entry"
  exit 0
fi
mkdir -p "$apps"
cat > "$entry" <<DESKTOP
[Desktop Entry]
Type=Application
Name=VCL Desktop
GenericName=Live lessons
Comment=Run the VCL board, the Claude tutor, sessions and the headset from one window
Exec=$root/tools/vcl-desktop
Path=$root
Icon=$here/vcl.svg
Terminal=false
Categories=Education;
Keywords=VCL;tutor;board;Claude;Quest;lesson;
StartupWMClass=vcl-desktop
DESKTOP
command -v update-desktop-database >/dev/null && update-desktop-database "$apps" 2>/dev/null || true
echo "installed $entry"
