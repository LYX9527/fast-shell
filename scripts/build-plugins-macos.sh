#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/go/bin:$PATH"

if [[ "$(uname -s)" != Darwin ]]; then
    printf '%s\n' 'error: FastShell macOS native plugins must be built & signed on macOS.' >&2
    exit 1
fi

if ! command -v go >/dev/null 2>&1; then
    printf '%s\n' 'error: Go toolchain not found. Install Go to build FastShell native plugins.' >&2
    exit 1
fi

mode="${1:---xcode}"
cache_dir="${FASTSHELL_PLUGIN_BUILD_DIR:-$root/build/plugins}"
mkdir -p "$cache_dir"

read_app_version() {
    local plist="$root/app/FastShell/Info.plist"
    local ver=""
    if [[ -f "$plist" ]]; then
        ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null || true)"
    fi
    if [[ -z "$ver" || "$ver" == *'$('* ]]; then
        ver="$(grep -m1 'MARKETING_VERSION = ' "$root/app/FastShell.xcodeproj/project.pbxproj" | sed -E 's/.*MARKETING_VERSION = ([0-9.]+);.*/\1/' || true)"
    fi
    printf '%s' "${ver:-1.0.0}"
}

resolve_goarch() {
    case "$1" in
        arm64) printf 'arm64' ;;
        x86_64|amd64) printf 'amd64' ;;
        *)
            printf 'error: unsupported macOS plugin arch: %s\n' "$1" >&2
            exit 1
            ;;
    esac
}

resolve_asset_arch() {
    case "$1" in
        arm64) printf 'arm64' ;;
        x86_64|amd64) printf 'x86_64' ;;
        *)
            printf 'error: unsupported macOS plugin arch: %s\n' "$1" >&2
            exit 1
            ;;
    esac
}

build_plugin_bundle() {
    local id="$1"
    local cmd_pkg="$2"
    local bin_name="$3"
    local proto="$4"
    local version="$5"
    local out_root="$6"
    local mac_arch="${7:-arm64}"
    local goarch
    goarch="$(resolve_goarch "$mac_arch")"

    local stage="$cache_dir/stage-$id-$mac_arch.$$"
    rm -rf "$stage"
    mkdir -p "$stage/$id.fsplugin/bin"

    local bin_path="$stage/$id.fsplugin/bin/$bin_name"
    (
        cd "$root/plugins"
        CGO_ENABLED=0 GOOS=darwin GOARCH="$goarch" \
            go build -trimpath -ldflags="-s -w" -o "$bin_path" "$cmd_pkg"
    )
    chmod 0755 "$bin_path"
    codesign --force --sign - "$bin_path"

    local size
    size="$(stat -f '%z' "$bin_path")"
    local sha
    sha="$(shasum -a 256 "$bin_path" | awk '{print $1}')"

    cat > "$stage/$id.fsplugin/manifest.json" <<EOF
{
  "version": 1,
  "id": "$id",
  "pluginVersion": "$version",
  "protocol": $proto,
  "executable": "bin/$bin_name",
  "size": $size,
  "sha256": "$sha"
}
EOF
    chmod 0644 "$stage/$id.fsplugin/manifest.json"

    mkdir -p "$out_root"
    rm -rf "$out_root/$id.fsplugin"
    mv "$stage/$id.fsplugin" "$out_root/$id.fsplugin"
    rm -rf "$stage"
}

resolve_rust_target() {
    case "$1" in
        arm64) printf 'aarch64-apple-darwin' ;;
        x86_64|amd64) printf 'x86_64-apple-darwin' ;;
        *)
            printf 'error: unsupported macOS plugin arch: %s\n' "$1" >&2
            exit 1
            ;;
    esac
}

# duckdb.fsplugin: out-of-process DuckDB federated SQL engine (Rust + bundled DuckDB C++), built from
# core/crates/filesql (own workspace/lockfile) with thin LTO + stripped symbols, then `strip -x` + ad-hoc codesign.
build_duckdb_plugin_bundle() {
    local version="$1"
    local out_root="$2"
    local mac_arch="${3:-arm64}"
    # Prefer the rustup toolchain (rust-version 1.100) over an older Homebrew cargo on PATH.
    export PATH="$HOME/.cargo/bin:$PATH"
    if ! command -v cargo >/dev/null 2>&1; then
        printf '%s\n' 'error: Cargo not found. Install Rust with rustup to build the DuckDB plugin (duckdb.fsplugin).' >&2
        exit 1
    fi
    local id="duckdb"
    local bin_name="fastshell-plugin-duckdb"
    local proto=1
    local rust_target
    rust_target="$(resolve_rust_target "$mac_arch")"

    local target_dir="${FASTSHELL_DUCKDB_PLUGIN_TARGET_DIR:-$root/build/rust-duckdb-plugin}"
    local sdk_root
    sdk_root="$(xcrun --sdk macosx --show-sdk-path)"
    (
        cd "$root"
        export SDKROOT="$sdk_root"
        export MACOSX_DEPLOYMENT_TARGET="${FASTSHELL_PLUGIN_MACOSX_DEPLOYMENT_TARGET:-14.0}"
        export CARGO_TARGET_DIR="$target_dir"
        cargo build --release --locked \
            --manifest-path "$root/core/crates/filesql/Cargo.toml" \
            --bin "$bin_name" --target "$rust_target"
    )
    local built="$target_dir/$rust_target/release/$bin_name"
    if [[ ! -f "$built" ]]; then
        printf 'error: DuckDB plugin binary was not produced at %s\n' "$built" >&2
        exit 1
    fi

    local stage="$cache_dir/stage-$id-$mac_arch.$$"
    rm -rf "$stage"
    mkdir -p "$stage/$id.fsplugin/bin"
    local bin_path="$stage/$id.fsplugin/bin/$bin_name"
    install -m 0755 "$built" "$bin_path"
    /usr/bin/strip -x "$bin_path"
    codesign --force --sign - "$bin_path"

    local size
    size="$(stat -f '%z' "$bin_path")"
    local sha
    sha="$(shasum -a 256 "$bin_path" | awk '{print $1}')"

    printf '{\n  "version": 1,\n  "id": "%s",\n  "pluginVersion": "%s",\n  "protocol": %s,\n  "executable": "bin/%s",\n  "size": %s,\n  "sha256": "%s"\n}\n' \
        "$id" "$version" "$proto" "$bin_name" "$size" "$sha" > "$stage/$id.fsplugin/manifest.json"
    chmod 0644 "$stage/$id.fsplugin/manifest.json"

    mkdir -p "$out_root"
    rm -rf "$out_root/$id.fsplugin"
    mv "$stage/$id.fsplugin" "$out_root/$id.fsplugin"
    rm -rf "$stage"
}

