#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --arch arm64 --product RabbitBar
products="$(swift build -c release --arch arm64 --show-bin-path)"
dest_dir="$HOME/Applications"
dest="$dest_dir/RabbitBar.app"
mkdir -p "$dest_dir"
stage="$(mktemp -d "$dest_dir/.rabbitbar-install.XXXXXX")"
app="$stage/RabbitBar.app"
cleanup() {
    # A failed replacement must leave the previous installation recoverable.
    if [[ -e "$stage/previous.app" && ! -e "$dest" ]]; then mv "$stage/previous.app" "$dest"; fi
    rm -rf "$stage"
}
trap cleanup EXIT
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$products/RabbitBar" "$app/Contents/MacOS/RabbitBar"
install -m 644 Packaging/Info.plist "$app/Contents/Info.plist"
ditto "$products/RabbitBar_RabbitBar.bundle" "$app/Contents/Resources/RabbitBar_RabbitBar.bundle"
codesign --force --sign "${RABBITBAR_SIGN_IDENTITY:--}" --options runtime --timestamp=none \
    --entitlements Packaging/RabbitBar.entitlements "$app"
codesign --verify --strict "$app"
if [[ -e "$dest" ]]; then
    identifier="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$dest/Contents/Info.plist")"
    [[ "$identifier" == io.laststance.RabbitBar ]] || { echo "Another application occupies $dest" >&2; exit 1; }
    mv "$dest" "$stage/previous.app"
fi
mv "$app" "$dest"
echo "$dest"
