#!/bin/sh
#
# update-fetch.sh: the ONLY networking in ClipPanel.
#
# The app itself contains no networking code. It runs this script, and only when the user clicks
# "Check for Updates..." in the menu. The script downloads files from this project's GitHub releases
# and nothing else: no other host, nothing uploaded, no identifiers, no cookies. What it downloads is
# not trusted until the app has verified it against the developer's signing key.
#
#   update-fetch.sh manifest <destination-directory>
#   update-fetch.sh asset <tag> <asset-name> <destination-directory>

set -eu

RELEASES="https://github.com/Baraa-hijazi/ClipPanel/releases"

fetch() {
    /usr/bin/curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --fail --location --silent --show-error \
        --max-time 120 --max-filesize 104857600 \
        --output "$2" "$1"
}

case "${1:-}" in
manifest)
    destination="$2"
    fetch "$RELEASES/latest/download/update.json" "$destination/update.json"
    fetch "$RELEASES/latest/download/update.json.sig" "$destination/update.json.sig"
    ;;
asset)
    tag="$2"
    name="$3"
    destination="$4"
    # The app validates these too; checked again here so this script is safe on its own.
    printf '%s' "$tag" | /usr/bin/grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' || exit 64
    printf '%s' "$name" | /usr/bin/grep -Eq '^ClipPanel-[0-9]+\.[0-9]+\.[0-9]+(-unsigned)?\.zip$' || exit 64
    fetch "$RELEASES/download/$tag/$name" "$destination/$name"
    ;;
*)
    exit 64
    ;;
esac
