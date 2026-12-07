#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 App/tools/build_app.py "$@"
