#!/bin/bash -p
# Terminal opens this sealed resource as a document. Never evaluate a shell
# command assembled from a path, release name, URL or pasteboard value.
set -euo pipefail
umask 077
fail() { printf 'Islet: %s\n' "$*" >&2; exit 1; }
[[ $# == 0 && "$0" == /*/Contents/Resources/update.command ]] || fail "请从「设置 → 关于与诊断」启动终端更新。"
bundle="${0%/Contents/Resources/update.command}"
case "$bundle" in
  "$HOME/Applications/Islet.app"|"$HOME/Applications/轻屿.app"|/Applications/Islet.app|/Applications/轻屿.app) ;;
  *) fail "请先将轻屿安装到个人或系统「应用程序」文件夹。";;
esac
script="$bundle/Contents/Resources/install-latest.sh"
[[ ! -L "$bundle" && -f "$script" && ! -L "$script" && -x "$script" ]] || fail "内置安装脚本不可用。"
# A read-only advisory lock is released by the OS on exit or cancellation.
exec 9< "$script"
/usr/bin/lockf -s -t 0 9 || fail "已有更新正在进行。"
printf '正在检查 GitHub 最新正式版…\n'
exec /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$HOME" LC_ALL=en_US.UTF-8 \
  /bin/bash --noprofile --norc "$script" --app "$bundle"
