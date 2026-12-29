#!/bin/bash
# Exercise the real package script and ZIP round trip with a synthetic app.
# Redirect all identity, signing, notarization and Gatekeeper calls only in
# the disposable script copy. No test hooks or alternate signing paths ship.
set -euo pipefail
unset CDPATH QINGYU_DEVELOPER_ID QINGYU_NOTARY_PROFILE
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export MOCK_BIN="$work/tools" MOCK_STATE="$work/state"
repo="$work/Build folder"
export MOCK_DIST="$repo/dist"
app="$repo/轻屿.app"
info="$app/Contents/Info.plist"
script="$repo/package-notarized.sh"
mkdir -p "$MOCK_BIN" "$MOCK_STATE" "$repo/Build" "$app/Contents/"{MacOS,Resources,_CodeSignature}
fail() { echo "FAIL · 公证打包 · $1" >&2; exit 1; }

cat > "$MOCK_BIN/stub" <<'MOCK'
#!/bin/bash
set -euo pipefail
case "${0##*/}" in
  security)
    [[ "$*" == "find-identity -v -p codesigning" ]] || exit 1
    echo '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Developer ID Application: Fixture"'
    if [[ "$MODE" == multiple ]]; then
      echo '  2) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Developer ID Application: Other"'
    fi ;;
  lipo)
    [[ "$1" == -archs && -f "$2" ]] || exit 1
    if [[ "$MODE" == architecture || ( "$MODE" == verified-arch && "$2" == */check/* ) ]]; then
      echo other
    else
      uname -m
    fi ;;
  stat)
    if [[ "$MODE" == compressed ]]; then echo 33554433; else exec /usr/bin/stat "$@"; fi ;;
  zipinfo)
    if [[ "$MODE" == expanded ]]; then echo "12 files, 67108865 bytes uncompressed"; else exec /usr/bin/zipinfo "$@"; fi ;;
  codesign)
    app="${!#}"
    seal="$app/Contents/_CodeSignature/CodeResources"
    if [[ "$1" == --force ]]; then
      [[ "$app" == */.notarize.*/轻屿.app && "$*" == *"--options runtime --timestamp --entitlements "* &&
        "$3" == AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA ]] || exit 1
      echo signed > "$seal"
      if [[ "$MODE" == metadata ]]; then echo private-note > "$app/Contents/Resources/.DS_Store"; fi
    else
      [[ "$*" == "--verify --deep --strict "* && -f "$seal" ]] || exit 1
      if grep -qx signed "$seal"; then
        [[ "$*" == *"anchor apple generic"* && "$*" == *'certificate leaf[subject.OU] = "52VML775QX"'* &&
           "$*" == *"Developer ID Application:"* && "$MODE" != team ]] || exit 1
        /usr/bin/csreq -r "${4#-R}" # Validate the expression, without an identity or signed app.
      elif [[ "$4" == -R=* ]]; then
        [[ "$*" == *"anchor apple generic"* && "$*" == *'certificate leaf[subject.OU] = "52VML775QX"'* &&
           "$*" == *"Apple Development:"* && "$MODE" != team ]] || exit 1
        /usr/bin/csreq -r "${4#-R}"
      else
        [[ "$MODE" != signature ]] || exit 1
      fi
    fi ;;
  xcrun)
    case "$1 $2" in
      "notarytool submit")
        [[ "$4" == --keychain-profile && "$5" == "${QINGYU_NOTARY_PROFILE:-Qingyu-Notary}" &&
            "$6 $7 $8" == "--wait --output-format json" ]] || exit 1
        cp "$3" "$MOCK_STATE/submitted.zip"
        case "$MODE" in
          transport) echo "private-reply" >&2; echo '{"status":"Accepted"}'; exit 1 ;;
          rejected) echo '{"status":"Invalid","message":"private-reply"}' ;;
          malformed) echo '{"status":"Accepted\n"}' ;;
          switched)
            mv "$MOCK_DIST/notarized" "$MOCK_STATE/previous"
            ln -s "$MOCK_STATE/previous" "$MOCK_DIST/notarized"
            echo '{"status":"Accepted"}' ;;
          *) echo '{"status":"Accepted"}' ;;
        esac ;;
      "stapler staple") echo ticket > "$3/Contents/CodeResources" ;;
      "stapler validate")
        grep -qx ticket "$3/Contents/CodeResources"
        [[ "$MODE" != ticket || "$3" != */check/* ]] || exit 1 ;;
      *) exit 1 ;;
    esac ;;
  spctl)
    echo private-reply >&2
    [[ "$*" == "--assess --type execute "* && ( "$MODE" != gatekeeper || "$*" != */check/* ) ]] || exit 1 ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$MOCK_BIN/stub"
for tool in security codesign xcrun spctl lipo stat zipinfo; do ln -s stub "$MOCK_BIN/$tool"; done
export PATH="$MOCK_BIN:/usr/bin:/bin:/usr/sbin:/sbin"
for part in package-notarized.sh Build/package.sh package-release.sh; do
  sed -E 's@/usr/s?bin/(security|codesign|xcrun|spctl|lipo|stat|zipinfo)@"$MOCK_BIN"/\1@g' "$part" > "$repo/$part"
  if grep -Eq '/usr/s?bin/(security|codesign|xcrun|spctl|lipo)' "$repo/$part"; then fail "未隔离系统命令"; fi
done

cp Build/Info.plist "$work/reference.plist"
plutil -replace CFBundleShortVersionString -string 3.0.0 "$work/reference.plist"
plutil -replace CFBundleVersion -string 45 "$work/reference.plist"
cp "$work/reference.plist" "$info"
for item in MacOS/DropIsland Resources/{island-run,island-ai-hook,Islet.icns,install-latest.sh,update.command} _CodeSignature/CodeResources; do
  echo fixture > "$app/Contents/$item"
done
chmod +x "$app/Contents/MacOS/DropIsland" "$app/Contents/Resources/"{island-*,install-latest.sh,update.command}
helper="$app/Contents/Resources/island-run"
echo "private-note" > "$app/Contents/Resources/.DS_Store"
xattr -w com.example.note private-metadata "$helper"
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
zip="$repo/dist/notarized/qingyu-$version-macOS-$(uname -m).zip"
submitted="$MOCK_STATE/submitted.zip"
cd "$work"

attempt() {
  local expected="$1" result=ok
  export MODE="$2"
  shift 2
  rm -f "$submitted"
  /bin/bash "$script" "$@" > "$work/result" 2>&1 || result=error
  [[ "$result" == "$expected" ]] || { cat "$work/result" >&2; fail "$MODE 结果不符合预期"; }
  if grep -q private-reply "$work/result"; then fail "公证原始回执进入日志"; fi
  if compgen -G "$repo/dist/.notarize.*" >/dev/null; then fail "遗留临时包"; fi
}
reject_before_upload() {
  attempt error "$@"
  [[ ! -e "$submitted" ]] || fail "$1 在检查前已提交"
}

attempt ok standard
[[ -f "$zip" && -f "$submitted" && "$(xattr -p com.example.note "$helper")" == private-metadata ]] ||
  fail "未生成发布包或误改源文件"
grep -qx fixture "$app/Contents/_CodeSignature/CodeResources" || fail "误签原始应用"
grep -q "^$(shasum -a 256 "$zip" | awk '{print $1}')  " "$work/result" || fail "校验和不符"
for archive in "$submitted" "$zip"; do
  folder="$work/${archive##*/}.check"
  ditto -x -k "$archive" "$folder"
  restored="$folder/轻屿.app/Contents"
  [[ -x "$restored/Resources/install-latest.sh" && -x "$restored/Resources/update.command" &&
     -x "$restored/Resources/island-run" && ! -f "$restored/Resources/.DS_Store" ]] || fail "包内容有误"
  if xattr -p com.example.note "$restored/Resources/island-run" >/dev/null 2>&1; then fail "泄漏本机扩展属性"; fi
done
[[ ! -f "$work/submitted.zip.check/轻屿.app/Contents/CodeResources" ]] || fail "提交顺序错误"
grep -qx ticket "$restored/CodeResources" || fail "公证票据丢失"
echo "PASS · 离线公证打包只提交标准构建，保留原件并回读 ZIP、票据和校验和。"

for field in CFBundleExecutable:Other CFBundleIdentifier:other CFBundleShortVersionString:1.2.3-beta \
             CFBundleShortVersionString:4294967296.0.0 \
             CFBundleVersion:0 CFBundleVersion:01 CFBundleVersion:18446744073709551616; do
  plutil -replace "${field%%:*}" -string "${field#*:}" "$info"
  reject_before_upload "$field"
  cp "$work/reference.plist" "$info"
done
plutil -replace CFBundleVersion -integer 123 "$info"
reject_before_upload wrong-type
cp "$work/reference.plist" "$info"
mv "$helper" "$work/original"
reject_before_upload missing
ln -s "$work/original" "$helper"
reject_before_upload symlink
unlink "$helper"
mv "$work/original" "$helper"
for name in install-latest.sh update.command; do
  chmod -x "$app/Contents/Resources/$name"
  reject_before_upload not-executable
  chmod +x "$app/Contents/Resources/$name"
done
reject_before_upload empty ""
reject_before_upload extra "$app" unexpected
for reason in signature architecture multiple team compressed expanded metadata; do reject_before_upload "$reason"; done
mv "$zip" "$work/good.zip"
mkdir "$zip"
reject_before_upload directory
rmdir "$zip"
ln -s "$work/good.zip" "$zip"
reject_before_upload destination
unlink "$zip"
cp "$work/good.zip" "$zip"
echo "PASS · 不提交入口、构建号、架构、签名、资源、大小或输出路径不合规的应用。"

for reason in rejected transport malformed ticket gatekeeper verified-arch; do
  attempt error "$reason"
  [[ -f "$submitted" ]] && cmp -s "$work/good.zip" "$zip" || fail "$reason 未保留旧发布包"
done
attempt error switched
[[ -L "$MOCK_DIST/notarized" ]] && cmp -s "$work/good.zip" "$zip" || fail "等待公证时目录被替换仍发布"
unlink "$MOCK_DIST/notarized"
mv "$MOCK_STATE/previous" "$MOCK_DIST/notarized"
export QINGYU_DEVELOPER_ID=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa QINGYU_NOTARY_PROFILE="Test Profile"
plutil -replace CFBundleShortVersionString -string 4294967295.0.1 "$info"
plutil -replace CFBundleVersion -string 18446744073709551615 "$info"
attempt ok multiple "Build folder/轻屿.app"
echo "PASS · 拒绝公证及回读失败时保留旧包，不暴露回执，多证书可指定身份。"

# The Apple Development ZIP uses the same manifest, clean copy and archive checks.
# Stub the build itself and the signing continuity function. No identity is needed.
cp "$work/reference.plist" "$repo/Build/Info.plist"
cp "$work/reference.plist" "$info"
cat > "$repo/build.sh" <<'BUILD'
#!/bin/bash
set -euo pipefail
if [[ "$MODE" == concurrent ]]; then
  plutil -replace CFBundleShortVersionString -string 3.1.0 Build/Info.plist
  plutil -replace CFBundleVersion -string 46 Build/Info.plist
fi
cp Build/Info.plist 轻屿.app/Contents/Info.plist
if [[ "$MODE" == changed ]]; then
  plutil -replace CFBundleVersion -string 100000 轻屿.app/Contents/Info.plist
fi
BUILD
chmod +x "$repo/build.sh"
cat > "$repo/Build/signing.sh" <<'SIGNING'
island_verify_continuity() {
  [[ "$1" == 轻屿.app && "$2" == */check/轻屿.app && "$MODE" != continuity ]] || return 1
}
SIGNING
script="$repo/package-release.sh"
zip="$repo/dist/qingyu-$version-macOS-$(uname -m).zip"
attempt ok standard
cp "$zip" "$work/development.zip"
[[ ! -e "$submitted" ]] || fail "普通发布包不应发起公证"
grep -q "^$(shasum -a 256 "$zip" | awk '{print $1}')  " "$work/result" || fail "普通发布包校验和不符"
for reason in changed verified-arch architecture continuity signature compressed expanded team concurrent; do
  attempt error "$reason"
  cmp -s "$work/development.zip" "$zip" || fail "普通打包失败后未保留旧包"
  cp "$work/reference.plist" "$repo/Build/Info.plist"
done
plutil -replace CFBundleShortVersionString -string "1.2.3-beta" "$repo/Build/Info.plist"
attempt error version
[[ ! -e "$repo/dist/qingyu-1.2.3-beta-macOS-$(uname -m).zip" ]] || fail "普通发布包未拒绝无效版本"
if compgen -G "$repo/dist/.package.*" >/dev/null; then fail "遗留普通打包临时文件"; fi
echo "PASS · 普通发布包按同一规则校验版本、签名、架构、容量及失败回滚。"
