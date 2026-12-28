#!/bin/sh
# Builds and signs build/CleanerFiles.app and writes its path to build/bundle.env. Signed with a real identity by
# default, because ad hoc signing makes macOS forget privacy permissions on every rebuild. Environment:
#   BUNDLE_CONFIG=debug            bundle the debug products (default: release)
#   CODESIGN_IDENTITY=<identity>   default "Apple Development"; "-" signs ad hoc
#   BUNDLE_APP=<output .app>  BUILD_FLAGS=<swift build flags>  SIGN_FLAGS=<codesign flags>
set -eu
cd "$(dirname "$0")/.."
CONFIG="${BUNDLE_CONFIG:-release}"
IDENTITY="${CODESIGN_IDENTITY:-Apple Development}"
# Not plain APP: it is removed with rm -rf below, and a stray APP in the environment must not pick the path.
APP="${BUNDLE_APP:-build/CleanerFiles.app}"
BUILD_FLAGS="${BUILD_FLAGS:-}"
SIGN_FLAGS="${SIGN_FLAGS:-}"
case "$APP" in ?*.app) ;; *) echo "BUNDLE_APP must name an .app, because it is replaced" >&2; exit 2 ;; esac
case "$CONFIG" in debug | release) ;; *) echo "BUNDLE_CONFIG must be debug or release" >&2; exit 2 ;; esac

# EngineProbe, the client of the XPC tests, is in debug bundles only.
HELPERS=cfm-askpass
if [ "$CONFIG" = debug ]; then HELPERS="$HELPERS EngineProbe"; fi

for product in CleanerFiles CleanerFilesEngine $HELPERS; do
    # shellcheck disable=SC2086
    swift build -c "$CONFIG" --product "$product" $BUILD_FLAGS
done
# shellcheck disable=SC2086
BIN="$(swift build -c "$CONFIG" $BUILD_FLAGS --show-bin-path)"

ENGINE="$APP/Contents/XPCServices/CleanerFilesEngine.xpc"
rm -rf "$APP"
mkdir -p build "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers" "$ENGINE/Contents/MacOS"
cp scripts/Info.plist "$APP/Contents/Info.plist"
cp scripts/Engine-Info.plist "$ENGINE/Contents/Info.plist"
cp design/icon/AppIcon.icns "$APP/Contents/Resources/"
cp "$BIN/CleanerFiles" "$APP/Contents/MacOS/"
cp "$BIN/CleanerFilesEngine" "$ENGINE/Contents/MacOS/"
for helper in $HELPERS; do cp "$BIN/$helper" "$APP/Contents/Helpers/"; done
if [ "$CONFIG" = release ]; then
    # Local symbols are only for debugging; the dSYM next to the build keeps them.
    strip -x "$APP/Contents/MacOS/CleanerFiles" "$ENGINE/Contents/MacOS/CleanerFilesEngine" \
        "$APP/Contents/Helpers/cfm-askpass"
fi

# Inside-out, each item with its own entitlements; the app last. --deep would give them all the same ones.
sign() {
    # shellcheck disable=SC2086
    codesign --force --sign "$IDENTITY" $SIGN_FLAGS --entitlements "scripts/Entitlements/$1.entitlements" "$2"
}
for helper in $HELPERS; do sign "$helper" "$APP/Contents/Helpers/$helper"; done
sign CleanerFilesEngine "$ENGINE"
sign CleanerFiles "$APP"
codesign --verify --strict --deep "$APP"

APP="$(cd "$APP" && pwd)"
echo "CFM_APP_BUNDLE=$APP" > build/bundle.env
echo "Built $APP"
