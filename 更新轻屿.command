#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
source Build/running.sh
island_check_idle
./build.sh
exec ./install.sh
