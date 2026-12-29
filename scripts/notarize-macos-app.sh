#!/usr/bin/env bash
# Re-sign and notarize the built release app in place, before creating release assets.
set +x
set -euo pipefail
umask 077
export LC_ALL=C

fail() { printf '%s\n' "$*" >&2; exit 1; }

[[ $# == 1 && "${1##*/}" == FastShell.app ]] \
    || fail 'Usage: bash scripts/notarize-macos-app.sh path/to/FastShell.app'
[[ -d "$1" && ! -L "$1" ]] || fail 'Expected a FastShell.app directory, not a symlink'

credentials=(FASTSHELL_DEVELOPER_ID FASTSHELL_DEVELOPER_ID_P12_BASE64 FASTSHELL_DEVELOPER_ID_P12_PASSWORD
             FASTSHELL_NOTARY_KEY_P8_BASE64 FASTSHELL_NOTARY_KEY_ID FASTSHELL_NOTARY_ISSUER_ID)
for name in "${credentials[@]}"; do
    [[ -n "${!name:-}" ]] || fail "Missing $name for Developer ID signing and notarization"
done
# Keep credential values out of child environments. Apple tools receive only the inputs they need.
export -n "${credentials[@]}"
[[ "$FASTSHELL_DEVELOPER_ID" == 'Developer ID Application: '?* ]] \
    || fail 'FASTSHELL_DEVELOPER_ID must be the full Developer ID Application identity name'

app_dir=$(cd -- "$(/usr/bin/dirname "$1")" && pwd -P)
app="$app_dir/FastShell.app"
helper="$app/Contents/Helpers/mosh-client"
[[ -f "$helper" && -x "$helper" && ! -L "$helper" ]] || fail 'Missing bundled mosh-client executable'

# codesign needs the temporary keychain on the search list to use any intermediate
# certificates imported with the identity. Restore the list as it was before creating it.
keychain_list=$(/usr/bin/security list-keychains -d user)
keychains=()
keychain_line='^[[:blank:]]*"([^"]+)"[[:blank:]]*$'
while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    [[ "$line" =~ $keychain_line ]] || fail 'Could not read the existing user keychain search list'
    keychains+=("${BASH_REMATCH[1]}")
done <<< "$keychain_list"

scratch=$(/usr/bin/mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fastshell-notarize.XXXXXX")
keychain="$scratch/signing.keychain-db"
restore_search_list=0
cleanup() {
    local status=$? cleanup_failed=0
    if [[ -e "$keychain" ]]; then
        /usr/bin/security delete-keychain "$keychain" >/dev/null || cleanup_failed=1
    fi
    if (( restore_search_list )); then
        /usr/bin/security list-keychains -d user -s ${keychains[@]+"${keychains[@]}"} || cleanup_failed=1
    fi
    /bin/rm -rf -- "$scratch" || cleanup_failed=1
    if (( cleanup_failed )); then
        printf '%s\n' 'Failed to clean up temporary signing resources' >&2
        exit 1
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

p12="$scratch/developer-id.p12"
p8="$scratch/AuthKey.p8"
printf '%s' "$FASTSHELL_DEVELOPER_ID_P12_BASE64" | /usr/bin/base64 -D > "$p12"
printf '%s' "$FASTSHELL_NOTARY_KEY_P8_BASE64" | /usr/bin/base64 -D > "$p8"
unset FASTSHELL_DEVELOPER_ID_P12_BASE64 FASTSHELL_NOTARY_KEY_P8_BASE64
[[ -s "$p12" && -s "$p8" ]] || fail 'Decoded Apple signing credentials must not be empty'

keychain_password=$(/usr/bin/openssl rand -hex 32)
restore_search_list=1
/usr/bin/security create-keychain -p "$keychain_password" "$keychain"
/usr/bin/security unlock-keychain -p "$keychain_password" "$keychain"
/usr/bin/security list-keychains -d user -s "$keychain" ${keychains[@]+"${keychains[@]}"}
/usr/bin/security import "$p12" -f pkcs12 -k "$keychain" -P "$FASTSHELL_DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign
unset FASTSHELL_DEVELOPER_ID_P12_PASSWORD
/bin/rm -f -- "$p12"
/usr/bin/security set-key-partition-list -S apple-tool:,apple: -s -t private -k "$keychain_password" "$keychain" >/dev/null
unset keychain_password

identities=$(/usr/bin/security find-identity -v -p codesigning "$keychain")
identity_line='^[[:blank:]]*[0-9]+\)[[:blank:]]+([[:xdigit:]]{40})[[:blank:]]+"(.*)"$'
identity=''
while IFS= read -r line; do
    if [[ "$line" =~ $identity_line && "${BASH_REMATCH[2]}" == "$FASTSHELL_DEVELOPER_ID" ]]; then
        [[ -z "$identity" ]] || fail 'More than one imported identity matches FASTSHELL_DEVELOPER_ID'
        identity=${BASH_REMATCH[1]}
    fi
done <<< "$identities"
[[ -n "$identity" ]] || fail 'No valid imported identity matches FASTSHELL_DEVELOPER_ID'

# Sign inside out so the outer signature seals the final helper signature.
sign=(/usr/bin/codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp)
"${sign[@]}" "$helper"
fs_helper="$app/Contents/Helpers/fs"
if [[ -f "$fs_helper" ]]; then
    "${sign[@]}" "$fs_helper"
    /usr/bin/codesign --verify --strict "$fs_helper"
fi
"${sign[@]}" "$app"
/usr/bin/codesign --verify --strict "$helper"
/usr/bin/codesign --verify --strict --deep "$app"

archive="$scratch/FastShell.zip"
result="$scratch/notary-result.plist"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
# Check Apple's final status as well as notarytool's exit status.
submitted=0
/usr/bin/xcrun notarytool submit "$archive" --key "$p8" --key-id "$FASTSHELL_NOTARY_KEY_ID" \
    --issuer "$FASTSHELL_NOTARY_ISSUER_ID" --wait --timeout 20m --no-progress --output-format plist > "$result" || submitted=$?
/bin/rm -f -- "$p8"
status=$(/usr/bin/plutil -extract status raw -expect string "$result" 2>/dev/null) || status=unknown
submission_id=$(/usr/bin/plutil -extract id raw -expect string "$result" 2>/dev/null) || submission_id=unknown
printf 'Notarization submission %s: %s\n' "$submission_id" "$status"
[[ "$submitted" == 0 && "$status" == Accepted ]] || fail 'Apple notarization did not succeed'

/usr/bin/xcrun stapler staple "$app"
/usr/bin/xcrun stapler validate "$app"
/usr/bin/codesign --verify --strict --deep "$app"
/usr/sbin/spctl --assess --type execute --ignore-cache --no-cache --verbose=2 "$app"
