#!/bin/bash
# Builds a Release Tuck.app and packs it as App/dist/Tuck-<version>-<build>.zip.
#
#   App/make-test-build.sh            # the working tree of the app's sources must be clean
#   App/make-test-build.sh --dirty    # build anyway; the zip name gets a -dirty suffix
#
# The version comes from MARKETING_VERSION in App/project.yml, the build number is 100 + the commit count, so every
# build sent out maps to a commit.
# The app is signed locally (ad hoc) until the Developer ID is set up: users have to allow it once in System Settings ›
# Privacy & Security.
set -euo pipefail

cd "$(dirname "$0")/.."

dirty=""
case "${1:-}" in
    "") ;;
    --dirty) dirty="-dirty" ;;
    *) echo "usage: $0 [--dirty]" >&2; exit 2 ;;
esac

sources=(App Sources Packages Package.swift Package.resolved)
if [[ -z "$dirty" && -n "$(git status --porcelain -- "${sources[@]}")" ]]; then
    echo "error: uncommitted changes in the app's sources (commit them, or pass --dirty):" >&2
    git status --short -- "${sources[@]}" >&2
    exit 1
fi

version=$(sed -nE 's/^ *MARKETING_VERSION: *"?([^"]+)"?.*/\1/p' App/project.yml | head -1)
build=$((100 + $(git rev-list --count HEAD)))
[[ -n "$version" ]] || { echo "error: MARKETING_VERSION not found in App/project.yml" >&2; exit 1; }

echo "Building Tuck $version ($build)${dirty}..."
(cd App && xcodegen --quiet)
# The C++ libraries put the paths of their sources (__FILE__) into the app: without this Mac's folders.
cflags="\$(inherited) \"-fmacro-prefix-map=$PWD/=\""
xcodebuild -project App/Tuck.xcodeproj -scheme Tuck -configuration Release -derivedDataPath App/.build \
    -destination 'platform=macOS,arch=arm64' -skipMacroValidation -quiet CURRENT_PROJECT_VERSION="$build" \
    OTHER_CFLAGS="$cflags" OTHER_CPLUSPLUSFLAGS="$cflags" build \
    2> >(grep -v 'IDERunDestination: Supported platforms' >&2)   # harmless Xcode notice for this scheme

app=App/.build/Build/Products/Release/Tuck.app
if grep -rlaF -e "$PWD" -e "$HOME" "$app" >&2; then
    echo "error: the built app contains paths of this Mac (files above)" >&2
    exit 1
fi
plist="$app/Contents/Info.plist"
got="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist"))"
if [[ "$got" != "$version ($build)" ]]; then
    echo "error: the built app reports version $got, expected $version ($build)" >&2
    exit 1
fi
codesign --verify --deep --strict "$app"

mkdir -p App/dist
zip="App/dist/Tuck-$version-$build$dirty.zip"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"   # ditto keeps the signature intact (zip -r can break it)

echo "Done: $zip ($(du -h "$zip" | cut -f1))"
