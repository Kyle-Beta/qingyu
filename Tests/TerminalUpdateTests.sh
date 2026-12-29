#!/bin/bash
# Exercise Terminal's executable document with a stand-in installer only.
# Neither the real clipboard, installed applications nor GitHub are touched.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
[[ -x Build/update.command && -x install-latest.sh ]]
/bin/bash -n Build/update.command
home="$work/模拟 'Home' with spaces $"
for name in Islet.app 轻屿.app; do
  bundle="$home/Applications/$name"
  resources="$bundle/Contents/Resources"
  mkdir -p "$resources"
  launch="$resources/update.command"
  script="$resources/install-latest.sh"
  /usr/bin/install -m 755 Build/update.command "$launch"
  cat >"$script" <<'MOCK'
#!/bin/bash
set -euo pipefail
[[ $# == 2 && "$1" == --app && "$2/Contents/Resources/install-latest.sh" == "$0" ]]
[[ "$PATH" == /usr/bin:/bin:/usr/sbin:/sbin && -z "${ISLET_TEST_VALUE:-}" ]]
# The advisory lock must still be held after exec, across the installation.
exec 8< "$0"
if /usr/bin/lockf -s -t 0 8; then exit 3; fi
printf '%s\n' "$2"
MOCK
  chmod +x "$script"
  run_command() { HOME="$home" ISLET_TEST_VALUE=test "$launch" "$@"; }
  reject() { if run_command "$@" >"$work/rejected" 2>&1; then exit 1; fi; }
  [[ "$(run_command | tail -1)" == "$bundle" ]]
  reject --app "$home/other"
  chmod -x "$script"
  reject
  chmod +x "$script"
  exec 7< "$script"
  /usr/bin/lockf -s -t 0 7
  reject
  grep -q "已有更新" "$work/rejected"
  exec 7<&-
  [[ "$(run_command | tail -1)" == "$bundle" ]]
  mv "$script" "$script.real"
  ln -s "$script.real" "$script"
  reject
  launch="$work/update.command"
  cp "$resources/update.command" "$launch"
  reject
done
echo "PASS · 终端入口只运行当前副本的脚本，保留路径字面值，拒绝额外参数、链接及并发更新。"

# Run the installer in a disposable home. Redirect process enumeration, quit,
# launch and the network only in the fixture copy. No test switches ship.
export HOME="$work/home" QA="$work/state"
target="$HOME/Applications/Islet.app"
candidate="$work/轻屿.app"
mkdir -p "$QA/bin" "$candidate/Contents/"{MacOS,Resources}
cp Build/Info.plist "$candidate/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string 3.10.0 "$candidate/Contents/Info.plist"
plutil -replace CFBundleVersion -string 100 "$candidate/Contents/Info.plist"
echo fixture > "$candidate/Contents/MacOS/DropIsland"
cp Build/update.command install-latest.sh "$candidate/Contents/Resources/"
ditto -ck --keepParent "$candidate" "$QA/package.zip"
size=$(stat -f '%z' "$QA/package.zip")
digest=$(shasum -a 256 "$QA/package.zip" | awk '{print $1}')
asset=qingyu-3.10.0-macOS-arm64.zip
cat > "$QA/latest.json" <<JSON
{"tag_name":"v3.10.0","draft":false,"prerelease":false,"assets":[{"name":"$asset","size":$size,"state":"uploaded","digest":"sha256:$digest","browser_download_url":"https://github.com/Kyle-Beta/qingyu/releases/download/v3.10.0/$asset"}]}
JSON
cat >"$QA/bin/stub" <<'STUB'
#!/bin/bash
set -euo pipefail
path="$HOME/Applications/Islet.app"
case "${0##*/}" in
  sysctl) echo 1 ;;
  curl)
    case "${!#}" in
      */release.json) cp "$QA/latest.json" "${!#}" ;;
      */Islet.zip) touch "$QA/downloaded"; cp "$QA/package.zip" "${!#}" ;;
      *) exit 1 ;;
    esac ;;
  codesign)
    if [[ "$1" == -d ]]; then echo "designated => fixture"; fi ;;
  fixture-file) echo 'Mach-O 64-bit executable arm64' ;;
  fixture-ps)
    if [[ "${!#}" == pid=,comm= && ! -f "$QA/quit" ]]; then
      echo "1234 $path/Contents/MacOS/DropIsland"
    elif [[ "${!#}" == comm= && -f "$QA/launched" ]]; then
      echo "$path/Contents/MacOS/DropIsland"
    fi ;;
  fixture-quit) [[ "${!#}" == 1234 ]]; touch "$QA/quit" ;;
  open)
    [[ "$1" == "$path" && -f "$QA/quit" ]]
    if [[ "$MODE" != rollback || -f "$path/original" ]]; then touch "$QA/launched"; fi ;;
  sleep) ;;
  *) exit 1 ;;
esac
STUB
chmod 755 "$QA/bin/stub"
for tool in sysctl curl codesign fixture-file fixture-ps fixture-quit open sleep; do
  ln -s stub "$QA/bin/$tool"
done
export PATH="$QA/bin:/usr/bin:/bin:/usr/sbin:/sbin"
for MODE in current ahead build rollback success; do
  export MODE
  rm -f "$QA/"{quit,launched,downloaded}
  rm -rf "$target"
  mkdir -p "$target/Contents/Resources"
  touch "$target/original"
  info="$target/Contents/Info.plist"
  cp Build/Info.plist "$info"
  version=3.9.0; build=99
  case "$MODE" in
    current) version=3.10.0 ;;
    ahead) version=3.11.0 ;;
    build) build=100 ;;
  esac
  plutil -replace CFBundleShortVersionString -string "$version" "$info"
  plutil -replace CFBundleVersion -string "$build" "$info"
  entry="$target/Contents/Resources/install-latest.sh"
  sed -e 's@/bin/ps @fixture-ps @g' -e 's@/usr/bin/osascript @fixture-quit @g' \
      -e 's@/usr/bin/file @fixture-file @g' -e 's@ /Applications/Islet.app /Applications/轻屿.app@@' \
      install-latest.sh >"$entry"
  if grep -Eq '/bin/ps |/usr/bin/osascript | /Applications/Islet.app ' "$entry"; then exit 1; fi
  status=ok
  /bin/bash "$entry" --app "$target" > "$QA/log" 2>&1 || status=failed
  case "$MODE" in
    current) [[ "$status" == ok && ! -e "$QA/downloaded" && ! -e "$QA/quit" ]] ;;
    ahead) [[ "$status" == failed && ! -e "$QA/downloaded" && ! -e "$QA/quit" ]] ;;
    build) [[ "$status" == failed && -e "$QA/downloaded" && ! -e "$QA/quit" ]] && grep -q "构建号" "$QA/log" ;;
    rollback) [[ "$status" == failed && -e "$QA/launched" && -e "$target/original" ]] ;;
    success) [[ "$status" == ok && -e "$QA/launched" && ! -e "$target/original" && -x "$target/Contents/Resources/update.command" ]] ;;
  esac || { cat "$QA/log"; exit 1; }
  [[ ! -e "$HOME/Applications/.islet-latest-install.lock" ]]
done
echo "PASS · 终端更新不重复下载、不降级、核对构建号，新版启动失败回滚，成功后保留脚本权限。"
