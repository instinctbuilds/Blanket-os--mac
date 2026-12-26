#!/bin/bash
# build-app.sh - compile Blanket OS.app from the sources beside this script.
#
#   ./build-app.sh --out /some/dir
#   ./build-app.sh --out /some/dir --image /path/to/blanket-os.ados
#
# Needs Apple's Command Line Tools (clang) and nothing else: no Xcode project,
# no package manager, no network.
#
# With --image the given system image is copied into Contents/Resources as
# blanket-os.ados BEFORE the signature is made, so it is part of the sealed
# bundle and the app boots it on first launch with nothing to drag. Without
# --image the app is built exactly as before and asks for an image on first
# run. The image is never compiled in and never committed here.

set -euo pipefail

OUT=""
IMAGE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT="$2"; shift 2 ;;
        --image) IMAGE="$2"; shift 2 ;;
        *) echo "build-app: unknown argument $1" >&2; exit 2 ;;
    esac
done
if [ -z "$OUT" ]; then
    echo "build-app: --out is required" >&2
    exit 2
fi
if [ -n "$IMAGE" ] && [ ! -f "$IMAGE" ]; then
    echo "build-app: --image: no such file: $IMAGE" >&2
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

# THE APP'S OWN VERSION, STAMPED FROM THE BUILD RATHER THAN LEFT AT 1841.
# Two artefacts that report the same version cannot be told apart by Finder, by
# System, or by anything that ever compares them. The number comes from the
# build (the workflow passes the run number and the commit), and it is written
# before codesign because the bundle's Info.plist is inside the seal.
if [ -n "${BLANKET_BUILD_NUMBER:-}" ]; then
    SHORT_VERSION="0.1.${BLANKET_BUILD_NUMBER}"
    if [ -n "${BLANKET_BUILD_COMMIT:-}" ]; then
        SHORT_VERSION="${SHORT_VERSION}-$(printf '%s' "$BLANKET_BUILD_COMMIT" | cut -c1-7)"
    fi
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BLANKET_BUILD_NUMBER}" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${SHORT_VERSION}" "$APP/Contents/Info.plist"
    echo "== build-app: version $SHORT_VERSION (build ${BLANKET_BUILD_NUMBER})"
else
    echo "== build-app: no build number given; the version stays as Info.plist has it"
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "UpdateConfig.plist" "$APP/Contents/Resources/UpdateConfig.plist"

# THE AGENT CONNECTION'S LISTENER. It is the Mac half of the connection: the OS
# dials out from boot, and this is what an agent connects to. It goes inside the
# bundle so the app can start it without anything installed beside it.
mkdir -p "$APP/Contents/Resources/see"
cp "tools/see/see_broker.py" "$APP/Contents/Resources/see/see_broker.py"
echo "== build-app: connection listener $(shasum -a 256 "$APP/Contents/Resources/see/see_broker.py" | cut -d' ' -f1)"

# The default image, if one was handed in. It goes in before codesign so the
# seal covers it; adding it afterwards would break _CodeResources.
if [ -n "$IMAGE" ]; then
    cp "$IMAGE" "$APP/Contents/Resources/blanket-os.ados"
    echo "== build-app: default image $(shasum -a 256 "$APP/Contents/Resources/blanket-os.ados" | cut -d' ' -f1) ($(stat -f%z "$APP/Contents/Resources/blanket-os.ados") bytes)"
else
    echo "== build-app: no default image; the app will ask for one on first run"
fi

set -x
"$CLANG" -fobjc-arc -O2 -g -arch arm64 -mmacosx-version-min=13.0 -isysroot "$SDK" \
    -Wall -Wextra -Wno-unused-parameter \
    -DBLANKET_BUILD_NUMBER=${BLANKET_BUILD_NUMBER:-0} \
    -DBLANKET_BUILD_COMMIT=\"${BLANKET_BUILD_COMMIT:-unknown}\" \
    -framework Cocoa -framework Hypervisor \
    -o "$APP/Contents/MacOS/BlanketOS" \
    Sources/main.m Sources/BOVM.m Sources/BOUpdater.m Sources/BOAppUpdate.m Sources/BOAgentLink.m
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
