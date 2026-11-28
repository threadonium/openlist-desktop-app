#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../dist"

bundle="OpenList Mac.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
archive="OpenList-Mac-$version-arm64.zip"

codesign --verify --deep --strict "$bundle"
for executable in OpenListMac OpenListAgent; do
    [[ "$(lipo -archs "$bundle/Contents/MacOS/$executable")" = arm64 ]]
done

staging="$(mktemp -d "$PWD/.release.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
ditto -c -k --norsrc --keepParent "$bundle" "$staging/$archive"
(
    cd "$staging"
    unzip -tq "$archive"
    shasum -a 256 "$archive" > "$archive.sha256"
)
mv "$staging/$archive" "$staging/$archive.sha256" .
