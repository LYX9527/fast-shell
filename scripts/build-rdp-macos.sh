#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
if [[ "$(uname -s)" != Darwin ]]; then
  printf '%s\n' 'error: The embedded RDP library must be built on macOS.' >&2
  exit 1
fi
raw_arch="${FASTSHELL_TARGET_ARCH:-${ARCHS:-$(uname -m)}}"
target_arch="${raw_arch%% *}"
case "$target_arch" in
  arm64) rust_target="aarch64-apple-darwin" ;;
  x86_64) rust_target="x86_64-apple-darwin" ;;
  *)
    printf 'error: Unsupported macOS architecture for RDP library: %s\n' "$target_arch" >&2
    exit 1
    ;;
esac
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
export CARGO_TARGET_DIR="${FASTSHELL_RDP_TARGET_DIR:-$root/build/rdp-rust}"
args=(--locked --manifest-path "$root/core/crates/rdp/Cargo.toml" --target "$rust_target")
profile=debug
if [[ "${CONFIGURATION:-Debug}" == Release ]]; then
  args+=(--release)
  profile=release
fi
cargo build "${args[@]}"
# Static linking keeps the app's Hardened Runtime library validation enabled even
# when using a local ad-hoc signature, which does not carry an Apple Team ID.
archive="$CARGO_TARGET_DIR/$rust_target/$profile/libfastshell_rdp.a"
destination="${BUILT_PRODUCTS_DIR:-$root/build/rdp-library-$target_arch}"
mkdir -p "$destination"
if ! cmp -s "$archive" "$destination/libfastshell_rdp.a"; then
  cp "$archive" "$destination/libfastshell_rdp.a"
fi
