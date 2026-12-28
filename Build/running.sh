# All copies in this login share preferences, history and recovery files.
# A standalone build only replaces its own output. Installation also launches
# that copy, so it must wait for all other copies to be closed by the user.
island_check_idle() {
  local processes executable
  processes="$(/bin/ps -U "$UID" -xww -o comm=)" || {
    echo "无法确认轻屿是否正在运行，已停止操作。" >&2
    return 1
  }
  while IFS= read -r executable; do
    [[ "$executable" == *.[aA][pP][pP]/Contents/MacOS/DropIsland ]] || continue
    if [[ $# -gt 0 ]]; then
      [[ "$executable" == "$1/Contents/MacOS/DropIsland" ||
         "$executable" -ef "$1/Contents/MacOS/DropIsland" ]] || continue
      echo "项目目录中的轻屿正在运行。请先保存草稿并退出，原构建保持不变。" >&2
    else
      echo "请先保存草稿并退出正在运行的轻屿。此脚本只更新 ~/Applications/Islet.app，已安装版本保持不变。" >&2
    fi
    return 1
  done <<< "$processes"
  return 0
}
