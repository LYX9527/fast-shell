#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/go/bin:$PATH"

if ! command -v go >/dev/null 2>&1; then
    printf '%s\n' 'error: Go toolchain not found. Install Go to build FastShell Windows native plugins.' >&2
    exit 1
fi

mode="${1:---build-dir}"
arch="${FASTSHELL_WINDOWS_GOARCH:-amd64}"
cache_dir="${FASTSHELL_PLUGIN_BUILD_DIR:-$root/build/plugins-windows-$arch}"
mkdir -p "$cache_dir"

read_app_version() {
    local ver=""
    ver="$(grep -m1 'MARKETING_VERSION = ' "$root/app/FastShell.xcodeproj/project.pbxproj" 2>/dev/null | sed -E 's/.*MARKETING_VERSION = ([0-9.]+);.*/\1/' || true)"
    printf '%s' "${ver:-1.0.0}"
}

sha256_file() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        sha256sum "$1" | awk '{print $1}'
    fi
}

file_size_bytes() {
    if stat -f '%z' "$1" >/dev/null 2>&1; then
        stat -f '%z' "$1"
    else
        stat -c '%s' "$1"
    fi
}

build_windows_plugin_bundle() {
    local id="$1"
    local cmd_pkg="$2"
    local bin_name="$3"
    local proto="$4"
    local version="$5"
    local out_root="$6"

    local stage="$cache_dir/stage-$id.$$"
    rm -rf "$stage"
    mkdir -p "$stage/$id.fsplugin/bin"

    local bin_path="$stage/$id.fsplugin/bin/$bin_name.exe"
    (
        cd "$root/plugins"
        CGO_ENABLED=0 GOOS=windows GOARCH="$arch" \
            go build -trimpath -ldflags="-s -w" -o "$bin_path" "$cmd_pkg"
    )

    local size
    size="$(file_size_bytes "$bin_path")"
    local sha
    sha="$(sha256_file "$bin_path")"

    cat > "$stage/$id.fsplugin/manifest.json" <<EOF
{
  "version": 1,
  "id": "$id",
  "pluginVersion": "$version",
  "protocol": $proto,
  "platform": "windows-$arch",
  "executable": "bin/$bin_name.exe",
  "size": $size,
  "sha256": "$sha"
}
EOF

    mkdir -p "$out_root"
    rm -rf "$out_root/$id.fsplugin"
    mv "$stage/$id.fsplugin" "$out_root/$id.fsplugin"
    rm -rf "$stage"
}

resolve_windows_rust_target() {
    case "$arch" in
        amd64) printf 'x86_64-pc-windows-msvc' ;;
        arm64) printf 'aarch64-pc-windows-msvc' ;;
        *)
            printf 'error: unsupported Windows plugin arch: %s\n' "$arch" >&2
            exit 1
            ;;
    esac
}

# duckdb.fsplugin bundles the DuckDB C++ engine, so it needs a native Windows MSVC toolchain
# (Git Bash / MSYS on Windows, or FASTSHELL_BUILD_DUCKDB_WINDOWS=1 with a working cross toolchain).
# Elsewhere it is skipped with a notice (use scripts/build-windows.ps1 on Windows for release assets).
can_build_duckdb_windows() {
    if [[ "${FASTSHELL_BUILD_DUCKDB_WINDOWS:-}" == "1" ]]; then
        return 0
    fi
    if [[ "${FASTSHELL_BUILD_DUCKDB_WINDOWS:-}" == "0" ]]; then
        return 1
    fi
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) return 0 ;;
        *) return 1 ;;
    esac
}

