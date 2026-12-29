#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
source Build/signing.sh
source Build/running.sh
identity="$(island_identity)"
app="轻屿.app"
mkdir -p .build
work="$(mktemp -d "$PWD/.build/compile.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
candidate="$work/$app"
mkdir -p "$candidate/Contents/"{MacOS,Resources}
export CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/DropIsland-modules"
cat Island/IslandMark.swift Build/Icon.swift > "$work/Icon.swift"
swift "$work/Icon.swift" "$work/Islet.iconset"
iconutil -c icns "$work/Islet.iconset" -o "$candidate/Contents/Resources/Islet.icns"
swiftc -swift-version 5 -target "$(uname -m)-apple-macos15" -O Island/*.swift -o "$candidate/Contents/MacOS/DropIsland"
cp Build/island-run "$candidate/Contents/Resources/island-run"
cp Build/island-ai-hook "$candidate/Contents/Resources/island-ai-hook"
/usr/bin/install -m 755 install-latest.sh Build/update.command "$candidate/Contents/Resources/"
cp Build/Info.plist "$candidate/Contents/Info.plist"
island_sign "$candidate" "$identity"
# Check both baselines before replacing even the workspace build.
baseline="$HOME/Applications/Islet.app"
if [[ ! -e "$baseline" && ! -L "$baseline" ]]; then baseline="$HOME/Applications/$app"; fi
if [[ ! -e "$baseline" && ! -L "$baseline" ]]; then baseline="$HOME/Applications/万能拖拽岛.app"; fi
island_verify_update "$baseline" "$candidate" yes
island_verify_update "$app" "$candidate" yes
if [[ -d "$app" ]]; then
  island_check_idle "$PWD/$app"
  mv "$app" "$work/previous"
fi
if ! mv "$candidate" "$app"; then
  if [[ -d "$work/previous" ]]; then
    trap - EXIT
    mv "$work/previous" "$app" || echo "上次构建仍在 $work/previous" >&2
  fi
  exit 1
fi
echo "已构建并验证 ${app}。运行 ./install.sh 可更新个人应用程序目录。"
