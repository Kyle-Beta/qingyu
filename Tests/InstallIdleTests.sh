#!/bin/bash
# Exercise the installer only in a disposable home. No launch, certificate
# lookup or change to an existing application is permitted in this fixture.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" FIXTURE="$work"
mkdir -p "$work/Build" "$work/轻屿.app/Contents"
cp Build/Info.plist "$work/轻屿.app/Contents/"
cp install.sh "$work/install.sh"
sed 's|/bin/ps |fixture_processes |g' Build/running.sh > "$work/Build/running.sh"
cat > "$work/Build/signing.sh" <<'MOCK'
island_verify_update() { :; }
island_verify_continuity() { touch "$FIXTURE/staged"; }
mv() { touch "$FIXTURE/moved"; exit 1; }
open() { touch "$FIXTURE/launched"; exit 1; }
fixture_processes() {
  [[ "$RUNNING" != unavailable ]] || return 2
  if [[ "$RUNNING" == later && ! -f "$FIXTURE/staged" ]]; then
    echo "/Applications/Other.app/Contents/MacOS/DropIslandHelper"
    return
  fi
  echo "/Applications/Other.app/Contents/MacOS/Other"
  if [[ "$RUNNING" == later ]]; then
    echo "/Applications/轻屿.app/Contents/MacOS/DropIsland"
  else
    echo "$RUNNING/Contents/MacOS/DropIsland"
  fi
}
MOCK
for running in "/Applications/轻屿.app" "$HOME/Applications/Islet.app" "$work/A Folder/万能拖拽岛.App" \
    "/Applications/Islet.APP" unavailable later; do
  if RUNNING="$running" bash "$work/install.sh" > "$work/out" 2>&1; then exit 1; fi
  if [[ "$running" == unavailable ]]; then
    grep -q "无法确认" "$work/out"
  else
    grep -q "退出正在运行的轻屿" "$work/out"
  fi
  if [[ "$running" == later ]]; then
    test -f "$work/staged"
  else
    test ! -e "$work/staged"
  fi
  test ! -e "$work/moved" && test ! -e "$work/launched" || exit 1
  test -f "$work/轻屿.app/Contents/Info.plist"
done
(
  cd "$work"
  source Build/signing.sh
  source Build/running.sh
  RUNNING="/Applications/轻屿.app"
  island_check_idle "$PWD/轻屿.app"
  RUNNING="$PWD/轻屿.app"
  if island_check_idle "$PWD/轻屿.app" 2>blocked; then exit 1; fi
  grep -q "原构建保持不变" blocked
)
echo "PASS · installer detects running copies in both Applications folders and rechecks before first install"
