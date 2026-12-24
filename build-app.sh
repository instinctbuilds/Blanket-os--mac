#!/bin/bash
# build-app.sh - compile Blanket OS.app from the sources beside this script.
#
#   ./build-app.sh --out /some/dir
#
# Needs Apple's Command Line Tools (clang) and nothing else: no Xcode project,
# no package manager, no network. The system image is not part of this app, so
# nothing here looks for one.

set -euo pipefail

OUT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT="$2"; shift 2 ;;
        *) echo "build-app: unknown argument $1" >&2; exit 2 ;;
    esac
done
if [ -z "$OUT" ]; then
    echo "build-app: --out is required" >&2
    exit 2
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"

APP_NAME="Blanket OS"
APP="$OUT/$APP_NAME.app"

echo "== build-app: sources in $HERE"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
CLANG="$(xcrun --sdk macosx -f clang)"
echo "== build-app: clang $CLANG"
echo "== build-app: sdk $SDK"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "UpdateConfig.plist" "$APP/Contents/Resources/UpdateConfig.plist"

set -x
"$CLANG" -fobjc-arc -O2 -g -arch arm64 -mmacosx-version-min=13.0 -isysroot "$SDK" \
    -Wall -Wextra -Wno-unused-parameter \
    -framework Cocoa -framework Hypervisor \
    -o "$APP/Contents/MacOS/BlanketOS" \
    Sources/main.m Sources/BOVM.m Sources/BOUpdater.m
set +x

echo "== build-app: signing ad-hoc with the hypervisor entitlement"
codesign --force --sign - --entitlements "BlanketOS.entitlements" --timestamp=none "$APP"
codesign --verify --strict --verbose=2 "$APP"

echo "== build-app: entitlement actually in the signature:"
codesign -d --entitlements :- "$APP" 2>/dev/null | tee "$OUT/entitlements-check.plist" >&2
if ! grep -q "com.apple.security.hypervisor" "$OUT/entitlements-check.plist"; then
    echo "build-app: the signature does not carry com.apple.security.hypervisor" >&2
    exit 5
fi

echo "== build-app: built $APP"
