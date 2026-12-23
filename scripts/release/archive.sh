#!/bin/bash

# Archives the app without a signing certificate, so that a CI runner needs none.
#
# Usage: ./scripts/release/archive.sh <version> <build> <output.xcarchive>
#
# The version numbers are passed as build settings and the project file is left alone.
# A normal archive needs a development certificate, and a fresh runner would create a new one on
# every run. An unsigned archive avoids that but drops the entitlements, and -exportArchive takes
# them from the archive: the app would ship without iCloud. Hence the ad-hoc signature at the end.
# The distribution signature is applied later by `xcodebuild -exportArchive`.

set -euo pipefail

version=$1
build=$2
archive=$3
root=$(cd "$(dirname "$0")/../.." && pwd)

xcodebuild archive \
    -project "$root/PiecesOfPaper.xcodeproj" \
    -scheme PiecesOfPaper \
    -destination 'generic/platform=iOS' \
    -archivePath "$archive" \
    MARKETING_VERSION="$version" \
    CURRENT_PROJECT_VERSION="$build" \
    CODE_SIGNING_ALLOWED=NO

app="$archive/Products/Applications/Pieces of Paper.app"

for bundle in "$app" "$app"/PlugIns/*.appex; do
    actual=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' -c 'Print CFBundleVersion' \
        "$bundle/Info.plist" | paste -sd ' ' -)
    if [ "$actual" != "$version $build" ]; then
        echo "error: $(basename "$bundle") is $actual, expected $version $build" >&2
        exit 1
    fi
done

# Nested code first: signing the app seals its extensions
for bundle in "$app"/PlugIns/*.appex; do
    codesign --force --sign - --generate-entitlement-der "$bundle"
done
codesign --force --sign - --generate-entitlement-der \
    --entitlements "$root/PiecesOfPaper/PiecesOfPaper.entitlements" "$app"
codesign --verify --deep --strict "$app"
