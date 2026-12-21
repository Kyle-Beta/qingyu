#!/bin/bash
# Leave user documents, application preferences and macOS privacy settings alone.
set -euo pipefail
cd "$(dirname "$0")"
source Build/signing.sh
migration=no
case "${1:-}" in
  --migrate-adhoc) migration=yes ;;
  "") ;;
  *) echo "用法  ./install.sh [--migrate-adhoc]" >&2; exit 2 ;;
esac
name="轻屿.app"
source_app="$PWD/$name"
target="$HOME/Applications/Islet.app"
old_brand="$HOME/Applications/$name"
legacy="$HOME/Applications/万能拖拽岛.app"
previous="$target"
if [[ ! -e "$target" && ! -L "$target" ]]; then
  if [[ -e "$old_brand" || -L "$old_brand" ]]; then
    previous="$old_brand"
  elif [[ -e "$legacy" || -L "$legacy" ]]; then
    previous="$legacy"
  fi
fi

island_build_number() {
  local number
  if ! number="$(plutil -extract CFBundleVersion raw "$1/Contents/Info.plist")" ||
     [[ ! "$number" =~ ^[1-9][0-9]*$ ]]; then
    echo "构建号必须为十进制正整数，已停止安装。" >&2
    return 1
  fi
  printf '%s\n' "$number"
}

island_check_idle() {
  # Fail closed if process enumeration is unavailable.
  local processes
  processes="$(/bin/ps -ax -o comm=)"
  if grep -Fxq -e "$target/Contents/MacOS/DropIsland" -e "$old_brand/Contents/MacOS/DropIsland" -e "$legacy/Contents/MacOS/DropIsland" <<< "$processes"; then
    echo "请先保存草稿并退出轻屿。已安装版本保持不变。" >&2
    exit 1
  fi
}

[[ ! "$source_app" -ef "$previous" ]] || { echo "请在独立的项目目录中构建。" >&2; exit 1; }
island_verify_update "$previous" "$source_app" "$migration"
new_version="$(island_build_number "$source_app")"
if [[ -d "$previous" ]]; then
  installed_version="$(island_build_number "$previous")"
  # Compare canonical decimal strings without overflowing Bash arithmetic.
  if [[ ${#new_version} -lt ${#installed_version} ||
        ( ${#new_version} -eq ${#installed_version} && "$new_version" < "$installed_version" ) ]]; then
    echo "已安装版本更新，取消替换。" >&2
    exit 1
  fi
fi
island_check_idle

mkdir -p "$HOME/Applications" .build
stage="$(mktemp -d "$HOME/Applications/.DropIsland.XXXXXXXX")"
island_cleanup_stage() {
  if [[ -d "$stage/previous" && ! -e "$target" && ! -L "$target" && ! -e "$previous" && ! -L "$previous" ]]; then
    mv "$stage/previous" "$previous"
  fi
  # Only discard the temporary candidate. Never delete a retained previous build.
  if [[ -d "$stage" ]]; then
    rm -rf "$stage/$name"
    rmdir "$stage" 2>/dev/null || true
  fi
}
trap island_cleanup_stage EXIT
ditto "$source_app" "$stage/$name"
island_verify_continuity "$source_app" "$stage/$name"
[[ "$(island_build_number "$stage/$name")" == "$new_version" ]] || exit 1
if [[ -d "$previous" ]]; then
  island_check_idle
  mv "$previous" "$stage/previous"
fi
mv "$stage/$name" "$target"
if ! island_verify_continuity "$source_app" "$target"; then
  mv "$target" "$stage/invalid"
  exit 1
fi
island_running() {
  local processes
  processes="$(/bin/ps -ax -o comm=)" || return 2
  grep -Fxq "$target/Contents/MacOS/DropIsland" <<< "$processes"
}

island_launch() {
  open "$target" || return 1
  for attempt in {1..40}; do
    if island_running; then
      sleep 2
      island_running && return 0
    fi
    sleep 0.25
  done
  return 1
}

if ! island_launch; then
  echo "启动失败，保留旧版本。" >&2
  if island_running; then
    echo "启动状态不确定，旧版保存在 $stage" >&2
  elif [[ $? == 1 ]]; then
    mv "$target" "$stage/failed"
    if [[ -d "$stage/previous" ]]; then
      mv "$stage/previous" "$previous"
      open "$previous" || true
    fi
  fi
  exit 1
fi

# Only retire the two bundles verified during this transaction.
island_trash() {
  /usr/bin/swift -e 'import Foundation
    let item = URL(fileURLWithPath: CommandLine.arguments[1])
    try FileManager.default.trashItem(at: item, resultingItemURL: nil)' "$1" ||
    echo "未能移入废纸篓，保留在 $1" >&2
}
if [[ -d "$stage/previous" ]] && island_verify_update "$stage/previous" "$target" "$migration"; then
  island_trash "$stage/previous"
fi
if [[ ! "$source_app" -ef "$target" ]] &&
   island_verify_continuity "$source_app" "$target" &&
   cmp -s "$source_app/Contents/MacOS/DropIsland" "$target/Contents/MacOS/DropIsland"; then
  island_trash "$source_app"
fi
echo "已更新并启动 $target"
