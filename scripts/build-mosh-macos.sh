#!/bin/bash
set -euo pipefail
export LC_ALL=C

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cache="$root/build/mosh-macos"
notice="$root/MOSH-NOTICES.txt"
mosh_archive=mosh-1.4.0.tar.gz
mosh_url=https://github.com/mobile-shell/mosh/releases/download/mosh-1.4.0/$mosh_archive
mosh_sha=872e4b134e5df29c8933dff12350785054d2fd2839b5ae6b5587b14db1465ddd
protobuf_archive=protobuf-v21.12.tar.gz
protobuf_url=https://codeload.github.com/protocolbuffers/protobuf/tar.gz/refs/tags/v21.12
protobuf_sha=22fdaf641b31655d4b2297f9981fa5203b2866f8332d3c6333f6b0107bb320de

fail() { printf 'error: Mosh: %s\n' "$*" >&2; exit 1; }
sha256() { local sum; sum=$(/usr/bin/shasum -a 256 < "$1") || return; printf '%s\n' "${sum%% *}"; }

verify_macho() {
    local binary="$1"
    local expected_arch="${2:-}"
    [[ -f "$binary" && ! -L "$binary" && -x "$binary" ]] || fail "missing executable: $binary"
    local actual_arch
    actual_arch="$(/usr/bin/xcrun lipo -archs "$binary")"
    if [[ -n "$expected_arch" ]]; then
        [[ "$actual_arch" == "$expected_arch" ]] || fail "expected $expected_arch only (got $actual_arch): $binary"
    else
        [[ "$actual_arch" == arm64 || "$actual_arch" == x86_64 ]] || fail "expected single-arch arm64 or x86_64: $binary"
    fi
    /usr/bin/xcrun otool -hv "$binary" | /usr/bin/awk '
        $1 == "MH_MAGIC_64" && $5 == "EXECUTE" { found++ }
        END { exit (found != 1) }
    ' || fail "expected Mach-O executable: $binary"
    /usr/bin/xcrun vtool -show-build "$binary" | /usr/bin/awk '
        $1 == "platform" { platforms++; macos = ($2 == "MACOS") }
        $1 == "minos" { minimums++; valid = ($2 ~ /^14\.0(\.0)?$/) }
        END { exit !(platforms == 1 && minimums == 1 && macos && valid) }
    ' || fail "expected macOS 14.0 deployment target: $binary"
    /usr/bin/xcrun otool -l "$binary" | /usr/bin/awk '
        $1 == "cmd" {
            if (pending) invalid = 1
            pending = ($2 ~ /^LC_(LOAD(_WEAK|_UPWARD)?_DYLIB|REEXPORT_DYLIB|LAZY_LOAD_DYLIB)$/)
            if ($2 ~ /^LC_(RPATH|DYLD_ENVIRONMENT)$/) invalid = 1
        }
        pending && $1 == "name" {
            if ($2 !~ /^\/usr\/lib\/(libSystem\.B|libc\+\+\.1|libncurses\.5\.4|libz\.1|libutil)\.dylib$/ || $3 != "(offset" || NF != 4)
                invalid = 1
            pending = 0
        }
        END { exit (invalid || pending) }
    ' || fail "unexpected dynamic dependency or dyld search configuration: $binary"
}

