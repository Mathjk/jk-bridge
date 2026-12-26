#!/bin/bash
# Build with Apple's Command Line Tools alone. A Developer ID is not required for local use.
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=14.0

usage() {
    printf 'Usage: %s [--debug | --universal]\n' "$0"
    printf 'Default: native release. --debug builds only the local app. --universal builds a dual-architecture release.\n'
}
if (( $# > 1 )); then usage >&2; exit 2; fi
configuration=release
architecture="$(uname -m)"
case "${1:-}" in
    --universal) architecture=universal ;;
    --debug) configuration=debug ;;
    -h|--help) usage; exit 0 ;;
    "") ;;
    *) usage >&2; exit 2 ;;
esac

plutil -lint Packaging/Info.plist
version="$(plutil -extract CFBundleShortVersionString raw Packaging/Info.plist)"
identifier="$(plutil -extract CFBundleIdentifier raw Packaging/Info.plist)"
mkdir -p dist
work="$(mktemp -d "$PWD/dist/.jkbridge-build.XXXXXXXX")"
trap '/bin/rm -R "$work"' EXIT
bundle="$work/JK Bridge.app"
contents="$bundle/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$resources"
install -m 0644 Packaging/Info.plist "$contents/Info.plist"
install -m 0644 ../scripts/jkbridge-linux.py ../LICENSE "$resources/"
cmp ../scripts/jkbridge-linux.py "$resources/jkbridge-linux.py"
cmp ../LICENSE "$resources/LICENSE"

swift Packaging/Icon.swift ../src/JKBridge.App/Assets/app-icon.svg "$work/AppIcon.iconset"
iconutil --convert icns "$work/AppIcon.iconset" --output "$resources/AppIcon.icns"

main="$contents/MacOS/JKBridge"
helper="$contents/Helpers/JKBridgeSupervisor"
if [[ "$architecture" == universal ]]; then
    # SwiftPM's multi-architecture backend requires full Xcode. Build each slice
    # separately with the installed macOS SDK, then merge before signing.
    for cpu in arm64 x86_64; do
        flags=(-c release --triple "$cpu-apple-macosx14.0")
        swift build "${flags[@]}"
        bin="$(swift build "${flags[@]}" --show-bin-path)"
        for name in JKBridge JKBridgeSupervisor; do
            install -m 0755 "$bin/$name" "$work/$name-$cpu"
        done
    done
    for target in "$main" "$helper"; do
        name="$(basename "$target")"
        xcrun lipo -create "$work/$name-arm64" "$work/$name-x86_64" -output "$target"
        xcrun lipo "$target" -verify_arch arm64 x86_64
    done
else
    swift build -c "$configuration"
    bin="$(swift build -c "$configuration" --show-bin-path)"
    install -m 0755 "$bin/JKBridge" "$main"
    install -m 0755 "$bin/JKBridgeSupervisor" "$helper"
fi

# SwiftPM emits full source paths into debug symbols, even for release builds.
# Remove those symbols and ensure neither slice exposes the build user's path.
if [[ "$configuration" == release ]]; then
    for binary in "$main" "$helper"; do
        codesign --remove-signature "$binary"
        xcrun strip -S -x "$binary"
        if LC_ALL=C grep -aFq "$HOME/" "$binary"; then
            printf 'Unexpected personal build path in %s\n' "$binary" >&2
            exit 1
        fi
    done
fi

# Sign inside-out. The helper must be sealed as nested code, not a resource.
codesign --force --sign - --timestamp=none --identifier "$identifier.supervisor" "$helper"
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --strict --verbose=2 "$helper"
codesign --verify --strict --deep --verbose=2 "$bundle"
destination="$PWD/dist/JK Bridge.app"
if [[ -e "$destination" ]]; then mv "$destination" "$work/previous.app"; fi
mv "$bundle" "$destination"
printf 'Built %s (%s)\n' "$destination" "$architecture"

if [[ "$configuration" == release ]]; then
    archive="JKBridge-macOS-$version-$architecture.zip"
    ditto -c -k --keepParent --norsrc "$destination" "$work/$archive"
    mv "$work/$archive" "dist/$archive"
    (
        cd dist
        shasum -a 256 "$archive" > "$archive.sha256"
        shasum -a 256 -c "$archive.sha256"
    )
    printf 'Archive: %s/dist/%s\n' "$PWD" "$archive"
fi
