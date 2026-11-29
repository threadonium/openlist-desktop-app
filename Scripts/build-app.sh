#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
mode="${1:-release}"
case "$mode" in
    debug|release) ;;
    *) printf 'Usage: %s [debug|release]\n' "$0" >&2; exit 2 ;;
esac

mkdir -p .build/clang-cache .build/swiftpm-cache .build/swiftpm-config .build/swiftpm-security
export CLANG_MODULE_CACHE_PATH="$root/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
swift_flags=(--build-system native --disable-sandbox --cache-path .build/swiftpm-cache --config-path .build/swiftpm-config
    --security-path .build/swiftpm-security --configuration "$mode")
swift build "${swift_flags[@]}"
build="$(swift build "${swift_flags[@]}" --show-bin-path)"
sparkle="$(find "$root/.build/artifacts" -path '*/macos-arm64_x86_64/Sparkle.framework' -print -quit)"
if [[ ! -d "$sparkle" ]]; then
    printf '%s\n' 'Sparkle.framework is missing from the Swift package artifacts.' >&2
    exit 1
fi
mkdir -p "$root/dist"
staging="$(mktemp -d "$root/dist/.openlist-build.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/OpenList Mac.app"
contents="$bundle/Contents"
mkdir -p "$contents/MacOS" "$contents/Library/LaunchAgents" "$contents/Resources" "$contents/Frameworks"
install -m 755 "$build/OpenListMac" "$build/OpenListAgent" "$contents/MacOS/"
ditto "$sparkle" "$contents/Frameworks/Sparkle.framework"
install -m 644 "$(dirname "$sparkle")/../../LICENSE" "$contents/Resources/Sparkle-LICENSE.txt"
install -m 644 Packaging/Info.plist "$contents/Info.plist"
ditto Packaging/en.lproj "$contents/Resources/en.lproj"
install -m 644 Packaging/local.openlist.mac.background*.plist "$contents/Library/LaunchAgents/"
swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" Packaging/make-icon.swift "$contents/Resources/OpenListMac.icns"

identity="${OPENLIST_MAC_SIGN_IDENTITY:--}"
codesign --force --sign "$identity" --identifier local.openlist.mac.background "$contents/MacOS/OpenListAgent"
agent_digest="$(shasum -a 256 "$contents/MacOS/OpenListAgent" | awk '{ print $1 }')"
app_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$contents/Info.plist")"
[[ "$app_build" =~ ^[1-9][0-9]*$ && "$app_build" -ge 9 ]]
# Use a new launchd label for each release. Retain prior plists for SMAppService.unregister().
for ((build_number = 9; build_number <= app_build; build_number++)); do
    agent_label="local.openlist.mac.background.build-$build_number"
    agent_plist="$contents/Library/LaunchAgents/$agent_label.plist"
    cp Packaging/local.openlist.mac.background.mounts.plist "$agent_plist"
    /usr/libexec/PlistBuddy \
        -c "Set :Label $agent_label" \
        -c 'Add :ProgramArguments array' \
        -c 'Add :ProgramArguments:0 string Contents/MacOS/OpenListAgent' \
        -c "Add :ProgramArguments:1 string --registration-id=$agent_digest" \
        "$agent_plist"
done
plutil -lint "$contents/Info.plist" "$contents/Library/LaunchAgents/"*.plist
codesign --force --sign "$identity" "$bundle"
codesign --verify --deep --strict "$bundle"

output="$root/dist/OpenList Mac.app"
if [[ -e "$output" ]]; then rm -rf "$output"; fi
mv "$bundle" "$output"
printf '%s\n' "$output"
