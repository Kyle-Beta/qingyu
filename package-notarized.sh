#!/bin/bash
# Creates a verified distributable ZIP without changing the installed app or
# publishing to GitHub. Store notary credentials in the macOS keychain first.
set -euo pipefail
cd "$(dirname "$0")"

identities="$(/usr/bin/security find-identity -v -p codesigning | awk '
  $1 ~ /^[0-9]+\)$/ && length($2) == 40 && $3 == "\"Developer" &&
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
arch="$(uname -m)"
[[ "$arch" == arm64 || "$arch" == x86_64 ]]
source_app="${1:-轻屿.app}"
[[ -d "$source_app" && ! -L "$source_app" ]] ||
  { echo "请指定已有构建的轻屿.app。"; exit 1; }
version="$(plutil -extract CFBundleShortVersionString raw "$source_app/Contents/Info.plist")"
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
[[ "$(plutil -extract CFBundleIdentifier raw "$source_app/Contents/Info.plist")" == local.kyle.DropIsland ]]
[[ "$(lipo -archs "$source_app/Contents/MacOS/DropIsland")" == "$arch" ]]
/usr/bin/codesign --verify --deep --strict "$source_app"
mkdir -p dist
work="$(mktemp -d "$PWD/dist/.notarize.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
app="$work/轻屿.app"
/usr/bin/ditto "$source_app" "$app"
cat > "$work/entitlements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.automation.apple-events</key><true/>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign "$identity" --options runtime --timestamp --entitlements "$work/entitlements.plist" "$app"
/usr/bin/codesign --verify --deep --strict "$app"
metadata="$(/usr/bin/codesign -d --verbose=4 "$app" 2>&1)"
grep -q '^Authority=Developer ID Application:' <<< "$metadata"
# The shipped updater pins the authorized publisher team. A different team
# needs an explicit trust migration in the app before it is distributed.
[[ "$(sed -n 's/^TeamIdentifier=//p' <<< "$metadata")" == 52VML775QX ]] ||
  { echo "证书团队与当前升级器不同。需先确认并迁移受信任的团队，未提交公证。"; exit 1; }
/usr/bin/ditto -c -k --keepParent "$app" "$work/submission.zip"
xcrun notarytool submit "$work/submission.zip" --keychain-profile "$profile" --wait --output-format json > "$work/submission.json" ||
  { cat "$work/submission.json"; exit 1; }
status="$(plutil -extract status raw "$work/submission.json")"
if [[ "$status" != Accepted ]]; then
  cat "$work/submission.json"
  echo "Apple 未接受公证，不会输出发布包。"
  exit 1
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"
/usr/bin/codesign --verify --deep --strict "$app"
/usr/sbin/spctl --assess --type execute --verbose=2 "$app"
/usr/bin/ditto -c -k --keepParent "$app" "$work/final.zip"
mkdir "$work/check"
/usr/bin/ditto -x -k "$work/final.zip" "$work/check"
xcrun stapler validate "$work/check/轻屿.app"
/usr/bin/codesign --verify --deep --strict "$work/check/轻屿.app"
/usr/sbin/spctl --assess --type execute --verbose=2 "$work/check/轻屿.app"
mkdir -p "$PWD/dist/notarized"
out="$PWD/dist/notarized/qingyu-$version-macOS-$arch.zip"
mv "$work/final.zip" "$out"
shasum -a 256 "$out"
