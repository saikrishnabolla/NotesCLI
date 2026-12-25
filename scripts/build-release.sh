#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE_VERSION="$(sed -n 's/^public let notesCLIVersion = "\([^"]*\)"$/\1/p' "$ROOT/Sources/NotesCore/Version.swift")"
VERSION="${NOTESCLI_VERSION:-$SOURCE_VERSION}"
IDENTITY="${NOTESCLI_SIGNING_IDENTITY:-Developer ID Application: Sai Krishna Bolla (GXKRUPGJVF)}"
INFO_PLIST="$ROOT/packaging/macos/Info.plist"
HOST_INFO_PLIST="$ROOT/packaging/macos/CapabilityHost-Info.plist"
INSTALLER_INFO_PLIST="$ROOT/packaging/macos/Installer-Info.plist"
INSTALLER_SOURCE="$ROOT/packaging/macos/Installer.swift"
ENTITLEMENTS="$ROOT/packaging/macos/notescli.entitlements"
ICON_SOURCE="$ROOT/packaging/macos/AppIcon.icon"
OUTPUT_DIR="${NOTESCLI_RELEASE_DIR:-$ROOT/dist}"
NOTARY_PROFILE="${NOTESCLI_NOTARY_PROFILE:-}"
NOTARY_KEY_PATH="${NOTESCLI_NOTARY_KEY_PATH:-}"
NOTARY_KEY_ID="${NOTESCLI_NOTARY_KEY_ID:-}"
NOTARY_ISSUER_ID="${NOTESCLI_NOTARY_ISSUER_ID:-}"
LOCAL_PREVIEW=0

