#!/bin/bash
# Install the newest official Islet release (Apple silicon, macOS 15+).
# Never alter Gatekeeper/quarantine, run as root, or force-terminate an app.
set -euo pipefail
umask 077
export LC_ALL=en_US.UTF-8

repo='Kyle-Beta/qingyu'
api="https://api.github.com/repos/$repo/releases/latest"
bundle_id='local.kyle.DropIsland'
requirement='identifier "local.kyle.DropIsland" and anchor apple generic and certificate leaf[subject.OU] = "52VML775QX"'
fail() { printf 'Islet: %s\n' "$*" >&2; exit 1; }
usage() { echo '用法：bash install-latest.sh [--verify-only | --list-apps | --app "/Applications/Islet.app"]'; }
# Internal application entry. Only dispatch the already prepared transaction
# to the current signed native updater. This is NOT the interactive CLI
# installer: no second download, alternative extraction or security fallback.
# The native helper revalidates the stage, parent, signature, version,
# Gatekeeper assessment and restart before/after the atomic replacement.
if [[ "${1:-}" == --prepared-update ]]; then
  [[ $# == 4 ]] || fail "应用内安装参数无效。"
  [[ "$2" =~ ^[1-9][0-9]{0,9}$ && "$2" -gt 1 &&
     ( "$PPID" == "$2" || "$PPID" == 1 ) ]] || fail "应用内安装父进程无效。"
  [[ "$4" =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$ ]] || fail "应用内安装版本无效。"
  [[ "${BASH_SOURCE[0]}" == /*/Contents/Resources/install-latest.sh ]] || fail "仅支持应用内置安装脚本。"
  bundle="${BASH_SOURCE[0]%/Contents/Resources/install-latest.sh}"
  case "${bundle##*/}" in Islet.app|轻屿.app) ;; *) fail "应用路径无效。" ;; esac
  [[ "$3" == "${bundle%/*}"/.qingyu-update-* && -d "$3" && ! -L "$3" &&
     -x "$bundle/Contents/MacOS/DropIsland" ]] || fail "应用内暂存目录无效。"
  exec "$bundle/Contents/MacOS/DropIsland" --qingyu-install-update "$2" "$3" "$4"
fi
mode=install
requested=""
case "${1:-}" in
  "") [[ $# == 0 ]] || fail "参数过多" ;;
  --verify-only) [[ $# == 1 ]] || fail "参数过多"; mode=verify ;;
  --list-apps) [[ $# == 1 ]] || fail "参数过多"; mode=list ;;
  --app) [[ $# == 2 ]] || fail "请提供完整应用路径"; requested="$2" ;;
  --help|-h) usage; exit 0 ;;
  *) usage; exit 2 ;;
esac
# Read-only inventory. Match exact known bundle locations, never remove or
# rename another copy. Process paths are checked again before replacement.
running() { /bin/ps -U "$(id -u)" -xww -o pid=,comm= | awk '/\.app\/Contents\/MacOS\/DropIsland$/'; }
locations=("$HOME/Applications/Islet.app" "$HOME/Applications/轻屿.app" /Applications/Islet.app /Applications/轻屿.app)
copies=()
for path in "${locations[@]}"; do
  if [[ -e "$path" || -L "$path" ]]; then copies+=("$path"); fi
done
if [[ "$mode" == list ]]; then
  if (( ${#copies[@]} == 0 )); then echo "暂无 Islet 安装。"; exit 0; fi
  for path in "${copies[@]}"; do
    installed=$(plutil -extract CFBundleShortVersionString raw "$path/Contents/Info.plist" 2>/dev/null || echo 未知)
    printf '%s  [%s]\n' "$path" "$installed"
  done
  exit 0
fi
[[ $(id -u) != 0 ]] || fail "请以普通用户运行，不要使用 sudo。"
[[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]] || fail "目前仅提供 Apple 芯片版本。"
major=$(sw_vers -productVersion | cut -d. -f1)
[[ "$major" =~ ^[0-9]+$ && "$major" -ge 15 ]] || fail "需要 macOS 15 或以上。"

work=$(mktemp -d "${TMPDIR:-/tmp}/islet-latest.XXXXXXXX")
stage=""; lock=""; target=""; committed=no; previous=no
cleanup() {
  local result=$?
  trap - EXIT
  if [[ -n "$stage" && -d "$stage/previous.app" && "$committed" != yes ]]; then
    # Only restore if the target is absent. Otherwise retain the backup.
    if [[ ! -e "$target" && ! -L "$target" ]]; then
      mv "$stage/previous.app" "$target" || printf '旧版仍保留在 %s\n' "$stage/previous.app" >&2
    else
      printf '旧版备份保留在 %s\n' "$stage/previous.app" >&2
    fi
  fi
  if [[ -n "$stage" && -d "$stage" ]]; then
    if [[ "$committed" == yes || ! -d "$stage/previous.app" ]]; then
      rm -rf -- "$stage"
    fi
  fi
  [[ -z "$lock" ]] || rmdir "$lock" 2>/dev/null || true
  rm -rf -- "$work"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The public API provides the exact asset name, size and SHA-256. No gh login.
curl_args=(--fail --silent --show-error --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 120 --retry 2)
curl "${curl_args[@]}" -H 'Accept: application/vnd.github+json' --max-filesize 1048576 "$api" -o "$work/release.json" || fail "无法读取 GitHub Latest。"
json() { /usr/bin/plutil -extract "$1" raw -o - "$work/release.json" 2>/dev/null; }
tag=$(json tag_name) || fail "版本信息缺失"
[[ "$tag" =~ ^v(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$ ]] || fail "不支持的版本格式"
[[ "$(json draft)" == false && "$(json prerelease)" == false ]] || fail "不是正式版本"
version="${tag#v}"
asset="qingyu-$version-macOS-arm64.zip"
url="https://github.com/$repo/releases/download/$tag/$asset"
match=0; size=""; digest=""
for ((i=0; i<100; i++)); do
  name=$(json "assets.$i.name") || break
  [[ "$name" == "$asset" ]] || continue
  match=$((match+1))
  [[ "$(json "assets.$i.state")" == uploaded && "$(json "assets.$i.browser_download_url")" == "$url" ]] || fail "发布附件信息不匹配"
  size=$(json "assets.$i.size")
  digest=$(json "assets.$i.digest")
done
[[ "$match" == 1 && "$size" =~ ^[1-9][0-9]{0,7}$ && "$size" -le 33554432 &&
   "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "没有唯一、可校验的正式安装包。"
printf '最新正式版：%s\n' "$version"
verify() {
  [[ -d "$1" && ! -L "$1" && "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" == "$bundle_id" &&
     "$(plutil -extract CFBundleExecutable raw "$1/Contents/Info.plist")" == DropIsland ]] &&
    codesign --verify --strict --deep -R="$requirement" "$1"
}
require_newer() {
  local installed a b c x y z
  installed=$(plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist")
  [[ "$installed" =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$ ]] || fail "已安装版本不可识别"
  if [[ "$installed" == "$version" ]]; then
    if [[ "${BASH_SOURCE[0]}" == "$1/Contents/Resources/install-latest.sh" ]]; then
      echo "已经是最新版本，无需下载。"
    else
      echo "已经是最新版本，正在打开。"
      open "$1"
    fi
    exit 0
  fi
  # Compare bounded canonical numeric components, not lexicographic strings.
  IFS=. read -r a b c <<< "$installed"
  IFS=. read -r x y z <<< "$version"
  if (( a > x || (a == x && b > y) || (a == x && b == y && c > z) )); then fail "本机版本比 Latest 更新，拒绝降级。"; fi
}
# The button runs the bundled installer against this exact copy. Avoid a ZIP
# download for current/ahead builds. Recheck again before any replacement.
if [[ -n "$requested" && "${BASH_SOURCE[0]}" == "$requested/Contents/Resources/install-latest.sh" ]]; then
  verify "$requested" || fail "无法确认当前应用身份。"
  require_newer "$requested"
fi

curl "${curl_args[@]}" --location --max-filesize "$size" "$url" -o "$work/Islet.zip" || fail "下载安装包失败。"
[[ "$(stat -f '%z' "$work/Islet.zip")" == "$size" ]] || fail "安装包大小不符"
actual=$(shasum -a 256 "$work/Islet.zip" | awk '{print $1}')
[[ "$actual" == "${digest#sha256:}" ]] || fail "SHA-256 不匹配，已停止。"

# Reject unexpected entries and links before any extraction. Fixed bundle
# name is intentional for compatibility with older Islet releases.
unzip -Z1 "$work/Islet.zip" >"$work/entries" || fail "安装包格式错误"
count=0
while IFS= read -r entry; do
  count=$((count+1))
  [[ "$count" -le 2000 && "$entry" == 轻屿.app/* &&
      "$entry" != *\\* && "$entry" != *$'\r'* && "$entry" != *'/../'* &&
      "$entry" != *'/./'* && "$entry" != *'//'*
      && "$entry" != */.. && "$entry" != */. ]] || fail "安装包含异常路径"
done <"$work/entries"
[[ "$count" -gt 0 ]] || fail "安装包为空"
unzip -Z -l "$work/Islet.zip" >"$work/listing" || fail "无法核对安装包"
if grep -Eq '^l[rwx-]{9}' "$work/listing"; then fail "安装包中含符号链接"; fi
stats=$(unzip -Z -t "$work/Islet.zip")
unpacked=$(printf '%s\n' "$stats" | awk '/bytes uncompressed/{gsub(/,/, "", $3); print $3}')
[[ "$unpacked" =~ ^[1-9][0-9]{0,8}$ && "$unpacked" -le 134217728 ]] || fail "解压体积超过限制"
mkdir "$work/extract"
ditto -x -k "$work/Islet.zip" "$work/extract"
candidate="$work/extract/轻屿.app"
verify "$candidate" || fail "签名身份验证失败"
[[ "$(plutil -extract CFBundleShortVersionString raw "$candidate/Contents/Info.plist")" == "$version" ]] || fail "应用版本与 Release 不符"
[[ "$(/usr/bin/file -b "$candidate/Contents/MacOS/DropIsland")" == "Mach-O 64-bit executable arm64"* ]] || fail "安装包架构不符"
echo "安装包 SHA-256、签名、版本、架构均已验证。"
if [[ "$mode" == verify ]]; then echo "仅验证，未安装或退出任何应用。"; exit 0; fi

# Prefer the uniquely running installed copy if several exist. Otherwise
# explicitly select a destination. Never delete any other installed app.
active=$(running)
if [[ -n "$requested" ]]; then
  for path in "${locations[@]}"; do [[ "$requested" != "$path" ]] || target="$path"; done
  [[ -n "$target" ]] || fail "仅支持个人或系统应用程序目录中的 Islet.app / 轻屿.app"
  if (( ${#copies[@]} > 0 )) && [[ ! -e "$target" && ! -L "$target" ]]; then
    fail "指定路径不存在，不会另装一份。请用 --list-apps 查看现有位置。"
  fi
elif (( ${#copies[@]} == 1 )); then
  target="${copies[0]}"
elif (( ${#copies[@]} > 1 )); then
  if [[ -n "$active" ]]; then
    while read -r pid executable; do
      for path in "${copies[@]}"; do
        if [[ "$executable" == "$path/Contents/MacOS/DropIsland" ]]; then
          [[ -z "$target" || "$target" == "$path" ]] || fail "有多个副本同时运行，请只保留一个在运行。"
          target="$path"
        fi
      done
    done <<< "$active"
  fi
  if [[ -z "$target" ]]; then
    echo "发现多份安装，选择要更新的那份（其他副本保持不变）："
    for ((i=0; i<${#copies[@]}; i++)); do
      installed=$(plutil -extract CFBundleShortVersionString raw "${copies[$i]}/Contents/Info.plist" 2>/dev/null || echo 未知)
      printf '  %s) %s [%s]\n' "$((i+1))" "${copies[$i]}" "$installed"
    done
    [[ -t 0 ]] || fail "请交互运行，或使用 --app 指定上述路径。"
    read -r -p "输入序号: " choice
    [[ "$choice" =~ ^[1-4]$ ]] && (( choice <= ${#copies[@]} )) || fail "选择无效"
    target="${copies[$((choice-1))]}"
  fi
fi
if [[ -z "$target" ]]; then target="$HOME/Applications/Islet.app"; fi
printf '更新目标：%s（其他副本不会被删除）\n' "$target"
if [[ -n "$active" ]]; then
  while read -r pid executable; do
    [[ "$executable" == "$target/Contents/MacOS/DropIsland" ]] || fail "另一个副本正在运行，请先正常退出它。"
  done <<< "$active"
fi
parent="$(dirname "$target")"
mkdir -p "$parent"
[[ -d "$parent" && ! -L "$parent" && -w "$parent" ]] || fail "安装目录不可写或是链接，请通过 Finder 安装到个人应用程序目录。"
if [[ -e "$target" || -L "$target" ]]; then
  verify "$target" || fail "已安装应用身份不一致，保留原版。"
  previous=yes
  require_newer "$target"
  # Match the native updater's monotonic build check without signed arithmetic.
  old_build=$(plutil -extract CFBundleVersion raw "$target/Contents/Info.plist")
  new_build=$(plutil -extract CFBundleVersion raw "$candidate/Contents/Info.plist")
  [[ "$old_build" =~ ^[1-9][0-9]{0,19}$ && "$new_build" =~ ^[1-9][0-9]{0,19}$ &&
     ( ${#new_build} -gt ${#old_build} || ( ${#new_build} -eq ${#old_build} && "$new_build" > "$old_build" ) ) ]] ||
    fail "构建号没有递增，保留原版。"
  old_rule=$(codesign -d -r- "$target" 2>&1 | sed -n 's/^designated => //p')
  new_rule=$(codesign -d -r- "$candidate" 2>&1 | sed -n 's/^designated => //p')
  [[ -n "$old_rule" && -n "$new_rule" ]] &&
    codesign --verify --strict -R="$old_rule" "$candidate" &&
    codesign --verify --strict -R="$new_rule" "$target" || fail "新旧签名不兼容，保留原版。"
fi

lock="$parent/.islet-latest-install.lock"
if ! mkdir "$lock"; then lock=""; fail "另一个安装正在进行。"; fi
stage=$(mktemp -d "$parent/.islet-install.XXXXXXXX")
ditto "$candidate" "$stage/轻屿.app"
verify "$stage/轻屿.app" || fail "暂存包校验失败"

# Use normal AppKit termination, never kill/force quit. Other copies
# must be closed separately to avoid competing for shared recovery files.
snapshot=$(running)
if [[ -n "$snapshot" ]]; then
  [[ "$previous" == yes ]] || fail "有其他 Islet 正在运行，先从菜单栏退出。"
  count=0; pid=""
  while read -r found executable; do
    [[ "$executable" == "$target/Contents/MacOS/DropIsland" ]] || fail "有其他 Islet 正在运行，保留原版。"
    pid="$found"; count=$((count+1))
  done <<< "$snapshot"
  [[ "$count" == 1 && "$pid" =~ ^[0-9]+$ ]] || fail "存在多份运行中的应用"
  echo "正在请求旧版正常退出（不会强制关闭）…"
  /usr/bin/osascript -l JavaScript - "$pid" <<'JXA' || fail "系统未接受退出请求，请在菜单栏正常退出后重试。"
ObjC.import('AppKit');
function run(argv) {
  const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(argv[0]));
  if (!app || ObjC.unwrap(app.bundleIdentifier) !== 'local.kyle.DropIsland' || !app.terminate) {
    throw new Error('Application did not accept normal termination.');
  }
}
JXA
  for ((i=0; i<60; i++)); do [[ -z "$(running)" ]] && break; sleep .25; done
  [[ -z "$(running)" ]] || fail "旧版未正常退出，可能有任务或草稿未保存；不强制覆盖。"
fi
[[ -z "$(running)" ]] || fail "应用已重新启动，请重试。"
if [[ "$previous" == yes ]]; then mv "$target" "$stage/previous.app"; fi
mv "$stage/轻屿.app" "$target"
if ! verify "$target"; then
  mv "$target" "$stage/invalid.app"
  fail "安装后签名校验失败，尝试恢复旧版。"
fi
echo "正在启动 Islet ${version}…"
open "$target" || true
launch_ok=no
for ((i=0; i<60; i++)); do
  if /bin/ps -U "$(id -u)" -xww -o comm= | grep -Fx "$target/Contents/MacOS/DropIsland" >/dev/null; then
    sleep 1
    if /bin/ps -U "$(id -u)" -xww -o comm= | grep -Fx "$target/Contents/MacOS/DropIsland" >/dev/null; then launch_ok=yes; break; fi
  fi
  sleep .25
done
if [[ "$launch_ok" != yes ]]; then
  if [[ "$previous" == yes ]]; then
    # Preserve the old app if startup is blocked or interrupted.
    [[ -z "$(running)" ]] || fail "启动状态不确定，已保留旧版备份。"
    mv "$target" "$stage/failed.app"
    mv "$stage/previous.app" "$target"
    open "$target" || true
    fail "新版未确认启动，已回滚。若 macOS 出现安全提示，请通过系统设置处理。"
  fi
  # Fresh install stays available for the user's normal Gatekeeper decision.
  committed=yes
  fail "已安装，但 macOS 尚未允许或确认启动。请在系统设置的隐私与安全性中核实。"
fi
committed=yes
# Retire only the verified previous bundle from this installation transaction.
echo "已成功安装并启动 Islet ${version}。"
