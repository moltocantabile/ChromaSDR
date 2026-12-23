#!/bin/bash
set -euo pipefail

# Run each replay against the same build when launched from test-matrix.sh.
if [[ -n ${CHROMASDR_TEST_RUNNER:-} ]]; then
    exec "$CHROMASDR_TEST_RUNNER"
fi
exec swift run --scratch-path "${SWIFTPM_BUILD_DIR:-.build}" --jobs 2 -c release ChromaSDRTests