build_windows_duckdb_plugin_bundle() {
    local version="$1"
    local out_root="$2"
    local id="duckdb"
    local bin_name="fastshell-plugin-duckdb"
    if ! can_build_duckdb_windows; then
        printf 'note: skipping duckdb.fsplugin (needs a native Windows MSVC toolchain; set FASTSHELL_BUILD_DUCKDB_WINDOWS=1 to force)\n' >&2
        return 0
    fi
    # Prefer the rustup toolchain (rust-version 1.100) over an older Homebrew cargo on PATH.
    export PATH="$HOME/.cargo/bin:$PATH"
    if ! command -v cargo >/dev/null 2>&1; then
        printf '%s\n' 'error: Cargo not found. Install Rust with rustup to build duckdb.fsplugin.' >&2
        exit 1
    fi
    local rust_target
    rust_target="$(resolve_windows_rust_target)"
    local target_dir="${FASTSHELL_DUCKDB_PLUGIN_TARGET_DIR:-$root/build/rust-duckdb-plugin-windows}"
    CARGO_TARGET_DIR="$target_dir" cargo build --release --locked \
        --manifest-path "$root/core/crates/filesql/Cargo.toml" \
        --bin "$bin_name" --target "$rust_target"

    local stage="$cache_dir/stage-$id.$$"
    rm -rf "$stage"
    mkdir -p "$stage/$id.fsplugin/bin"
    local bin_path="$stage/$id.fsplugin/bin/$bin_name.exe"
    cp "$target_dir/$rust_target/release/$bin_name.exe" "$bin_path"

    local size
    size="$(file_size_bytes "$bin_path")"
    local sha
    sha="$(sha256_file "$bin_path")"
    printf '{\n  "version": 1,\n  "id": "%s",\n  "pluginVersion": "%s",\n  "protocol": 1,\n  "platform": "windows-%s",\n  "executable": "bin/%s.exe",\n  "size": %s,\n  "sha256": "%s"\n}\n' \
        "$id" "$version" "$arch" "$bin_name" "$size" "$sha" > "$stage/$id.fsplugin/manifest.json"

    mkdir -p "$out_root"
    rm -rf "$out_root/$id.fsplugin"
    mv "$stage/$id.fsplugin" "$out_root/$id.fsplugin"
    rm -rf "$stage"
}

app_version="${FASTSHELL_PLUGIN_VERSION:-$(read_app_version)}"

case "$mode" in
    --build-dir)
        dest="${2:-$cache_dir/bundles}"
        build_windows_plugin_bundle "sql" "./cmd/fastshell-plugin-sql" "fastshell-plugin-sql" 4 "$app_version" "$dest"
        build_windows_plugin_bundle "kafka" "./cmd/fastshell-plugin-kafka" "fastshell-plugin-kafka" 1 "$app_version" "$dest"
        build_windows_plugin_bundle "mongo" "./cmd/fastshell-plugin-mongo" "fastshell-plugin-mongo" 1 "$app_version" "$dest"
        build_windows_duckdb_plugin_bundle "$app_version" "$dest"
        printf 'Built Windows (%s) plugins in %s\n' "$arch" "$dest"
        ;;

    --package-release)
        dist_dir="${2:?Usage: build-plugins-windows.sh --package-release <dist-dir> [version]}"
        rel_version="${3:-$app_version}"
        bundle_dir="$cache_dir/release-$rel_version"
        rm -rf "$bundle_dir"
        mkdir -p "$bundle_dir" "$dist_dir"
        build_windows_plugin_bundle "sql" "./cmd/fastshell-plugin-sql" "fastshell-plugin-sql" 4 "$rel_version" "$bundle_dir"
        build_windows_plugin_bundle "kafka" "./cmd/fastshell-plugin-kafka" "fastshell-plugin-kafka" 1 "$rel_version" "$bundle_dir"
        build_windows_plugin_bundle "mongo" "./cmd/fastshell-plugin-mongo" "fastshell-plugin-mongo" 1 "$rel_version" "$bundle_dir"
        build_windows_duckdb_plugin_bundle "$rel_version" "$bundle_dir"

        for id in sql kafka mongo duckdb; do
            if [[ ! -d "$bundle_dir/$id.fsplugin" ]]; then
                continue
            fi
            archive="$dist_dir/FastShell-Plugin-$id-$rel_version-windows-$arch.tar.gz"
            COPYFILE_DISABLE=1 tar -czf "$archive" -C "$bundle_dir" "$id.fsplugin"
            printf 'Packaged %s\n' "$archive"
        done
        ;;

    *)
        printf '%s\n' 'Usage: build-plugins-windows.sh [--build-dir <dir> | --package-release <dist-dir> [version]]' >&2
        exit 2
        ;;
esac
