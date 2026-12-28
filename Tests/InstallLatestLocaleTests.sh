#!/bin/bash
# Exercise the exact post-swap messages using macOS's system Bash, not just
# syntax checking. The UTF-8 locale makes unbraced variables adjacent to
# multibyte punctuation unsafe in Bash 3.2.
set -euo pipefail
cd "$(dirname "$0")/.."
/bin/bash -n install-latest.sh
lines=$(grep -E '^echo "(正在启动 Islet|已成功安装并启动 Islet)' install-latest.sh)
[[ $(printf '%s\n' "$lines" | wc -l | tr -d ' ') == 2 ]]
for locale in en_US.UTF-8 zh_CN.UTF-8 C; do
    output=$(LC_ALL="$locale" /bin/bash -uc 'version=3.0.7; eval "$1"' -- "$lines")
    [[ "$output" == $'正在启动 Islet 3.0.7…\n已成功安装并启动 Islet 3.0.7。' ]]
done
echo 'PASS · system Bash post-swap startup and completion messages in UTF-8 and C locales'
