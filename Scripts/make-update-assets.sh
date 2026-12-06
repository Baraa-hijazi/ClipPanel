#!/bin/bash
#
# Produces the three files a release needs for "Check for Updates..." to work:
#
#   ClipPanel-<version>[-unsigned].zip   the app
#   update.json                          version, tag, zip name, and the zip's SHA-256
#   update.json.sig                      your Ed25519 signature over update.json
#
#   Scripts/make-update-assets.sh /path/to/ClipPanel.app /output/directory
#
# Attach all three to the GitHub release tagged v<version>. Installed copies fetch update.json from
# the LATEST release, believe it only if the signature verifies against the public key compiled into
# them, and install the zip only if its hash matches. Needs your signing key
# (~/.config/clippanel/update-signing.key, see Scripts/update-signing.swift).

set -euo pipefail
cd "$(dirname "$0")/.."

APP="${1:-}"
OUT="${2:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ] || [ -z "$OUT" ]; then
  echo "usage: $0 /path/to/ClipPanel.app /output/directory"
  exit 2
fi
mkdir -p "$OUT"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")

if [ ! -f "$APP/Contents/Resources/update-fetch.sh" ]; then
  echo "FAIL: this build has no updater script inside; it could never update itself again."
  exit 1
fi

# Captured before grepping, never piped into grep -q: under pipefail, grep -q exiting on its first
# match can SIGPIPE codesign and fail the pipeline even though the text was there. That silently
# dropped the -unsigned suffix once (the same trap verify-release.sh documents).
SIGNATURE_INFO=$(codesign -dv "$APP" 2>&1 || true)
SUFFIX=""
case "$SIGNATURE_INFO" in *"Signature=adhoc"*) SUFFIX="-unsigned" ;; esac
ZIP_NAME="ClipPanel-${VERSION}${SUFFIX}.zip"

rm -f "$OUT/$ZIP_NAME" "$OUT/update.json" "$OUT/update.json.sig"
ditto -c -k --keepParent "$APP" "$OUT/$ZIP_NAME"
SHA=$(shasum -a 256 "$OUT/$ZIP_NAME" | awk '{print $1}')

printf '{"version":"%s","tag":"v%s","asset":"%s","sha256":"%s","bundleIdentifier":"%s"}\n' \
  "$VERSION" "$VERSION" "$ZIP_NAME" "$SHA" "$BUNDLE_ID" > "$OUT/update.json"

xcrun swift Scripts/update-signing.swift sign "$OUT/update.json" > "$OUT/update.json.sig"

# The check that matters most: verify with the public key that is compiled into the app, read
# straight from the source. If the signing key and the embedded key ever disagree, every installed
# copy would reject every future update, so refuse to produce assets in that state.
EMBEDDED_KEY=$(grep -o 'publicKeyBase64 = "[^"]*"' ClipPanel/Update/UpdateManifest.swift | head -1 | cut -d'"' -f2)
xcrun swift Scripts/update-signing.swift verify "$OUT/update.json" "$OUT/update.json.sig" "$EMBEDDED_KEY" > /dev/null \
  || { echo "FAIL: signature does not verify against the key embedded in the app."; exit 1; }

echo "version:   $VERSION"
echo "zip:       $OUT/$ZIP_NAME"
echo "sha256:    $SHA"
echo "manifest:  $OUT/update.json (signature verifies against the embedded key)"
