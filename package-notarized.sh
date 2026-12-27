#!/bin/bash
# Creates a verified distributable ZIP without changing the installed app or
# publishing to GitHub. Store notary credentials in the macOS keychain first.
set -euo pipefail
unset CDPATH
export LC_ALL=C

[[ $# -le 1 && ( $# == 0 || -n "${1-}" ) ]] || { echo "用法  $0 [轻屿.app]" >&2; exit 2; }
source_app="${1-轻屿.app}"
if [[ $# == 1 && "$source_app" != /* ]]; then source_app="$PWD/$source_app"; fi
cd -P "$(dirname "$0")"
while [[ "$source_app" != / && "$source_app" == */ ]]; do source_app="${source_app%/}"; done
source Build/package.sh
[[ ! -L dist ]] || package_fail "发布目录无效，已停止。"
mkdir -p dist
work="$(mktemp -d "$PWD/dist/.notarize.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
app="$work/轻屿.app"
stage_package "$source_app" "$app"
info="$app/Contents/Info.plist"
version="$(package_version "$info")"
arch="$(uname -m)"
check_package_arch "$app" "$arch"
out="$PWD/dist/notarized/qingyu-$version-macOS-$arch.zip"
check_destination "$out"

identities="$(/usr/bin/security find-identity -v -p codesigning | awk '
  $1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[a-fA-F0-9]+$/ && $3 == "\"Developer" &&
    $4 == "ID" && $5 == "Application:" { print toupper($2) }
' | sort -u)"
identity="$(printf '%s' "${QINGYU_DEVELOPER_ID:-}" | tr '[:lower:]' '[:upper:]')"
if [[ -z "$identity" ]]; then
  count="$(printf '%s\n' "$identities" | awk 'NF { n++ } END { print n+0 }')"
  if [[ "$count" != 1 ]]; then
    echo "需要一张可用的 Developer ID Application 证书及其私钥；找到 $count 张。"
    echo "多张证书时使用 QINGYU_DEVELOPER_ID 指定本机签名指纹。"
    exit 1
  fi
  identity="$identities"
fi
[[ "$identity" =~ ^[A-F0-9]{40}$ ]] && grep -Fxq -- "$identity" <<< "$identities" ||
  { echo "指定身份不是本机可用的 Developer ID Application 证书。"; exit 1; }
profile="${QINGYU_NOTARY_PROFILE:-Qingyu-Notary}"
cat > "$work/entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.automation.apple-events</key><true/>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign "$identity" --options runtime --timestamp --entitlements "$work/entitlements.plist" "$app"

verify_stapled() {
  /usr/bin/xcrun stapler validate "$1"
  check_package_publisher "$1" distribution
  /usr/sbin/spctl --assess --type execute "$1" > "$work/assessment.log" 2>&1 ||
    package_fail "macOS 未通过应用安全评估。"
}

check_package_publisher "$app" distribution
make_archive "$app" "$work/submission.zip"
if ! /usr/bin/xcrun notarytool submit "$work/submission.zip" --keychain-profile "$profile" --wait --output-format json \
       > "$work/submission.json" 2> "$work/submission.log" ||
   [[ "$(plist_string status "$work/submission.json" 2>/dev/null)" != Accepted ]]; then
  # Keep raw replies (including profile details and local paths) out of logs.
  id="$(plist_string id "$work/submission.json" 2>/dev/null || true)"
  if [[ "$id" =~ ^[0-9A-Fa-f-]{36}$ ]]; then echo "公证任务 ID  $id" >&2; fi
  package_fail "未收到 Apple 的公证通过结果，请检查公证历史及钥匙串配置。"
fi
/usr/bin/xcrun stapler staple "$app"
verify_stapled "$app"
make_archive "$app" "$work/final.zip"
mkdir "$work/check"
/usr/bin/ditto -x -k "$work/final.zip" "$work/check"
verified="$work/check/轻屿.app"
verify_stapled "$verified"
cmp -s "$info" "$verified/Contents/Info.plist" || package_fail "解包后的应用信息不匹配。"
check_package_arch "$verified" "$arch"
publish_archive "$work/final.zip" "$out"
