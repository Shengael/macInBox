#!/bin/bash
set -euo pipefail

orig_dir="$PWD"
cd "$(dirname "$0")/.."
project_dir="$PWD"

version=""
build_number=""
universal=0
zip_path=""
install_app=0
no_open=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || { echo "Missing value for --version" >&2; exit 2; }
            version="$2"
            shift 2
            ;;
        --build-number)
            [[ $# -ge 2 ]] || { echo "Missing value for --build-number" >&2; exit 2; }
            build_number="$2"
            shift 2
            ;;
        --universal)
            universal=1
            shift
            ;;
        --zip)
            [[ $# -ge 2 ]] || { echo "Missing value for --zip" >&2; exit 2; }
            zip_path="$2"
            shift 2
            ;;
        --install)
            install_app=1
            shift
            ;;
        --no-open)
            no_open=1
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

bin_dir="$project_dir/.build/standalone"
mkdir -p "$bin_dir"

plist_path="$bin_dir/Info.plist"
cp Info.plist "$plist_path"
if [[ -n "$version" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$plist_path"
fi
if [[ -n "$build_number" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build_number" "$plist_path"
fi

# The package also opens in Xcode. Use the same native compiler for the local bundle.
sdk=$(xcrun --sdk macosx --show-sdk-path)
if [[ "$universal" -eq 1 ]]; then
    for arch in arm64 x86_64; do
        xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library \
            -sdk "$sdk" -target "${arch}-apple-macosx14.0" \
            -module-cache-path "$bin_dir/cache" \
            Sources/MacInBox/*.swift -o "$bin_dir/MacInBox-${arch}"
    done
    /usr/bin/lipo -create "$bin_dir/MacInBox-arm64" "$bin_dir/MacInBox-x86_64" -output "$bin_dir/MacInBox"
else
    xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library \
        -sdk "$sdk" -target "$(uname -m)-apple-macosx14.0" \
        -module-cache-path "$bin_dir/cache" \
        Sources/MacInBox/*.swift -o "$bin_dir/MacInBox"
fi

mkdir -p dist
app="$project_dir/dist/MacInBox.app"
sign_identity="${MACINBOX_SIGN_IDENTITY:--}"
if ! ( [[ -f "$app/Contents/MacOS/MacInBox" ]] &&
    cmp -s "$plist_path" "$app/Contents/Info.plist" &&
    cmp -s "$bin_dir/MacInBox" "$project_dir/.build/last-packaged-binary" &&
    [[ "$sign_identity" == "$(cat "$project_dir/.build/last-sign-identity" 2>/dev/null || true)" ]] &&
    codesign --verify --strict "$app" ); then
    stage=$(mktemp -d "$project_dir/dist/.build.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    mkdir -p "$stage/MacInBox.app/Contents/MacOS"
    cp "$plist_path" "$stage/MacInBox.app/Contents/Info.plist"
    cp "$bin_dir/MacInBox" "$stage/MacInBox.app/Contents/MacOS/MacInBox"
    codesign --force --sign "$sign_identity" --timestamp=none "$stage/MacInBox.app"
    codesign --verify --strict "$stage/MacInBox.app"
    if [[ -d "$app" ]]; then
        mv "$app" "$stage/previous.app"
    fi
    if ! mv "$stage/MacInBox.app" "$app"; then
        if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$app"; fi
        exit 1
    fi
    cp "$bin_dir/MacInBox" "$project_dir/.build/last-packaged-binary"
    printf '%s\n' "$sign_identity" > "$project_dir/.build/last-sign-identity"
    rm -rf "$stage"
    trap - EXIT
fi

if [[ -n "$zip_path" ]]; then
    if [[ "$zip_path" != /* ]]; then
        zip_path="$orig_dir/$zip_path"
    fi
    mkdir -p "$(dirname "$zip_path")"
    rm -f "$zip_path"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$zip_path"
fi

if [[ "$install_app" -eq 1 ]]; then
    install_dir="${MACINBOX_INSTALL_DIR:-/Applications}"
    target_app="$install_dir/MacInBox.app"
    mkdir -p "$install_dir"
    if pids=$(pgrep -fx "$target_app/Contents/MacOS/MacInBox" 2>/dev/null); then
        for pid in $pids; do
            kill -TERM "$pid" 2>/dev/null || true
        done
        for _ in $(seq 1 100); do
            if ! pgrep -fx "$target_app/Contents/MacOS/MacInBox" >/dev/null 2>&1; then
                break
            fi
            sleep 0.1
        done
    fi
    install_stage=$(mktemp -d "$install_dir/.MacInBox.install.XXXXXX")
    install_backup=""
    cleanup_install() {
        if [[ -n "$install_backup" && -d "$install_backup" && ! -e "$target_app" ]]; then
            mv "$install_backup" "$target_app" || true
        fi
        rm -rf "$install_stage"
    }
    trap cleanup_install EXIT
    /usr/bin/ditto "$app" "$install_stage/MacInBox.app"
    codesign --verify --strict "$install_stage/MacInBox.app"
    if [[ -e "$target_app" ]]; then
        install_backup="$install_dir/.MacInBox.backup.$$.app"
        rm -rf "$install_backup"
        mv "$target_app" "$install_backup"
    fi
    mv "$install_stage/MacInBox.app" "$target_app"
    if [[ -n "$install_backup" && -d "$install_backup" ]]; then
        rm -rf "$install_backup"
        install_backup=""
    fi
    rm -rf "$install_stage"
    trap - EXIT
    printf '%s\n' "$target_app"
    if [[ "$no_open" -eq 0 ]]; then
        open "$target_app"
    fi
else
    printf '%s\n' "$app"
fi