build_all_plugin_bundles() {
    local version="$1"
    local out_root="$2"
    local mac_arch="$3"
    build_plugin_bundle "sql" "./cmd/fastshell-plugin-sql" "fastshell-plugin-sql" 4 "$version" "$out_root" "$mac_arch"
    build_plugin_bundle "kafka" "./cmd/fastshell-plugin-kafka" "fastshell-plugin-kafka" 1 "$version" "$out_root" "$mac_arch"
    build_plugin_bundle "mongo" "./cmd/fastshell-plugin-mongo" "fastshell-plugin-mongo" 1 "$version" "$out_root" "$mac_arch"
    build_duckdb_plugin_bundle "$version" "$out_root" "$mac_arch"
}

app_version="${FASTSHELL_PLUGIN_VERSION:-$(read_app_version)}"
raw_xcode_arch="${FASTSHELL_TARGET_ARCH:-${ARCHS:-$(uname -m)}}"
xcode_arch="${raw_xcode_arch%% *}"

case "$mode" in
    --xcode)
        dest="${2:-${TARGET_BUILD_DIR:-$cache_dir}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:-Resources}/Plugins}"
        stamp="${3:-${DERIVED_FILE_DIR:-$cache_dir}/fastshell-plugins.stamp}"
        config="${CONFIGURATION:-Debug}"
        # In Debug builds (or when FASTSHELL_EMBED_PLUGINS=1), bundle all 4 native plugins (sql / kafka / mongo /
        # duckdb) into Contents/Resources/Plugins for offline local development. Release app bundles stay
        # ultra-light (~25 MB DMG) and install plugins on demand (online download or offline .tar.gz import).
        if [[ "$config" == "Debug" || "${FASTSHELL_EMBED_PLUGINS:-0}" == "1" ]]; then
            mkdir -p "$dest"
            build_all_plugin_bundles "$app_version" "$dest" "$xcode_arch"
        else
            rm -rf "$dest"
        fi
        if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${PLUGINS_FOLDER_PATH:-}" ]]; then
            rm -rf "$TARGET_BUILD_DIR/$PLUGINS_FOLDER_PATH"
        fi
        mkdir -p "$(dirname "$stamp")"
        touch "$stamp"
        ;;

    --build-dir)
        dest="${2:?Usage: build-plugins-macos.sh --build-dir <output-dir> [arch]}"
        target_arch="${3:-$xcode_arch}"
        build_all_plugin_bundles "$app_version" "$dest" "$target_arch"
        ;;

    --package-release)
        dist_dir="${2:?Usage: build-plugins-macos.sh --package-release <dist-dir> [version] [arm64|x86_64|all]}"
        rel_version="${3:-$app_version}"
        req_arch="${4:-arm64}"
        if [[ "$req_arch" == "all" ]]; then
            arch_list=(arm64 x86_64)
        else
            arch_list=("$(resolve_asset_arch "$req_arch")")
        fi
        mkdir -p "$dist_dir"
        for a in "${arch_list[@]}"; do
            bundle_dir="$cache_dir/release-$rel_version-$a"
            rm -rf "$bundle_dir"
            mkdir -p "$bundle_dir"
            build_all_plugin_bundles "$rel_version" "$bundle_dir" "$a"
            for id in sql kafka mongo duckdb; do
                archive="$dist_dir/FastShell-Plugin-$id-$rel_version-macos-$a.tar.gz"
                COPYFILE_DISABLE=1 tar -czf "$archive" -C "$bundle_dir" "$id.fsplugin"
                printf 'Packaged %s\n' "$archive"
            done
        done
        ;;

    *)
        printf '%s\n' 'Usage: build-plugins-macos.sh [--xcode <PlugIns-dir> | --build-dir <dir> [arch] | --package-release <dist-dir> [version] [arm64|x86_64|all]]' >&2
        exit 2
        ;;
esac