# Only an explicit local invocation can opt out of notarization. Preview files
# have a separate directory and name, and never reach the archive/formula steps.
if [[ $# == 1 && "${1:-}" == --local-preview ]]; then
    if [[ -n "${CI:-}" || -n "${GITHUB_ACTIONS:-}" || -n "$NOTARY_PROFILE$NOTARY_KEY_PATH$NOTARY_KEY_ID$NOTARY_ISSUER_ID" ]]; then
        echo "--local-preview requires a local shell with notarization credentials unset." >&2
        exit 2
    fi
    LOCAL_PREVIEW=1
    OUTPUT_DIR="$OUTPUT_DIR/preview"
elif [[ $# != 0 ]]; then
    echo "Usage: scripts/build-release.sh [--local-preview]" >&2
    exit 2
fi

verify_bundle_names() {
    [[ "$(plutil -extract CFBundleName raw -expect string "$1")" == "Notes CLI" &&
       "$(plutil -extract CFBundleDisplayName raw -expect string "$1")" == "Notes CLI" ]] || {
        echo "The bundle name and display name must both be Notes CLI: $1" >&2; exit 1;
    }
}

verify_editor_marker() {
    [[ "$(plutil -extract NotesCLIEmbeddedEditor raw -expect bool "$1")" == "true" ]] || {
        echo "The Notes CLI app is missing the embedded editor marker: $1" >&2; exit 1;
    }
}

[[ "$(uname -s)" == "Darwin" ]] || { echo "build-release.sh requires macOS." >&2; exit 1; }
[[ -f "$INFO_PLIST" && -f "$HOST_INFO_PLIST" && -f "$INSTALLER_INFO_PLIST" && -f "$INSTALLER_SOURCE" &&
   -f "$ROOT/scripts/build-dmg.sh" && -f "$ROOT/packaging/macos/DiskBackground.swift" &&
   -f "$ROOT/packaging/macos/layout.py" && -f "$ROOT/packaging/macos/layout-requirements.txt" &&
    -s "$ROOT/packaging/macos/day.png" && -s "$ROOT/packaging/macos/dusk.png" &&
    -f "$ENTITLEMENTS" && -f "$ICON_SOURCE/icon.json" ]] || { echo "Release metadata is missing." >&2; exit 1; }
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected an X.Y.Z version." >&2; exit 1; }
[[ "$VERSION" == "$SOURCE_VERSION" ]] || { echo "Version must match Sources/NotesCore/Version.swift ($SOURCE_VERSION)." >&2; exit 1; }
[[ "$IDENTITY" != "-" ]] || { echo "A Developer ID Application identity is required." >&2; exit 1; }
if [[ "$LOCAL_PREVIEW" == 0 ]]; then
    if [[ -n "$NOTARY_KEY_PATH$NOTARY_KEY_ID$NOTARY_ISSUER_ID" ]]; then
        [[ -z "$NOTARY_PROFILE" ]] || { echo 'Use either a Keychain profile or an App Store Connect key.' >&2; exit 1; }
        [[ "$NOTARY_KEY_PATH" == /* && -f "$NOTARY_KEY_PATH" && -s "$NOTARY_KEY_PATH" && -r "$NOTARY_KEY_PATH" && "$NOTARY_KEY_ID" =~ ^[A-Za-z0-9]{10,}$ ]] || {
            echo 'Set NOTESCLI_NOTARY_KEY_PATH to an absolute, readable key file and NOTESCLI_NOTARY_KEY_ID to its key ID.' >&2; exit 1;
        }
        # Only notarytool reads the key. Never copy its contents into the environment or build folder.
        NOTARY_AUTH=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID")
        if [[ -n "$NOTARY_ISSUER_ID" ]]; then
            [[ "$NOTARY_ISSUER_ID" =~ ^[[:xdigit:]]{8}-([[:xdigit:]]{4}-){3}[[:xdigit:]]{12}$ ]] || {
                echo 'NOTESCLI_NOTARY_ISSUER_ID must be a UUID for a team key. Omit it for an individual key.' >&2; exit 1;
            }
            NOTARY_AUTH+=(--issuer "$NOTARY_ISSUER_ID")
        fi
        unset NOTESCLI_NOTARY_KEY_PATH NOTESCLI_NOTARY_KEY_ID NOTESCLI_NOTARY_ISSUER_ID
    elif [[ -n "$NOTARY_PROFILE" ]]; then
        NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
    else
        echo 'NOTESCLI_NOTARY_PROFILE is required unless you provide an App Store Connect key.' >&2
        exit 1
    fi
fi

mkdir -p "$OUTPUT_DIR" "$ROOT/.build"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
STAGING="$(mktemp -d "$ROOT/.build/notescli-release.XXXXXX")"
MOUNTED=""
cleanup() {
    if [[ -n "$MOUNTED" ]]; then hdiutil detach "$MOUNTED" || return 1; fi
    rm -rf -- "$STAGING"
}
trap cleanup EXIT
RELEASE_INFO_PLIST="$STAGING/Info.plist"
cp "$INFO_PLIST" "$RELEASE_INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$RELEASE_INFO_PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$RELEASE_INFO_PLIST"
HOST_APP="$STAGING/Notes CLI.app"
HOST_EXECUTABLE="$HOST_APP/Contents/MacOS/Notes CLI"
HOST_IDENTIFIER="com.saikrishnabolla.notescli.capability-host"
AGENT_PLIST="com.saikrishnabolla.notescli.background.plist"
mkdir -p "$HOST_APP/Contents/MacOS" "$HOST_APP/Contents/Helpers" "$HOST_APP/Contents/Resources" "$HOST_APP/Contents/Library/LaunchAgents"
plutil -lint "$ROOT/packaging/macos/$AGENT_PLIST"
cp "$ROOT/packaging/macos/$AGENT_PLIST" "$HOST_APP/Contents/Library/LaunchAgents/$AGENT_PLIST"
cp "$ROOT/packaging/macos/"{day,dusk}.png "$HOST_APP/Contents/Resources/"
cp "$HOST_INFO_PLIST" "$HOST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$HOST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$HOST_APP/Contents/Info.plist"
ICON_PLIST="$STAGING/AppIcon-Info.plist"
xcrun actool --compile "$HOST_APP/Contents/Resources" --platform macosx \
    --minimum-deployment-target "$(plutil -extract LSMinimumSystemVersion raw "$HOST_INFO_PLIST")" \
    --app-icon AppIcon --output-partial-info-plist "$ICON_PLIST" "$ICON_SOURCE"
plutil -insert CFBundleIconName -string "$(plutil -extract CFBundleIconName raw "$ICON_PLIST")" "$HOST_APP/Contents/Info.plist"
[[ -s "$HOST_APP/Contents/Resources/Assets.car" && -s "$HOST_APP/Contents/Resources/AppIcon.icns" ]] || {
    echo "Could not compile the layered icon and its macOS fallback." >&2; exit 1;
}

echo "Building notescli $VERSION for arm64 and x86_64"
BUILD_ARGS=(--package-path "$ROOT" -c release --product notescli --force-resolved-versions --arch arm64 --arch x86_64)
NOTESCLI_INFO_PLIST="$RELEASE_INFO_PLIST" swift build "${BUILD_ARGS[@]}"
BIN_DIR="$(NOTESCLI_INFO_PLIST="$RELEASE_INFO_PLIST" swift build "${BUILD_ARGS[@]}" --show-bin-path)"
BUILT="$BIN_DIR/notescli"
[[ -x "$BUILT" ]] || { echo "Could not find the release executable." >&2; exit 1; }

cp "$BUILT" "$STAGING/notescli"
cp "$BUILT" "$HOST_EXECUTABLE"
echo "Signing with $IDENTITY"
codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$STAGING/notescli"
cp "$STAGING/notescli" "$HOST_APP/Contents/Helpers/notescli"
codesign --force --identifier "$HOST_IDENTIFIER" --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$HOST_APP"
SIGNATURE="$(codesign -d --verbose=4 "$HOST_APP" 2>&1)"
[[ "$SIGNATURE" == *"Authority=Developer ID Application:"* && "$SIGNATURE" == *"TeamIdentifier=GXKRUPGJVF"* ]] || {
    echo "The installer requires the Notes CLI Developer ID Application identity." >&2; exit 1;
}

ARCHITECTURES="$(lipo -archs "$STAGING/notescli")"
[[ " $ARCHITECTURES " == *" arm64 "* && " $ARCHITECTURES " == *" x86_64 "* ]] || {
    echo "Release binary is not universal: $ARCHITECTURES" >&2
    exit 1
}
echo "Architectures: $ARCHITECTURES"
[[ "$("$STAGING/notescli" --version)" == "$VERSION" ]] || {
    echo "The release executable version does not match $VERSION." >&2
    exit 1
}
[[ "$("$HOST_APP/Contents/Helpers/notescli" --version)" == "$VERSION" ]] || {
    echo "The Notes CLI app contains the wrong CLI version; expected $VERSION." >&2
    exit 1
}
[[ "$("$HOST_EXECUTABLE" --version)" == "$VERSION" ]] || {
    echo "The Notes CLI app executable version does not match $VERSION." >&2
    exit 1
}
for BINARY in "$HOST_EXECUTABLE" "$HOST_APP/Contents/Helpers/notescli"; do
    INNER_ARCHITECTURES="$(lipo -archs "$BINARY")"
    [[ " $INNER_ARCHITECTURES " == *" arm64 "* && " $INNER_ARCHITECTURES " == *" x86_64 "* ]] || {
        echo "Release binary is not universal: $BINARY ($INNER_ARCHITECTURES)" >&2
        exit 1
    }
done
codesign --verify --strict --verbose=4 "$STAGING/notescli"
codesign --verify --deep --strict --verbose=4 "$HOST_APP"
[[ "$(codesign -d --verbose=4 "$STAGING/notescli" 2>&1 | awk -F= '$1 == "Identifier" { print $2 }')" == "com.saikrishnabolla.notescli" ]]
[[ "$(codesign -d --verbose=4 "$HOST_APP/Contents/Helpers/notescli" 2>&1 | awk -F= '$1 == "Identifier" { print $2 }')" == "com.saikrishnabolla.notescli" ]]
[[ "$(codesign -d --verbose=4 "$HOST_APP" 2>&1 | awk -F= '$1 == "Identifier" { print $2 }')" == "$HOST_IDENTIFIER" ]]
[[ "$(codesign -d --verbose=4 "$HOST_EXECUTABLE" 2>&1 | awk -F= '$1 == "Identifier" { print $2 }')" == "$HOST_IDENTIFIER" ]]
codesign -d --verbose=4 --entitlements - "$STAGING/notescli" 2>&1
for BINARY in "$STAGING/notescli" "$HOST_EXECUTABLE"; do
    CAMERA_ENTITLEMENT="$(codesign -d --entitlements - --xml "$BINARY" 2>&1 | sed -n '/^<?xml/,$p' | plutil -extract 'com\.apple\.security\.device\.camera' raw - 2>/dev/null || true)"
    [[ "$CAMERA_ENTITLEMENT" == "true" ]] || {
        echo "The signed binary is missing the camera entitlement: $BINARY" >&2
        exit 1
    }
done

lipo "$STAGING/notescli" -thin x86_64 -output "$STAGING/notescli-x86_64"
INFO_SECTION="$(otool -l "$STAGING/notescli-x86_64" | awk '$1 == "sectname" && $2 == "__info_plist" { capture = 1 } capture { print } capture && $1 == "reserved2" { exit }')"
INFO_OFFSET="$(printf '%s\n' "$INFO_SECTION" | awk '$1 == "offset" { print $2; exit }')"
INFO_SIZE="$(printf '%s\n' "$INFO_SECTION" | awk '$1 == "size" { print $2; exit }')"
[[ -n "$INFO_OFFSET" && -n "$INFO_SIZE" ]] || {
    echo "The release binary has no embedded __info_plist section." >&2
    exit 1
}
dd if="$STAGING/notescli-x86_64" of="$STAGING/embedded-Info.plist" bs=1 skip="$INFO_OFFSET" count="$((INFO_SIZE))" status=none
verify_bundle_names "$STAGING/embedded-Info.plist"
[[ "$(plutil -extract NSAppleEventsUsageDescription raw "$STAGING/embedded-Info.plist")" == "Notes CLI uses Apple Events to create and update notes through the Notes app." ]] || {
    echo "The embedded Info.plist is missing NSAppleEventsUsageDescription." >&2
    exit 1
}
echo "Embedded Info.plist: NSAppleEventsUsageDescription present"
[[ "$(plutil -extract NSSpeechRecognitionUsageDescription raw "$STAGING/embedded-Info.plist")" == "Notes CLI uses on-device speech recognition to transcribe audio recordings you add to Apple Notes." ]] || {
    echo "The embedded Info.plist is missing NSSpeechRecognitionUsageDescription." >&2
    exit 1
}
echo "Embedded Info.plist: NSSpeechRecognitionUsageDescription present"
[[ "$(plutil -extract NSCameraUsageDescription raw "$STAGING/embedded-Info.plist")" == "Notes CLI captures photos you ask it to add to Apple Notes." ]] || {
    echo "The embedded Info.plist is missing NSCameraUsageDescription." >&2
    exit 1
}
[[ "$(plutil -extract NSCameraUseContinuityCameraDeviceType raw "$STAGING/embedded-Info.plist")" == "true" ]] || {
    echo "The embedded Info.plist does not opt into Continuity Camera devices." >&2
    exit 1
}
[[ "$(plutil -extract NSCameraUsageDescription raw "$HOST_APP/Contents/Info.plist")" == "Notes CLI captures photos you ask it to add to Apple Notes." ]] || {
    echo "Notes CLI.app is missing NSCameraUsageDescription." >&2
    exit 1
}
echo "Camera usage descriptions present"
[[ "$(plutil -extract CFBundleShortVersionString raw "$STAGING/embedded-Info.plist")" == "$VERSION" ]] || {
    echo "The embedded CLI short version does not match $VERSION." >&2; exit 1;
}
[[ "$(plutil -extract CFBundleVersion raw "$STAGING/embedded-Info.plist")" == "$VERSION" ]] || {
    echo "The embedded CLI build version does not match $VERSION." >&2; exit 1;
}
[[ "$(plutil -extract CFBundleShortVersionString raw "$HOST_APP/Contents/Info.plist")" == "$VERSION" ]] || {
    echo "The Notes CLI app short version does not match $VERSION." >&2; exit 1;
}
[[ "$(plutil -extract CFBundleVersion raw "$HOST_APP/Contents/Info.plist")" == "$VERSION" ]] || {
    echo "The Notes CLI app build version does not match $VERSION." >&2; exit 1;
}
verify_bundle_names "$HOST_APP/Contents/Info.plist"
verify_editor_marker "$HOST_APP/Contents/Info.plist"
[[ "$(plutil -extract LSEnvironment.NOTESCLI_FINDER_LAUNCH raw "$HOST_APP/Contents/Info.plist")" == 1 ]]
[[ "$(plutil -extract ProgramArguments.1 raw "$HOST_APP/Contents/Library/LaunchAgents/$AGENT_PLIST")" == __host-daemon ]]
[[ "$(plutil -extract CFBundleExecutable raw "$HOST_APP/Contents/Info.plist")" == "Notes CLI" ]]
[[ "$(plutil -extract CFBundleIconFile raw "$HOST_APP/Contents/Info.plist")" == "AppIcon" ]]
[[ "$(plutil -extract CFBundleIconName raw "$HOST_APP/Contents/Info.plist")" == "AppIcon" ]]
iconutil -c iconset "$HOST_APP/Contents/Resources/AppIcon.icns" -o "$STAGING/verified-AppIcon.iconset"
[[ -s "$STAGING/verified-AppIcon.iconset/icon_16x16.png" ]] || {
    echo "AppIcon.icns does not contain a small fallback icon." >&2; exit 1;
}

notarize_app() {
    local app="$1" archive="$STAGING/notarize.zip"
    echo "Notarizing and stapling $(basename "$app")"
    ditto -c -k --keepParent "$app" "$archive"
    xcrun notarytool submit "$archive" "${NOTARY_AUTH[@]}" --wait
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    spctl -a -t execute -vv "$app"
    rm -f -- "$archive"
}

if [[ "$LOCAL_PREVIEW" == 0 ]]; then notarize_app "$HOST_APP"; fi
codesign --verify --strict --verbose=4 "$STAGING/notescli"

# The shipping app itself is the drag target. The local preview is a separate
# launcher that can only start fictional setup and has no nested host app.
if [[ "$LOCAL_PREVIEW" == 0 ]]; then
    APP_NAME="Notes CLI"
    IMAGE_NAME="notescli-$VERSION-macos-universal.dmg"
    IMAGE="$STAGING/$IMAGE_NAME"
    bash "$ROOT/scripts/build-dmg.sh" "$HOST_APP" "$IMAGE"
else
    APP_NAME="Notes CLI Setup Preview"
    PREVIEW="$STAGING/image/$APP_NAME.app"
    CONTENTS="$PREVIEW/Contents"
    LAUNCHER="$CONTENTS/MacOS/Install Notes CLI"
    mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$CONTENTS/Helpers"
    cp "$INSTALLER_INFO_PLIST" "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$CONTENTS/Info.plist"
    cp "$HOST_APP/Contents/Resources/"{AppIcon.icns,Assets.car,day.png,dusk.png} "$CONTENTS/Resources/"
    cp "$STAGING/notescli" "$CONTENTS/Helpers/notescli"
    SDK="$(xcrun --sdk macosx --show-sdk-path)"
    for ARCH in arm64 x86_64; do
        xcrun swiftc -O -sdk "$SDK" -target "$ARCH-apple-macosx14.0" "$INSTALLER_SOURCE" -o "$STAGING/launcher-$ARCH"
    done
    lipo -create "$STAGING/launcher-arm64" "$STAGING/launcher-x86_64" -output "$LAUNCHER"
    LAUNCHER_ARCHS="$(lipo -archs "$LAUNCHER")"
    [[ " $LAUNCHER_ARCHS " == *" arm64 "* && " $LAUNCHER_ARCHS " == *" x86_64 "* ]]
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$PREVIEW"
    IMAGE_NAME="notescli-$VERSION-macos-universal-local-preview.dmg"
    IMAGE="$STAGING/$IMAGE_NAME"
    hdiutil create -quiet -volname "Notes CLI Local Preview" -srcfolder "$STAGING/image" -fs HFS+ -format UDZO "$IMAGE"
fi
codesign --force --timestamp --identifier com.saikrishnabolla.notescli.disk-image --sign "$IDENTITY" "$IMAGE"
if [[ "$LOCAL_PREVIEW" == 0 ]]; then
    xcrun notarytool submit "$IMAGE" "${NOTARY_AUTH[@]}" --wait
    xcrun stapler staple "$IMAGE"
    xcrun stapler validate "$IMAGE"
    spctl -a -t open --context context:primary-signature -vv "$IMAGE"
fi
codesign --verify --strict --verbose=4 "$IMAGE"
hdiutil verify "$IMAGE"
mkdir "$STAGING/mounted"
hdiutil attach -quiet -nobrowse -noautoopen -readonly -mountpoint "$STAGING/mounted" "$IMAGE"
MOUNTED="$STAGING/mounted"
MOUNTED_APP="$MOUNTED/$APP_NAME.app"
codesign --verify --deep --strict --all-architectures "$MOUNTED_APP"
cmp "$STAGING/notescli" "$MOUNTED_APP/Contents/Helpers/notescli"
for scene in day dusk; do
    cmp "$ROOT/packaging/macos/$scene.png" "$MOUNTED_APP/Contents/Resources/$scene.png"
done
[[ ! -e "$MOUNTED_APP/Contents/Helpers/Notes CLI.app" && ! -e "$MOUNTED/Install Notes CLI.app" ]]
if [[ "$LOCAL_PREVIEW" == 0 ]]; then
    [[ -L "$MOUNTED/Applications" && "$(readlink "$MOUNTED/Applications")" == /Applications ]]
    [[ -s "$MOUNTED/.background/notescli.tiff" && -s "$MOUNTED/.DS_Store" && -s "$MOUNTED/.VolumeIcon.icns" ]]
    [[ "$(plutil -extract CFBundleIdentifier raw "$MOUNTED_APP/Contents/Info.plist")" == "$HOST_IDENTIFIER" ]]
    cmp "$HOST_EXECUTABLE" "$MOUNTED_APP/Contents/MacOS/Notes CLI"
    cmp "$HOST_APP/Contents/Info.plist" "$MOUNTED_APP/Contents/Info.plist"
    xcrun stapler validate "$MOUNTED_APP"
    spctl -a -t execute -vv "$MOUNTED_APP"
else
    [[ "$(plutil -extract CFBundleIdentifier raw "$MOUNTED_APP/Contents/Info.plist")" == com.saikrishnabolla.notescli.installer.preview ]]
    [[ "$("$MOUNTED_APP/Contents/MacOS/Install Notes CLI" --installer-mode)" == local-preview ]]
    [[ "$("$MOUNTED_APP/Contents/MacOS/Install Notes CLI" --version)" == "$VERSION" ]]
fi
hdiutil detach -quiet "$MOUNTED"
MOUNTED=""
DMG="$OUTPUT_DIR/$IMAGE_NAME"
mv -f "$IMAGE" "$DMG"
if [[ "$LOCAL_PREVIEW" == 1 ]]; then
    echo "Local preview only. Signed but not notarized. Do not distribute: $DMG"
    exit 0
fi

ZIP="$OUTPUT_DIR/notescli-$VERSION-macos-universal.zip"
TARBALL="$OUTPUT_DIR/notescli-$VERSION-macos-universal.tar.gz"
CHECKSUMS="$OUTPUT_DIR/notescli-$VERSION-macos-universal.sha256"
rm -f -- "$ZIP" "$TARBALL" "$CHECKSUMS"
(cd "$STAGING" && zip -q -X -r "$ZIP" notescli "Notes CLI.app")
COPYFILE_DISABLE=1 tar -czf "$TARBALL" -C "$STAGING" notescli "Notes CLI.app"
(cd "$OUTPUT_DIR" && shasum -a 256 "$IMAGE_NAME" "$(basename "$ZIP")" "$(basename "$TARBALL")") > "$CHECKSUMS"

ZIP_VERIFY="$STAGING/verify-zip"
TAR_VERIFY="$STAGING/verify-tar"
mkdir -p "$ZIP_VERIFY" "$TAR_VERIFY"
ditto -x -k "$ZIP" "$ZIP_VERIFY"
tar -xzf "$TARBALL" -C "$TAR_VERIFY"
for EXTRACTED in "$ZIP_VERIFY" "$TAR_VERIFY"; do
    [[ "$("$EXTRACTED/notescli" --version)" == "$VERSION" ]]
    cmp -s "$STAGING/notescli" "$EXTRACTED/notescli" || {
        echo "An extracted stand-alone CLI differs from the verified binary." >&2; exit 1;
    }
    [[ "$("$EXTRACTED/Notes CLI.app/Contents/MacOS/Notes CLI" --version)" == "$VERSION" ]] || {
        echo "An extracted Notes CLI app executable version does not match $VERSION." >&2; exit 1;
    }
    [[ "$("$EXTRACTED/Notes CLI.app/Contents/Helpers/notescli" --version)" == "$VERSION" ]] || {
        echo "An extracted Notes CLI app contains the wrong CLI version." >&2; exit 1;
    }
    codesign --verify --strict --verbose=4 "$EXTRACTED/notescli"
    codesign --verify --deep --strict --verbose=4 "$EXTRACTED/Notes CLI.app"
    verify_bundle_names "$EXTRACTED/Notes CLI.app/Contents/Info.plist"
    verify_editor_marker "$EXTRACTED/Notes CLI.app/Contents/Info.plist"
    cmp "$ROOT/packaging/macos/$AGENT_PLIST" "$EXTRACTED/Notes CLI.app/Contents/Library/LaunchAgents/$AGENT_PLIST"
    [[ "$(plutil -extract CFBundleIconFile raw "$EXTRACTED/Notes CLI.app/Contents/Info.plist")" == "AppIcon" ]]
    [[ "$(plutil -extract CFBundleIconName raw "$EXTRACTED/Notes CLI.app/Contents/Info.plist")" == "AppIcon" ]]
    [[ -s "$EXTRACTED/Notes CLI.app/Contents/Resources/AppIcon.icns" ]]
    [[ -s "$EXTRACTED/Notes CLI.app/Contents/Resources/Assets.car" ]]
    xcrun stapler validate "$EXTRACTED/Notes CLI.app"
    spctl -a -t execute -vv "$EXTRACTED/Notes CLI.app"
done

if [[ "${NOTESCLI_SKIP_FORMULA_UPDATE:-0}" == "1" ]]; then
    echo "Skipping the Homebrew checksum update for a local build"
else
    "$ROOT/scripts/update-formula.sh" --version "$VERSION" --archive "$TARBALL"
fi

echo "Created:"
printf '  %s\n' "$DMG" "$ZIP" "$TARBALL" "$CHECKSUMS"