if [[ ${1:-} == --verify-client && ( $# == 2 || $# == 3 ) ]]; then
    verify_macho "$2" "${3:-}"
    exit 0
fi
if [[ $# != 0 && ! ( ${1:-} == --install && $# == 3 ) && ! ( ${1:-} == --source-archive && $# == 2 ) ]]; then
    printf 'Usage: %s [--install CLIENT_PATH LICENSE_DIRECTORY | --verify-client CLIENT_PATH [ARCH] | --source-archive OUTPUT.tar.gz]\n' "$0" >&2
    exit 2
fi
[[ $(/usr/bin/uname -s) == Darwin ]] || fail 'build on macOS'
host_arch="$(/usr/bin/uname -m)"
raw_target_arch="${FASTSHELL_TARGET_ARCH:-${ARCHS:-$host_arch}}"
target_arch="${raw_target_arch%% *}"
[[ "$target_arch" == arm64 || "$target_arch" == x86_64 ]] || fail "unsupported target arch: $target_arch"

/bin/mkdir -p "$cache/archives" "$cache/products"
stage=$(/usr/bin/mktemp -d "$cache/work.XXXXXX")
trap '/bin/rm -rf "$stage"' EXIT

get_archive() {
    local dest="$cache/archives/$1" url="$2" expected="$3" incoming="$stage/$1"
    if [[ -f "$dest" && ! -L "$dest" && $(sha256 "$dest") == "$expected" ]]; then
        return
    fi
    [[ ${FASTSHELL_MOSH_OFFLINE:-0} != 1 ]] || fail "missing/invalid verified archive in offline mode: $dest"
    printf 'Fetching pinned upstream archive: %s\n' "$1" >&2
    /usr/bin/curl -q --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
        --connect-timeout 30 --max-time 300 --retry 2 --retry-max-time 600 --output "$incoming" "$url"
    [[ $(sha256 "$incoming") == "$expected" ]] || fail "SHA-256 mismatch for $1"
    /bin/mv -f "$incoming" "$dest"
}

if [[ ${1:-} == --source-archive ]]; then
    get_archive "$mosh_archive" "$mosh_url" "$mosh_sha"
    get_archive "$protobuf_archive" "$protobuf_url" "$protobuf_sha"
    source_dir="$stage/mosh-client-corresponding-source"
    /bin/mkdir -p "$source_dir/scripts" "$source_dir/build/mosh-macos/archives"
    /bin/cp "$root/scripts/build-mosh-macos.sh" "$source_dir/scripts/"
    /bin/cp "$notice" "$source_dir/"
    /bin/cp "$cache/archives/$mosh_archive" "$cache/archives/$protobuf_archive" "$source_dir/build/mosh-macos/archives/"
    COPYFILE_DISABLE=1 /usr/bin/tar -czf "$2" -C "$stage" mosh-client-corresponding-source
    exit 0
fi

# Reuse only products built from this recipe with the selected toolchain, SDK, and target architecture.
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
key=$({
    printf 'arch=%s\n' "$target_arch"
    sha256 "$root/scripts/build-mosh-macos.sh"
    sha256 "$notice"
    /usr/bin/xcrun --sdk macosx --show-sdk-build-version
    /usr/bin/xcrun --sdk macosx clang++ --version
} | /usr/bin/shasum -a 256)
key=${key%% *}
product="$cache/products/$key"

if [[ ! -f "$product/SHA256SUMS" ]] || ! (cd "$product" && /usr/bin/shasum -a 256 -c --status SHA256SUMS); then
    get_archive "$mosh_archive" "$mosh_url" "$mosh_sha"
    get_archive "$protobuf_archive" "$protobuf_url" "$protobuf_sha"

    cmake=$(command -v cmake || true)
    if [[ -z "$cmake" ]]; then
        for candidate in /opt/homebrew/bin/cmake /Applications/CMake.app/Contents/bin/cmake; do
            if [[ -x "$candidate" ]]; then cmake="$candidate"; break; fi
        done
    fi
    [[ "$cmake" == /* && -x "$cmake" ]] || fail 'CMake 3.20+ is needed at build time only'
    jobs=$(/usr/sbin/sysctl -n hw.logicalcpu)
    if (( jobs > 8 )); then jobs=8; fi

    # Each verified archive gets its own extraction directory outside the app and source tree.
    /bin/mkdir "$stage/protobuf-source" "$stage/mosh-source" "$stage/$key"
    /usr/bin/tar --no-same-owner -xf "$cache/archives/$protobuf_archive" -C "$stage/protobuf-source"
    /usr/bin/tar --no-same-owner -xf "$cache/archives/$mosh_archive" -C "$stage/mosh-source"
    mosh="$stage/mosh-source/mosh-1.4.0"
    protobuf="$stage/protobuf"

    protobuf_archs="$target_arch"
    configure_cross_flags=()
    if [[ "$target_arch" != "$host_arch" ]]; then
        # Build universal protoc + libprotobuf.a so protoc executes natively on host_arch without Rosetta
        # while libprotobuf.a links cleanly into target_arch mosh-client.
        protobuf_archs="$host_arch;$target_arch"
        case "$host_arch" in
            arm64) build_triple="aarch64-apple-darwin" ;;
            *) build_triple="x86_64-apple-darwin" ;;
        esac
        case "$target_arch" in
            arm64) host_triple="aarch64-apple-darwin" ;;
            *) host_triple="x86_64-apple-darwin" ;;
        esac
        configure_cross_flags=("--build=$build_triple" "--host=$host_triple")
    fi

    build() (
        # Ignore Xcode and workstation include/link flags; no Homebrew headers or libraries.
        unset CC CXX CFLAGS CXXFLAGS CPPFLAGS LDFLAGS LIBS MAKEFLAGS MFLAGS CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH
        unset CMAKE_PREFIX_PATH CMAKE_TOOLCHAIN_FILE PKG_CONFIG_PATH PKG_CONFIG_LIBDIR CONFIG_SITE
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin SDKROOT="$sdk" MACOSX_DEPLOYMENT_TARGET=14.0
        export SOURCE_DATE_EPOCH=1667174400 ZERO_AR_DATE=1
        "$cmake" -S "$stage/protobuf-source/protobuf-21.12" -B "$stage/protobuf-build" -G 'Unix Makefiles' \
            -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_OSX_ARCHITECTURES="$protobuf_archs" \
            -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_OSX_SYSROOT="$sdk" \
            -DCMAKE_C_COMPILER=/usr/bin/clang -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
            -DCMAKE_CXX_FLAGS="-ffile-prefix-map=\"$stage\"=/usr/src/mosh" \
            -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_INSTALL_PREFIX="$protobuf" \
            -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_SHARED_LIBS=OFF -Dprotobuf_WITH_ZLIB=OFF &&
        "$cmake" --build "$stage/protobuf-build" --parallel "$jobs" &&
        "$cmake" --install "$stage/protobuf-build" || return 1

        cd "$mosh" || return 1
        # Supply the pkg-config results explicitly: static Protobuf and SDK ncurses. Apple ld
        # does not implement the GNU -Bstatic flags that Mosh's --enable-static-* options use.
        CC=/usr/bin/clang CXX=/usr/bin/clang++ CONFIG_SITE=/dev/null \
            CFLAGS="-O2 -arch $target_arch" CXXFLAGS="-O2 -std=c++14 -arch $target_arch" LDFLAGS="-arch $target_arch" \
            ac_cv_path_PROTOC=../../protobuf/bin/protoc PKG_CONFIG=/usr/bin/false \
            TINFO_CFLAGS=-D_DARWIN_C_SOURCE TINFO_LIBS=-lncurses \
            protobuf_CFLAGS=-I../../protobuf/include protobuf_LIBS=../../protobuf/lib/libprotobuf.a \
            /bin/sh ./configure ${configure_cross_flags[@]+"${configure_cross_flags[@]}"} \
                --enable-client --enable-server --disable-examples --disable-completion \
                --disable-ufw --without-utempter --with-crypto-library=apple-common-crypto &&
        /usr/bin/make -j "$jobs" PROTOC=../../../../protobuf/bin/protoc \
            protobuf_CFLAGS=-I../../../../protobuf/include protobuf_LIBS=../../../../protobuf/lib/libprotobuf.a
    )
    printf 'Building Mosh 1.4.0 and static Protobuf for macOS 14 %s…\n' "$target_arch" >&2
    if ! build >"$stage/build.log" 2>&1; then
        /usr/bin/tail -n 80 "$stage/build.log" >&2
        fail 'upstream build failed'
    fi
    /usr/bin/install -m 0755 "$mosh/src/frontend/mosh-client" "$mosh/src/frontend/mosh-server" "$stage/$key/"
    /usr/bin/install -m 0644 "$mosh/COPYING" "$stage/$key/Mosh.txt"
    /usr/bin/install -m 0644 "$stage/protobuf-source/protobuf-21.12/LICENSE" "$stage/$key/Protobuf.txt"
    /usr/bin/install -m 0644 "$notice" "$stage/$key/THIRD-PARTY-NOTICES.txt"
    for binary in mosh-client mosh-server; do
        verify_macho "$stage/$key/$binary" "$target_arch"
        if [[ "$target_arch" == "$host_arch" ]]; then
            version=$("$stage/$key/$binary" --version)
            [[ "$version" == "$binary (mosh 1.4.0) [build "* ]] || fail "unexpected $binary version: $version"
        else
            /usr/bin/grep -a -q "mosh 1.4.0" "$stage/$key/$binary" || fail "missing mosh 1.4.0 version marker in $binary"
        fi
    done
    (cd "$stage/$key" && /usr/bin/shasum -a 256 mosh-client mosh-server Mosh.txt Protobuf.txt THIRD-PARTY-NOTICES.txt > SHA256SUMS)
    # Publish the validated cache atomically; concurrent builds may produce the same entry.
    if [[ -e "$product" ]]; then
        if ! (cd "$product" && /usr/bin/shasum -a 256 -c --status SHA256SUMS); then
            fail "invalid cached product; remove $product and rebuild"
        fi
    else
        /bin/mv -n "$stage/$key" "$cache/products/"
    fi
fi
verify_macho "$product/mosh-client" "$target_arch"

if [[ $# == 0 ]]; then
    printf 'Client: %s/mosh-client\nLoopback reference server: %s/mosh-server\n' "$product" "$product"
    exit 0
fi

# Sign a staging copy with the app's identity before installing it. Only the independent
# client is copied to the app; the test server, sources and SDK artifacts stay in build/.
/usr/bin/install -m 0755 "$product/mosh-client" "$stage/mosh-client"
sign_options=()
if [[ ${ENABLE_HARDENED_RUNTIME:-NO} == YES ]]; then sign_options+=(--options runtime); fi
identity=${EXPANDED_CODE_SIGN_IDENTITY:--}
if [[ "$identity" == '-' ]]; then sign_options+=(--timestamp=none); fi
/usr/bin/codesign --force --sign "$identity" ${sign_options[@]+"${sign_options[@]}"} "$stage/mosh-client"
/usr/bin/codesign --verify --strict "$stage/mosh-client"
/bin/mkdir -p "$(dirname "$2")" "$3"
/usr/bin/install -m 0755 "$stage/mosh-client" "$2"
/usr/bin/install -m 0644 "$product/Mosh.txt" "$product/Protobuf.txt" "$product/THIRD-PARTY-NOTICES.txt" "$3/"
