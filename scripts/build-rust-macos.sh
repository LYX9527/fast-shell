#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"

if [[ "$(uname -s)" != Darwin ]]; then
  printf '%s\n' 'error: The macOS static library must be built with Xcode on macOS.' >&2
  exit 1
fi
if ! command -v cargo >/dev/null; then
  printf '%s\n' 'error: Cargo not found. Install Rust with rustup and try again.' >&2
  exit 1
fi
raw_arch="${FASTSHELL_TARGET_ARCH:-${ARCHS:-$(uname -m)}}"
target_arch="${raw_arch%% *}"
case "$target_arch" in
  arm64) rust_target="aarch64-apple-darwin" ;;
  x86_64) rust_target="x86_64-apple-darwin" ;;
  *)
    printf 'error: Unsupported macOS architecture: %s (expected arm64 or x86_64).\n' "$target_arch" >&2
    exit 1
    ;;
esac

export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/build/rust}"
destination="${BUILT_PRODUCTS_DIR:-$root/build/rust-library-$target_arch}"
cargo_command=(cargo)
args=(build --manifest-path "$root/core/Cargo.toml" --locked -p fastshell-core --target "$rust_target" --no-default-features)
if [[ "${FASTSHELL_EXPERIMENTAL_SSH:-0}" == 1 ]]; then
  scratch="$(mktemp -d)"
  trap 'rm -rf "$scratch"' EXIT
  upstream="$(bash "$root/scripts/prepare-russh.sh" "$scratch")"
  # The source-only override retains the registry lock shared with local builds.
  cargo_command+=(--config "paths=[\"$upstream\"]")
  args+=(--features ssh)
  export CARGO_TARGET_DIR="$CARGO_TARGET_DIR/experimental-ssh"
fi
profile=debug
if [[ "${CONFIGURATION:-Debug}" == Release ]]; then
  args+=(--release)
  profile=release
fi
"${cargo_command[@]}" "${args[@]}"
mkdir -p "$destination"
archive="$CARGO_TARGET_DIR/$rust_target/$profile/libfastshell_core.a"
if ! cmp -s "$archive" "$destination/libfastshell_core.a"; then
  cp "$archive" "$destination/libfastshell_core.a"
fi
