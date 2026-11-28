#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

generator="$(find "$PWD/.build/artifacts" -path '*/Sparkle/bin/generate_appcast' -print -quit)"
if [[ ! -x "$generator" ]]; then
    printf '%s\n' 'Build the app before generating the Sparkle feed.' >&2
    exit 1
fi

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Packaging/Info.plist)"
repository="${GITHUB_REPOSITORY:-threadonium/openlist-desktop-app}"
release="https://github.com/$repository/releases/tag/v$version"
downloads="https://github.com/$repository/releases/download/v$version/"
staging="$(mktemp -d "$PWD/dist/.appcast.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
cp "dist/OpenList-Mac-$version-arm64.zip" "$staging/"

arguments=(--download-url-prefix "$downloads" --link "$release" --maximum-deltas 0 -o "$staging/appcast.xml" "$staging")
if [[ -n "${OPENLIST_SPARKLE_KEY:-}" ]]; then
    printf '%s\n' "$OPENLIST_SPARKLE_KEY" | env -u OPENLIST_SPARKLE_KEY "$generator" --ed-key-file - "${arguments[@]}"
elif [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    printf '%s\n' 'The release workflow needs the OPENLIST_SPARKLE_KEY secret.' >&2
    exit 1
else
    "$generator" --account threadonium/openlist-desktop-app "${arguments[@]}"
fi
[[ -s "$staging/appcast.xml" ]]
mv "$staging/appcast.xml" dist/appcast.xml
