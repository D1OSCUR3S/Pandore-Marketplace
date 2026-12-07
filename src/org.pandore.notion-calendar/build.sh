#!/bin/sh
# Builds the Notion Calendar addon into the package folder addons/org.pandore.notion-calendar/.
#
# Needs macOS on arm64, Xcode (swiftc), cargo, and a checkout of the Pandore
# repository for the native SDK: ../Pandore next to this repository, or the
# path in PANDORE. The Pandore checkout is only read; the SDK is built in a
# temporary directory.
#
# Run it only when the version in manifest.toml was bumped: a rebuilt binary
# can differ byte for byte, and a published version is never replaced.
set -eu

SRC=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SRC/../.." && pwd)
PANDORE=${PANDORE:-$(cd "$ROOT/.." && pwd)/Pandore}
OUT="$ROOT/addons/org.pandore.notion-calendar"

test -f "$PANDORE/crates/pandore-native-sdk/include/pandore_native.h" || {
    echo "Pandore checkout not found at $PANDORE (set PANDORE)" >&2
    exit 1
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

CARGO_TARGET_DIR="$TMP/target" cargo build --release --locked \
    --manifest-path "$PANDORE/Cargo.toml" -p pandore-native-sdk

mkdir -p "$TMP/CPandoreNative"
cat > "$TMP/CPandoreNative/module.modulemap" <<EOF
module CPandoreNative [system] {
    header "$PANDORE/crates/pandore-native-sdk/include/pandore_native.h"
    link "pandore_native_sdk"
    export *
}
EOF

rm -rf "$OUT"
mkdir -p "$OUT/bin"
cp "$SRC/manifest.toml" "$SRC/icon.svg" "$OUT/"
cp -R "$SRC/locales" "$OUT/"
xcrun swiftc -O -swift-version 6 -module-cache-path "$TMP/module-cache" \
    -I "$TMP/CPandoreNative" -L "$TMP/target/release" \
    "$SRC/main.swift" -o "$OUT/bin/pandore-notion-calendar"
echo "package in $OUT"
