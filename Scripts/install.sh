#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dest_dir="${RABBITBAR_INSTALL_DIR:-$HOME/Applications}"
mkdir -p "$dest_dir"
# A kernel lock covers the identity check, replacement and rollback across simultaneous installs.
if [[ "${1:-}" != "--locked-install" ]]; then
    exec /usr/bin/lockf -k "$dest_dir/.rabbitbar-install.lock" "$PWD/Scripts/install.sh" --locked-install
fi
swift build -c release --arch arm64 --product RabbitBar
products="$(swift build -c release --arch arm64 --show-bin-path)"
dest="$dest_dir/RabbitBar.app"
stage="$(mktemp -d "$dest_dir/.rabbitbar-install.XXXXXX")"
app="$stage/RabbitBar.app"
cleanup() {
    # A failed replacement must leave the previous installation recoverable.
    if [[ -e "$stage/previous.app" && ! -e "$dest" ]]; then
        mv "$stage/previous.app" "$dest" || { echo "Previous RabbitBar preserved at $stage/previous.app" >&2; return 1; }
    fi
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
if [[ -L "$dest" ]]; then
    echo "A symbolic link occupies $dest" >&2
    exit 1
elif [[ -e "$dest" ]]; then
    identifier="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$dest/Contents/Info.plist")"
    [[ "$identifier" == io.laststance.RabbitBar ]] || { echo "Another application occupies $dest" >&2; exit 1; }
    mv "$dest" "$stage/previous.app"
fi
mv "$app" "$dest"
echo "$dest"
