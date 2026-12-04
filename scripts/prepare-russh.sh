#!/usr/bin/env bash
# Prepare the checksum-pinned russh source override in a new caller-owned scratch directory.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="${1:?supply a fresh scratch directory}"
version=0.65.4
checksum=569d8c45e20c123af2fc5ecb4803fde0a98572449ba4c24ed97741d7b02fedf7
unpacked="$scratch/unpacked"
mkdir "$unpacked"
archive="$scratch/russh.crate"
for cached in "${CARGO_HOME:-$HOME/.cargo}"/registry/cache/*/russh-"$version".crate; do
  if [[ -f "$cached" ]]; then cp "$cached" "$archive"; break; fi
done
if [[ ! -f "$archive" ]]; then
  if [[ "${CARGO_NET_OFFLINE:-false}" == true ]]; then
    printf 'error: russh %s is not in the Cargo cache (CARGO_NET_OFFLINE=true).\n' "$version" >&2
    exit 1
  fi
  curl --fail --silent --show-error --location --proto '=https' \
    "https://static.crates.io/crates/russh/russh-$version.crate" -o "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c - >/dev/null
upstream="$unpacked/russh-$version"
tar -xzf "$archive" -C "$unpacked"
patch --batch --forward --fuzz=0 -d "$upstream" -p1 -i "$root/core/patches/russh-rekey.patch" >&2
printf '%s\n' "$upstream"
