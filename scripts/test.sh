#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == /Library/Developer/CommandLineTools ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    if [[ ! -d "$DEVELOPER_DIR" ]]; then
        echo 'Tests require full Xcode. Set DEVELOPER_DIR to its Contents/Developer directory.' >&2
        exit 1
    fi
fi
exec swift test --force-resolved-versions "$@"
