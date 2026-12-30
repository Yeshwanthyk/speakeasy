#!/usr/bin/env bash
# Builds libengine.a and engine.h from blood/engine with the pinned Blood
# compiler, which it downloads into build/vendor when it is not installed.
# Usage: script/build_engine.sh <output directory>
set -euo pipefail

BLOOD_VERSION="0.0.28"
BLOOD_SHA256="67037f4b13d6e8eacfd9f320dac2a02f9f6fe393263bed06d02ba281db2d9ee1"
OUTPUT="${1:?output directory required}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

toolchain="$HOME/.blood/toolchains/v$BLOOD_VERSION"
if [[ ! -x "$toolchain/blood" ]]; then
  toolchain="$ROOT_DIR/build/vendor/blood-$BLOOD_VERSION"
fi
if [[ ! -x "$toolchain/blood" ]]; then
  mkdir -p "$ROOT_DIR/build/vendor"
  download="$(mktemp -d "$ROOT_DIR/build/vendor/.blood.XXXXXX")"
  trap 'rm -rf "$download"' EXIT
  curl --fail --silent --show-error --location \
    "https://github.com/anomalyco/blood/releases/download/v$BLOOD_VERSION/blood-$BLOOD_VERSION-macos-arm64.tar.gz" \
    -o "$download/blood.tar.gz"
  actual="$(shasum -a 256 "$download/blood.tar.gz" | awk '{ print $1 }')"
  if [[ "$actual" != "$BLOOD_SHA256" ]]; then
    echo "Blood checksum mismatch: $actual" >&2
    exit 1
  fi
  mkdir "$download/toolchain"
  tar -xzf "$download/blood.tar.gz" -C "$download/toolchain"
  mv "$download/toolchain" "$toolchain"
fi

mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
cd "$ROOT_DIR/blood/engine"
# Any Apple processor: code chosen for the build machine's own would not start on older ones.
BLOOD_CPU=apple-m1 "$toolchain/blood" build . --release --opt 3 --emit staticlib \
  -o "$OUTPUT/libengine.a" --emit-header "$OUTPUT/engine.h"
