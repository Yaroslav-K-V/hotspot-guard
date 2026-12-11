#!/usr/bin/env bash
#
# Generates the HotspotGuardCore API reference from the compiler's symbol
# graph (no docc needed — CLT-only machines have none) and writes
# docs/api/HotspotGuardCore.md.
#
# Usage:
#   ./scripts/generate-api-docs.sh           # regenerate the committed file
#   ./scripts/generate-api-docs.sh --check   # fail if the committed file is stale (CI)

set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MODULE="HotspotGuardCore"
TARGET="docs/api/$MODULE.md"

# Extract explicitly from the compiled module. Some CLT/SwiftPM versions use
# the Xcode build system and ignore the driver's -emit-symbol-graph flags.
SCRATCH="$(mktemp -d /tmp/hotspotguard-api.XXXXXX)"
trap 'rm -rf "$SCRATCH"' EXIT
GRAPH="$SCRATCH/$MODULE.symbols.json"
swift build --target "$MODULE"
BIN_PATH="$(swift build --show-bin-path)"
swift symbolgraph-extract -module-name "$MODULE" -I "$BIN_PATH" \
    -target "$(uname -m)-apple-macosx14.0" -sdk "$(xcrun --show-sdk-path)" \
    -output-dir "$SCRATCH" -minimum-access-level public

if [[ ! -f "$GRAPH" ]]; then
    echo "No symbol graph emitted at $GRAPH" >&2
    exit 1
fi

render() {
    python3 scripts/symbolgraph2md.py "$GRAPH" "$MODULE"
}

if [[ "${1:-}" == "--check" ]]; then
    if ! diff -u "$TARGET" <(render) > /dev/null; then
        echo "$TARGET is stale. Run ./scripts/generate-api-docs.sh and commit the result." >&2
        exit 1
    fi
    echo "API docs are up to date."
else
    mkdir -p docs/api
    render > "$TARGET"
    echo "Wrote $TARGET"
fi
