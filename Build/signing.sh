# Shared by the local build, upgrade and signing regression test.
# The signing key stays with macOS. An absent or ambiguous identity is an error.
island_bundle_id=local.kyle.DropIsland

island_check_bundle() {
  local bundle="$1"
  [[ -d "$bundle" && ! -L "$bundle" &&
     "$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist")" == "$island_bundle_id" &&
     "$(plutil -extract CFBundleExecutable raw "$bundle/Contents/Info.plist")" == DropIsland ]] || {
    echo "应用路径或标识不符合预期，已停止。" >&2
    return 1
  }
  codesign --verify --strict "$bundle"
}

island_identity() {
  local available selected count
  available="$(/usr/bin/security find-identity -v -p codesigning | awk '
    $1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[a-fA-F0-9]+$/ && $3 == "\"Apple" && $4 == "Development:" {print toupper($2)}
    ' | sort -u)" || return 1
  count="$(printf '%s\n' "$available" | awk 'NF{n++} END{print n+0}')"
  selected="$(printf '%s' "${ISLAND_SIGNING_IDENTITY:-}" | tr '[:lower:]' '[:upper:]')"
  if [[ -n "$selected" ]]; then
    if [[ ! "$selected" =~ ^[A-F0-9]{40}$ ]] || ! grep -Fxq "$selected" <<< "$available"; then
      echo "指定的 Apple Development 证书不可用，已停止签名。" >&2
      return 1
    fi
  elif [[ "$count" == 1 ]]; then
    selected="$available"
  else
    echo "找到 $count 张可用的 Apple Development 证书。请检查登录钥匙串，或用 ISLAND_SIGNING_IDENTITY 指定证书指纹。" >&2
    return 1
  fi
  printf '%s\n' "$selected"
}

island_requirement() {
  local rule
  rule="$(codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p')" || return 1
  if [[ "$rule" != *"identifier \"$island_bundle_id\""* || "$rule" != *"anchor apple"* || "$rule" == *cdhash* ]]; then
    echo "签名缺少稳定的 Apple 代码身份。" >&2
    return 1
  fi
  printf '%s\n' "$rule"
}

island_verify_continuity() {
  local old="$1" new="$2" old_rule new_rule
  island_check_bundle "$old" && island_check_bundle "$new" || return 1
  old_rule="$(island_requirement "$old")" && new_rule="$(island_requirement "$new")" || return 1
  if ! codesign --verify --strict -R="$old_rule" "$new" ||
     ! codesign --verify --strict -R="$new_rule" "$old"; then
    echo "新旧版本无法相互验证签名身份，保留已安装版本。" >&2
    return 1
  fi
}

island_sign() {
  local bundle="$1" identity="$2"
  [[ "$identity" =~ ^[A-F0-9]{40}$ ]] || return 1
  [[ "$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist")" == "$island_bundle_id" ]] || return 1
  /usr/bin/codesign --force --sign "$identity" --timestamp=none "$bundle" || return 1
  island_check_bundle "$bundle" && island_requirement "$bundle" >/dev/null
}

island_is_adhoc() {
  codesign -d -r- "$1" 2>&1 | grep -Eq '^#? ?designated => cdhash H"[[:xdigit:]]+"$'
}

island_verify_update() {
  local previous="$1" next="$2" migration="${3:-no}"
  island_check_bundle "$next" && island_requirement "$next" >/dev/null || return 1
  [[ ! -e "$previous" && ! -L "$previous" ]] && return 0
  island_check_bundle "$previous" || return 1
  if island_is_adhoc "$previous"; then
    if [[ "$migration" != yes ]]; then
      echo "旧版使用临时签名。首次迁移请运行 ./install.sh --migrate-adhoc，系统可能需要重新授权一次。" >&2
      return 1
    fi
    echo "首次从临时签名切换到 Apple Development。"
  else
    island_verify_continuity "$previous" "$next" || return 1
    echo "新旧版本的代码签名身份相互兼容。"
  fi
}
