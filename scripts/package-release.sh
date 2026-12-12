#!/usr/bin/env bash
# Usage: scripts/package-release.sh <version> <outdir>
# Builds odin-http-<version>.{tar.gz,zip} and SHA256SUMS.txt in <outdir>.
set -euo pipefail
VERSION=$1
OUT=$(mkdir -p "$2" && cd "$2" && pwd)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cd "$(dirname "$0")/.."
mkdir "$STAGE/odin-http"
cp http/*.odin LICENSE README.md SECURITY.md "$STAGE/odin-http/"
(
  cd "$STAGE"
  tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='UTC 1970-01-01' -czf "$OUT/odin-http-$VERSION.tar.gz" odin-http
  zip -qrX "$OUT/odin-http-$VERSION.zip" odin-http
)
(cd "$OUT" && sha256sum "odin-http-$VERSION.tar.gz" "odin-http-$VERSION.zip" > SHA256SUMS.txt)
