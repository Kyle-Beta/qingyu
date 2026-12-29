# Shared checks for both distribution archives. Bash 3.2's errexit does not
# reliably stop after a standalone [[ ... ]], so reject invalid input explicitly.
package_fail() { echo "$1" >&2; exit 1; }

check_destination() {
  local dir
  for dir in dist "${1%/*}"; do
    [[ ! -L "$dir" && ( ! -e "$dir" || -d "$dir" ) ]] || package_fail "发布目录无效，已停止。"
  done
  [[ ! -L "$1" && ( ! -e "$1" || -f "$1" ) ]] || package_fail "发布包路径无效，已停止。"
}

plist_string() {
  # Don't let command substitution silently trim a newline in a version.
  plutil -extract "$1" raw -expect string -n "$2" | tr '\000\n' '??'
}

# Compare canonical unsigned decimals without overflowing shell arithmetic.
within_limit() {
  [[ ${#1} -lt ${#2} || ( ${#1} -eq ${#2} && ! "$1" > "$2" ) ]]
}

package_version() {
  local version build component
  [[ "$(plist_string CFBundleIdentifier "$1")" == local.kyle.DropIsland &&
     "$(plist_string CFBundleExecutable "$1")" == DropIsland ]] || package_fail "应用标识或主程序不匹配。"
  version="$(plist_string CFBundleShortVersionString "$1")" || package_fail "无法读取版本号。"
  build="$(plist_string CFBundleVersion "$1")" || package_fail "无法读取构建号。"
  [[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || package_fail "版本号无效。"
  # ReleaseUpdates.Version uses UInt32 components and InstalledUpdate requires a positive UInt64 build.
  for component in ${version//./ }; do
    within_limit "$component" 4294967295 || package_fail "版本号超出更新器支持的范围。"
  done
  [[ "$build" =~ ^[1-9][0-9]*$ ]] && within_limit "$build" 18446744073709551615 || package_fail "构建号无效。"
  printf '%s\n' "$version"
}

check_package_arch() {
  local found
  found="$(/usr/bin/lipo -archs "$1/Contents/MacOS/DropIsland")" || package_fail "无法读取应用架构。"
  [[ ( "$2" == arm64 || "$2" == x86_64 ) && "$found" == "$2" ]] || package_fail "构建架构与本机不匹配。"
}

# Official updates must also satisfy the publisher check in InstalledUpdate.
# Leave local building and installation independent of the release team.
check_package_publisher() {
  local rule='identifier "local.kyle.DropIsland" and anchor apple generic and certificate leaf[subject.OU] = "52VML775QX"'
  case "$2" in
    development) rule+=' and certificate leaf[subject.CN] = "Apple Development:"*' ;;
    distribution) rule+=' and certificate leaf[subject.CN] = "Developer ID Application:"*' ;;
    *) package_fail "未知的签名类型。" ;;
  esac
  /usr/bin/codesign --verify --deep --strict -R="$rule" "$1" ||
    package_fail "签名类型或发布团队与当前升级器不匹配。"
}

# Copy only build.sh's signed files. Default ditto copies Finder metadata and
# arbitrary extended attributes into AppleDouble entries in the submitted ZIP.
stage_package() {
  local source_app="$1" app="$2" dir name file
  [[ -d "$source_app" && ! -L "$source_app" ]] || package_fail "请指定已有构建的轻屿.app。"
  for dir in Contents Contents/{MacOS,Resources,_CodeSignature}; do
    [[ -d "$source_app/$dir" && ! -L "$source_app/$dir" ]] || package_fail "应用目录结构无效。"
  done
  mkdir -p "$app/Contents/"{MacOS,Resources,_CodeSignature}
  for name in Info.plist MacOS/DropIsland Resources/{Islet.icns,island-run,island-ai-hook,install-latest.sh,update.command} _CodeSignature/CodeResources; do
    file="$source_app/Contents/$name"
    [[ -f "$file" && -s "$file" && ! -L "$file" ]] || package_fail "应用缺少必需文件或包含链接。"
    /bin/cp -X "$file" "$app/Contents/$name"
  done
  for name in MacOS/DropIsland Resources/{island-run,island-ai-hook,install-latest.sh,update.command}; do
    [[ -x "$app/Contents/$name" ]] || package_fail "应用程序或辅助脚本不可执行。"
  done
  /usr/bin/codesign --verify --deep --strict "$source_app"
  /usr/bin/codesign --verify --deep --strict "$app"
}

make_archive() {
  local bytes
  /usr/bin/ditto -c -k --keepParent "$1" "$2"
  # Match InstalledUpdate.fetch/unpack. Expect one bundle, no metadata siblings.
  bytes="$(/usr/bin/stat -f %z "$2")"
  [[ "$bytes" =~ ^[1-9][0-9]*$ && "$bytes" -le 33554432 ]] &&
    /usr/bin/zipinfo -t "$2" | awk '
      $2 == "files," && $4 == "bytes" && $1 <= 512 && $3 <= 67108864 { ok = 1 }
      END { exit !ok }
    ' || package_fail "发布包无效或超出更新器的大小限制。"
  # In addition to the standard build, stapler may add Contents/CodeResources.
  LC_ALL=en_US.UTF-8 /usr/bin/zipinfo -1 "$2" | awk '
    /^轻屿[.]app\/(Contents\/)?$/ { next }
    /^轻屿[.]app\/Contents\/(Info[.]plist|CodeResources|_CodeSignature\/(CodeResources)?|MacOS\/(DropIsland)?|Resources\/(Islet[.]icns|island-run|island-ai-hook|install-latest[.]sh|update[.]command)?)$/ { next }
    { exit 1 }
    END { if (!NR) exit 1 }
  ' || package_fail "发布包中存在额外文件。"
}

publish_archive() {
  local digest
  digest="$(shasum -a 256 < "$1" | awk '{print $1}')"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || package_fail "无法核实发布包校验和。"
  check_destination "$2"
  mkdir -p "${2%/*}"
  mv -fh "$1" "$2"
  printf '%s  %s\n' "$digest" "$2"
}
