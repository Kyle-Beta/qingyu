#!/bin/bash
set -euo pipefail
unset CDPATH
cd -P "$(dirname "$0")"
source Build/signing.sh
source Build/package.sh
export LC_ALL=C
[[ ! -L dist ]] || package_fail "发布目录无效，已停止。"
mkdir -p dist
stage="$(mktemp -d "$PWD/dist/.package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
# The version in the filename and the package must refer to one build.
cp -X Build/Info.plist "$stage/Info.plist"
version="$(package_version "$stage/Info.plist")"
arch="$(uname -m)"
[[ "$arch" == arm64 || "$arch" == x86_64 ]] || package_fail "此架构不支持打包。"
out="$PWD/dist/qingyu-$version-macOS-$arch.zip"
check_destination "$out"
./build.sh
check_destination "$out"
app="$stage/轻屿.app"
stage_package "轻屿.app" "$app"
cmp -s "$stage/Info.plist" "$app/Contents/Info.plist" || package_fail "构建期间应用信息已变化，请重新打包。"
check_package_arch "$app" "$arch"
make_archive "$app" "$stage/archive.zip"
mkdir "$stage/check"
/usr/bin/ditto -x -k "$stage/archive.zip" "$stage/check"
verified="$stage/check/轻屿.app"
island_verify_continuity "轻屿.app" "$verified"
check_package_publisher "$verified" development
check_package_arch "$verified" "$arch"
cmp -s "$stage/Info.plist" "$verified/Contents/Info.plist" || package_fail "解包后的应用信息不匹配。"
publish_archive "$stage/archive.zip" "$out"
