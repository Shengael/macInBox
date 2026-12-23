#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
project_dir="$PWD"
bin_dir="$project_dir/.build/standalone"
mkdir -p "$bin_dir"
# The package also opens in Xcode. Use the same native compiler for the local bundle.
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library \
    -sdk "$sdk" -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$bin_dir/cache" \
    Sources/MacInBox/*.swift -o "$bin_dir/MacInBox"

mkdir -p dist
app="$project_dir/dist/MacInBox.app"
if [[ -f "$app/Contents/MacOS/MacInBox" ]] &&
    cmp -s Info.plist "$app/Contents/Info.plist" &&
    cmp -s "$bin_dir/MacInBox" "$project_dir/.build/last-packaged-binary" &&
    [[ "${MACINBOX_SIGN_IDENTITY:--}" == "$(cat "$project_dir/.build/last-sign-identity" 2>/dev/null || true)" ]] &&
    codesign --verify "$app"; then
    printf '%s\n' "$app"
    exit
fi

stage=$(mktemp -d "$project_dir/dist/.build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/MacInBox.app/Contents/MacOS"
cp Info.plist "$stage/MacInBox.app/Contents/Info.plist"
cp "$bin_dir/MacInBox" "$stage/MacInBox.app/Contents/MacOS/MacInBox"
codesign --force --sign "${MACINBOX_SIGN_IDENTITY:--}" --timestamp=none "$stage/MacInBox.app"
codesign --verify --strict "$stage/MacInBox.app"
if [[ -d "$app" ]]; then
    mv "$app" "$stage/previous.app"
fi
if ! mv "$stage/MacInBox.app" "$app"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$app"; fi
    exit 1
fi
cp "$bin_dir/MacInBox" "$project_dir/.build/last-packaged-binary"
printf '%s\n' "${MACINBOX_SIGN_IDENTITY:--}" > "$project_dir/.build/last-sign-identity"
printf '%s\n' "$app"
