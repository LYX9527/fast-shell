# FastShell update signing

FastShell checks GitHub’s latest stable release. In-app updates require an embedded update public key, a signed manifest, and a matching DMG. In **Settings → Software Update**, download the update and then explicitly choose **Install and Quit**. FastShell replaces the app in place; reopen it to use the new version. Automatic checks only notify.

In-app installation requires FastShell to be running from a writable `/Applications` or `~/Applications` directory. FastShell mounts the verified DMG read-only, checks the bundle identifier, version, build, pinned key, macOS code seal, OS and architecture compatibility, and Gatekeeper execution assessment, then stages the app on the same volume before replacing the old bundle atomically. An existing Developer ID installation also requires the same signing team and designated requirement. If the install location or Gatekeeper assessment prevents in-app installation, the original app stays in place and FastShell can save the verified DMG. After a successful install, the previous bundle is moved to Trash when possible. FastShell retains quarantine and does not bypass Gatekeeper. A release without an Ed25519 manifest signature or an installed build without an update key only links to GitHub.

**Ed25519 update trust and Apple execution authorization are independent.** FastShell uses the pinned Ed25519 key to authenticate the manifest and the DMG it names. macOS uses Developer ID signing and notarization to assess `FastShell.app` for execution. A matching Ed25519 signature does not make an ad-hoc app pass macOS execution assessment, and an Apple-notarized app is not a trusted in-app update without the matching Ed25519 signature.

## Optional manual Ed25519 update signing

Run from the repository root on macOS with the Swift toolchain. Generate the key once in a secure directory outside the checkout:

```sh
xcrun swift scripts/update-signing.swift generate-keypair /path/to/secure/fastshell-update.key
```

The tool prints **only the public key** and writes the base64 private seed to a new owner-only file. Back up the private file securely; do not commit it or paste its contents into shell commands or logs. The existing tag workflow builds without an embedded update key and does not create update-signing sidecars.

For manual signing, configure the local build with `FASTSHELL_UPDATE_PUBLIC_KEY` when invoking `bash scripts/build-macos.sh Release` and verify that the processed app contains the same `FastShellUpdatePublicKey`. Both key values must be standard, canonical base64 of exactly 32 bytes, without whitespace. The build strips the private environment variable. Pass `FASTSHELL_UPDATE_SIGNING_KEY` from the protected file only when running `scripts/update-signing.swift sign`, with the public key configured separately. The signing tool checks that the seed derives the public key and will not overwrite existing sidecars.

Already distributed apps trust the public key embedded at build time. Do not replace the key casually: older apps cannot verify manifests signed with the replacement and users will have to obtain a new trusted build outside the verified download flow.

## Optional manual Developer ID signing and notarization

The existing tag workflow does not run Developer ID signing or submit anything to Apple. For manual distribution or testing, `scripts/notarize-macos-app.sh` is a local helper. It re-signs its input in place, so use a separate copy of the built Release app before manual packaging. Provide the following inputs through a secure local environment; do not add them to GitHub Actions:

| Variable | Value |
| --- | --- |
| `FASTSHELL_DEVELOPER_ID` | Full Developer ID Application identity name |
| `FASTSHELL_DEVELOPER_ID_P12_BASE64` | Base64 of the password-protected `.p12` export with its certificate chain |
| `FASTSHELL_DEVELOPER_ID_P12_PASSWORD` | Password for that export |
| `FASTSHELL_NOTARY_KEY_P8_BASE64` | Base64 of an App Store Connect team API key authorized for notarization |
| `FASTSHELL_NOTARY_KEY_ID` | App Store Connect API key ID |
| `FASTSHELL_NOTARY_ISSUER_ID` | App Store Connect API issuer ID (UUID, not the Developer Team ID) |

Run `bash scripts/notarize-macos-app.sh /path/to/staging/FastShell.app` only when you intend to submit that app to Apple. The helper signs `mosh-client` and the app using a temporary keychain, submits a temporary ZIP, and staples Apple's ticket to the app. It verifies the ticket and runs `spctl --assess --type execute`. This does not sign or notarize the enclosing DMG or change any automated release.

## Bootstrap in-app installation

Install the first build that embeds the trusted Ed25519 public key manually. To install a later build in the app, its version and build number must both increase, its manifest must verify against that key, and the enclosed app must pass macOS execution assessment. The default ad-hoc tag build is not made notarized by Ed25519 signing; if macOS rejects it, FastShell keeps the existing app and can save the verified DMG instead.

## Release assets

A release with Ed25519 update signing adds:

- `FastShell-Update.json`: a JSON object with `version` (bare version; 1–9 ASCII digits per component, no leading zeroes), `build` (integer from 1 to 999999999), `asset` (`FastShell-<version>-build<build>-macos-arm64.dmg`), `size` (positive integer byte count, maximum 256 MiB for verified downloads), and `sha256` (64 lowercase hexadecimal digits).
- `FastShell-Update.sig`: a raw 64-byte Ed25519 signature over the exact bytes of `FastShell-Update.json`. Do not base64-encode the signature or reformat the JSON after signing.

Both files are included in `SHA256SUMS.txt` and uploaded together. The unsigned checksum list does not replace the signature. To check a downloaded release locally, obtain the public key from a trusted FastShell build or maintainer, put the DMG and both sidecars in the same directory, then run:

```sh
FASTSHELL_UPDATE_PUBLIC_KEY='<trusted public key>' \
  xcrun swift scripts/update-signing.swift verify v1.2.3 42 \
  /path/to/FastShell-1.2.3-build42-macos-arm64.dmg
```

## Local smoke test (no packaging or publishing)

This uses a disposable key and an ordinary file under ignored `build/`. Run from the repository root in Bash:

```bash
set -euo pipefail
mkdir -p build
fixture=$(mktemp -d build/update-signing.XXXXXX)
trap 'rm -rf -- "$fixture"' EXIT
signing=(xcrun swift scripts/update-signing.swift)
FASTSHELL_UPDATE_PUBLIC_KEY=$("${signing[@]}" generate-keypair "$fixture/throwaway.key")
export FASTSHELL_UPDATE_PUBLIC_KEY
dmg="$fixture/FastShell-1.2.3-build42-macos-arm64.dmg"
printf 'sample installer bytes\n' > "$dmg"
FASTSHELL_UPDATE_SIGNING_KEY=$(<"$fixture/throwaway.key") \
  "${signing[@]}" sign v1.2.3 42 "$dmg"
"${signing[@]}" verify v1.2.3 42 "$dmg"
printf 'changed installer bytes\n' > "$dmg"
if "${signing[@]}" verify v1.2.3 42 "$dmg"; then
  printf 'Unexpected verification success after DMG tampering\n' >&2
  exit 1
fi
```
