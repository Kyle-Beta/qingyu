#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
exec ./install.sh
