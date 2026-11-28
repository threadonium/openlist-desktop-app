#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

version=v4.2.10
go_command="${OPENLIST_GO:-go}"
command -v "$go_command" >/dev/null
mkdir -p .build dist
workspace="$(mktemp -d "$PWD/.build/openlist-backend.XXXXXXXX")"
trap '/bin/rm -r "$workspace"' EXIT

backend="$workspace/backend.tar.gz"
frontend="$workspace/frontend.tar.gz"
curl -fsSL "https://codeload.github.com/OpenListTeam/OpenList/tar.gz/refs/tags/$version" -o "$backend"
curl -fsSL "https://github.com/OpenListTeam/OpenList-Frontend/releases/download/$version/openlist-frontend-dist-$version.tar.gz" -o "$frontend"
printf '%s  %s\n' \
    4e45a675ee4719a98038a64f0f2095bd82146bb7342466f42d2407f5d3e701f7 "$backend" \
    4e137046ef350ca847bff145824ed2ffe9948a05c39a6e269b80c69eb13fc636 "$frontend" | shasum -a 256 -c

tar -xzf "$backend" -C "$workspace"
source="$workspace/OpenList-${version#v}"
mkdir -p "$source/public/dist"
tar -xzf "$frontend" -C "$source/public/dist"
repo="$PWD"
cd "$source"
/usr/bin/patch -p1 -i "$repo/Patches/openlist-v4.2.10-compatibility.patch"
"$go_command" test -tags jsoniter ./drivers/lanzou ./server/webdav
module=github.com/OpenListTeam/OpenList/v4/internal/conf
"$go_command" build -trimpath -tags jsoniter \
    -ldflags "-w -s -X $module.Version=$version-patched.2 -X $module.WebVersion=$version" \
    -o "$repo/dist/openlist-patched" .
printf '%s\n' "$repo/dist/openlist-patched"
