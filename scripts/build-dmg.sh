#!/bin/bash
# Build an unsigned Finder disk image from the already signed Notes CLI app.
set -euo pipefail

app=${1:?Expected the path to Notes CLI.app}
image=${2:?Expected a new disk image path}
assets="$(cd "$(dirname "$0")/../packaging/macos" && pwd)"
[[ "$(basename "$app")" == 'Notes CLI.app' && ! -e "$image" && ! -L "$image" ]]
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
work="$(mktemp -d "$(dirname "$image")/notescli-disk.XXXXXX")"
mount="$work/volume"
mounted=0
cleanup() {
    if [[ "$mounted" == 1 ]]; then hdiutil detach -quiet "$mount" || return 1; fi
    rm -rf -- "$work"
}
trap cleanup EXIT

# Only download pinned, pure-Python wheels. No setup hooks, venv or global install.
python3 -I -m pip --isolated --disable-pip-version-check download --quiet --only-binary=:all: \
    --no-deps --require-hashes -r "$assets/layout-requirements.txt" --dest "$work/wheels"
mkdir -p "$work/root/.background" "$mount"
ditto "$app" "$work/root/Notes CLI.app"
ln -s /Applications "$work/root/Applications"
cp "$app/Contents/Resources/AppIcon.icns" "$work/root/.VolumeIcon.icns"
xcrun swift "$assets/DiskBackground.swift" "$work/root/.background/notescli.tiff"
hdiutil create -quiet -volname "Notes CLI $version" -srcfolder "$work/root" -fs HFS+ -format UDRW "$work/edit.dmg"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$mount" "$work/edit.dmg"
mounted=1
xcrun SetFile -a C "$mount"
python3 -I -S -B "$assets/layout.py" "$mount" "$work/wheels"
hdiutil detach -quiet "$mount"
mounted=0
hdiutil convert -quiet "$work/edit.dmg" -format UDZO -o "$image"
