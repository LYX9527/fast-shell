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
core_args=(build --manifest-path "$root/core/Cargo.toml" --locked -p fastshell-core --target "$rust_target" --no-default-features)
mcp_bin_args=(build --manifest-path "$root/core/Cargo.toml" --locked -p fastshell-mcp --bin fs --target "$rust_target")
if [[ "${FASTSHELL_EXPERIMENTAL_SSH:-1}" == 1 ]]; then
  scratch="$(mktemp -d)"
  trap 'rm -rf "$scratch"' EXIT
  upstream="$(bash "$root/scripts/prepare-russh.sh" "$scratch")"
  # The source-only override retains the registry lock shared with local builds.
  cargo_command+=(--config "paths=[\"$upstream\"]")
  core_args+=(--features ssh)
  export CARGO_TARGET_DIR="$CARGO_TARGET_DIR/experimental-ssh"
fi
profile=debug
if [[ "${CONFIGURATION:-Debug}" == Release ]]; then
  core_args+=(--release)
  mcp_bin_args+=(--release)
  profile=release
fi
"${cargo_command[@]}" "${core_args[@]}"
"${cargo_command[@]}" "${mcp_bin_args[@]}"
mkdir -p "$destination"
archive="$CARGO_TARGET_DIR/$rust_target/$profile/libfastshell_core.a"
if ! cmp -s "$archive" "$destination/libfastshell_core.a"; then
  cp "$archive" "$destination/libfastshell_core.a"
fi
fs_bin="$CARGO_TARGET_DIR/$rust_target/$profile/fs"
if ! cmp -s "$fs_bin" "$destination/fs"; then
  install -m 0755 "$fs_bin" "$destination/fs"
fi
if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${CONTENTS_FOLDER_PATH:-}" ]]; then
  helpers_dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
  mkdir -p "$helpers_dir"
  fs_dest="$helpers_dir/fs"
  install -m 0755 "$fs_bin" "$fs_dest"
  if [[ "$profile" == release ]]; then
    # Drop local symbols from the shipped CLI (the staticlib keeps its archive index for Xcode ld).
    /usr/bin/strip -x "$fs_dest"
  fi
  sign_options=()
  if [[ "${ENABLE_HARDENED_RUNTIME:-NO}" == YES ]]; then
    sign_options+=(--options runtime)
  fi
  identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
  if [[ "$identity" == '-' ]]; then
    sign_options+=(--timestamp=none)
  fi
  /usr/bin/codesign --force --sign "$identity" ${sign_options[@]+"${sign_options[@]}"} "$fs_dest"
fi
