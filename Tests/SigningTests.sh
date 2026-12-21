#!/bin/bash
# Run on a Mac with two already-signed workspace builds. Never launch either one.
set -euo pipefail
source "$(dirname "$0")/../Build/signing.sh"

if [[ $# -ne 2 ]]; then
  echo "用法  $0 旧版.app 新版.app" >&2
  exit 2
fi
previous="$1"
next="$2"

fail() {
  echo "FAIL · $1" >&2
  exit 1
}

development_hash() {
  local app="$1" hash
  island_check_bundle "$app" >/dev/null 2>&1 || return 1
  # Check the certificate type without displaying the developer name or team.
  codesign --verify --strict \
    '-R=anchor apple generic and certificate leaf[subject.CN] = "Apple Development:"*' \
    "$app" >/dev/null 2>&1 || return 1
  hash="$(codesign --display --verbose=4 "$app" 2>&1 | sed -n 's/^CDHash=//p')" || return 1
  [[ "$hash" =~ ^[[:xdigit:]]{40}$ ]] || return 1
  printf '%s\n' "$hash"
}

expect_rejected() {
  local message="$1"
  shift
  if island_verify_update "$@" >/dev/null 2>&1; then fail "$message"; fi
}

old_hash="$(development_hash "$previous")" || fail "旧版的应用标识或 Apple Development 签名无法验证。"
new_hash="$(development_hash "$next")" || fail "新版的应用标识或 Apple Development 签名无法验证。"
[[ "$old_hash" != "$new_hash" ]] || fail "两个构建的 CDHash 相同，请提供不同版本。"
island_verify_continuity "$previous" "$next" >/dev/null 2>&1 || fail "新旧版本的签名要求未通过双向验证。"
island_verify_update "$previous" "$next" >/dev/null 2>&1 || fail "正常更新被拒绝。"
echo "PASS · 两个不同构建均通过 Apple Development 签名和双向身份验证。"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
adhoc="$work/临时签名.app"
ditto "$next" "$adhoc" >/dev/null 2>&1 || fail "创建测试副本失败。"
[[ ! -L "$adhoc/Contents" && ! -L "$adhoc/Contents/MacOS" &&
   ! -L "$adhoc/Contents/MacOS/DropIsland" ]] || fail "测试副本的可执行路径包含符号链接。"
codesign --force --sign - "$adhoc" >/dev/null 2>&1 || fail "无法为测试副本签署临时签名。"
island_check_bundle "$adhoc" >/dev/null 2>&1 && island_is_adhoc "$adhoc" || fail "测试副本的临时签名无效。"

expect_rejected "错误允许回退到临时签名。" "$previous" "$adhoc"
expect_rejected "迁移标志错误地允许回退到临时签名。" "$previous" "$adhoc" yes
expect_rejected "错误允许以临时签名首次安装。" "$work/未安装.app" "$adhoc" yes
expect_rejected "未明确允许时仍接受了临时签名迁移。" "$adhoc" "$next"
island_verify_update "$adhoc" "$next" yes >/dev/null 2>&1 || fail "明确允许的一次性迁移被拒绝。"
echo "PASS · 禁止临时签名安装和降级，仅允许明确指定的首次迁移。"
