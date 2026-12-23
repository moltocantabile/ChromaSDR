#!/usr/bin/env bash
set -euo pipefail
exec uv run --python 3.12 "$(dirname "$0")/ota-validation.py" "$@"
