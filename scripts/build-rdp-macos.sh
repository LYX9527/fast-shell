#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 || "${ARCHS:-arm64}" != arm64 ]]; then
  printf '%s\n' 'error: The embedded RDP library builds for Apple Silicon only.' >&2
  exit 1
fi
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
export CARGO_TARGET_DIR="${FASTSHELL_RDP_TARGET_DIR:-$root/build/rdp-rust}"
args=(--locked --manifest-path "$root/core/crates/rdp/Cargo.toml" --target aarch64-apple-darwin)
profile=debug
if [[ "${CONFIGURATION:-Debug}" == Release ]]; then
  args+=(--release)
  profile=release
fi
cargo +1.100.0 build "${args[@]}"
# Static linking keeps the app's Hardened Runtime library validation enabled even
# when using a local ad-hoc signature, which does not carry an Apple Team ID.
archive="$CARGO_TARGET_DIR/aarch64-apple-darwin/$profile/libfastshell_rdp.a"
destination="${BUILT_PRODUCTS_DIR:-$root/build/rdp-library}"
mkdir -p "$destination"
if ! cmp -s "$archive" "$destination/libfastshell_rdp.a"; then
  cp "$archive" "$destination/libfastshell_rdp.a"
fi
