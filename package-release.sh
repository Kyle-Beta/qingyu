#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
source Build/signing.sh
version="$(plutil -extract CFBundleShortVersionString raw Build/Info.plist)"
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
arch="$(uname -m)"
[[ "$arch" == arm64 || "$arch" == x86_64 ]]
./build.sh
mkdir -p dist
out="$PWD/dist/qingyu-$version-macOS-$arch.zip"
stage="$(mktemp -d "$PWD/dist/.package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto -c -k --keepParent "轻屿.app" "$stage/archive.zip"
mkdir "$stage/check"
ditto -x -k "$stage/archive.zip" "$stage/check"
verified="$stage/check/轻屿.app"
island_verify_continuity "轻屿.app" "$verified"
[[ "$(lipo -archs "$verified/Contents/MacOS/DropIsland")" == "$arch" ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$verified/Contents/Info.plist")" == "$version" ]]
mv "$stage/archive.zip" "$out"
shasum -a 256 "$out"
