#!/bin/sh
# Builds and signs build/CleanerFiles.app and writes its path to bundle.env next to it. Signed with a real identity by
# default, because ad hoc signing makes macOS forget privacy permissions on every rebuild. A debug bundle signed ad hoc,
# and no other, is built without the check of XPC peers (docs/security.md section 13.1). Environment:
#   BUNDLE_CONFIG=debug            bundle the debug products (default: release)
#   CODESIGN_IDENTITY=<identity>   default "Apple Development"; "-" signs ad hoc
#   PROVISIONING_PROFILE=<file>    embed this profile and sign the app with the entitlement for its keychain items. Without
#                                  it the app cannot store a password. A development profile names devices: never commit it.
#   BUNDLE_APP=<output .app>  BUILD_FLAGS=<swift build flags>  SIGN_FLAGS=<codesign flags>
set -eu
cd "$(dirname "$0")/.."
CONFIG="${BUNDLE_CONFIG:-release}"
IDENTITY="${CODESIGN_IDENTITY:-Apple Development}"
# Not plain APP: it is removed with rm -rf below, and a stray APP in the environment must not pick the path.
APP="${BUNDLE_APP:-build/CleanerFiles.app}"
BUILD_FLAGS="${BUILD_FLAGS:-}"
SIGN_FLAGS="${SIGN_FLAGS:-}"
PROFILE="${PROVISIONING_PROFILE:-}"
case "$APP" in ?*.app) ;; *) echo "BUNDLE_APP must name an .app, because it is replaced" >&2; exit 2 ;; esac
case "$CONFIG" in debug | release) ;; *) echo "BUNDLE_CONFIG must be debug or release" >&2; exit 2 ;; esac
if [ -n "$PROFILE" ]; then
    if [ "$IDENTITY" = "-" ]; then echo "PROVISIONING_PROFILE needs a real identity" >&2; exit 2; fi
    if [ ! -f "$PROFILE" ]; then echo "PROVISIONING_PROFILE is not a file: $PROFILE" >&2; exit 2; fi
fi

# XPC refuses every peer that is signed ad hoc, so without this flag such a bundle could not reach its own engine.
# Package.swift reads it. An inherited value never counts.
unset CFM_ADHOC_PEERS
if [ "$CONFIG" = debug ] && [ "$IDENTITY" = "-" ]; then
    export CFM_ADHOC_PEERS=1
fi

# EngineProbe, the client of the XPC tests, is in debug bundles only. It is next to the app's executable, because
# launchd does not find the engine for a process in Contents/Helpers (docs/adr/0001).
PROBE=
if [ "$CONFIG" = debug ]; then PROBE=EngineProbe; fi

for product in CleanerFiles CleanerFilesEngine cfm-askpass $PROBE; do
    # shellcheck disable=SC2086
    swift build -c "$CONFIG" --product "$product" $BUILD_FLAGS
done
# shellcheck disable=SC2086
BIN="$(swift build -c "$CONFIG" $BUILD_FLAGS --show-bin-path)"

ENGINE="$APP/Contents/XPCServices/CleanerFilesEngine.xpc"
# With the old bundle.env, so that after a failure it does not name a bundle that is not finished.
rm -rf "$APP" "$(dirname "$APP")/bundle.env"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers" "$ENGINE/Contents/MacOS"
cp scripts/Info.plist "$APP/Contents/Info.plist"
cp scripts/Engine-Info.plist "$ENGINE/Contents/Info.plist"
# The engine has the version of the app (docs/adr/0019).
for key in CFBundleShortVersionString CFBundleVersion; do
    plutil -replace "$key" -string "$(plutil -extract "$key" raw scripts/Info.plist)" "$ENGINE/Contents/Info.plist"
done
cp design/icon/AppIcon.icns "$APP/Contents/Resources/"
# MIT asks for its text in every copy.
cp .build/checkouts/SwiftTerm/LICENSE "$APP/Contents/Resources/SwiftTerm-LICENCE.txt"
# Where Bundle.module of each module looks. The build folder may also have the one of the tests.
for resources in "$BIN"/*.bundle; do
    case "$resources" in */CleanerFiles_TestSupport.bundle | */\*.bundle) ;; *) cp -R "$resources" "$APP/Contents/Resources/" ;; esac
done
cp "$BIN/CleanerFiles" "$APP/Contents/MacOS/"
cp "$BIN/CleanerFilesEngine" "$ENGINE/Contents/MacOS/"
cp "$BIN/cfm-askpass" "$APP/Contents/Helpers/"
if [ -n "$PROBE" ]; then cp "$BIN/$PROBE" "$APP/Contents/MacOS/"; fi
if [ "$CONFIG" = release ]; then
    # Local symbols are only for debugging; the dSYM next to the build keeps them.
    strip -x "$APP/Contents/MacOS/CleanerFiles" "$ENGINE/Contents/MacOS/CleanerFilesEngine" \
        "$APP/Contents/Helpers/cfm-askpass"
fi

# Code built with the flag contains its name. grep exits with 1 when it finds nothing; any other failure ends the script.
MARKED="$(LC_ALL=C grep -rlaF CFM_ADHOC_PEERS "$APP")" || [ $? -eq 1 ]
if [ -z "${CFM_ADHOC_PEERS:-}" ] && [ -n "$MARKED" ]; then
    echo "Built with CFM_ADHOC_PEERS, which only a debug bundle signed ad hoc may be:" >&2
    echo "$MARKED" >&2
    rm -rf "$APP"
    exit 1
fi

# Inside-out, each item with its own entitlements; the app last. --deep would give them all the same ones.
sign() {
    # shellcheck disable=SC2086
    codesign --force --sign "$IDENTITY" $SIGN_FLAGS --entitlements "scripts/Entitlements/$1.entitlements" "$2"
}
sign cfm-askpass "$APP/Contents/Helpers/cfm-askpass"
if [ -n "$PROBE" ]; then sign "$PROBE" "$APP/Contents/MacOS/$PROBE"; fi
sign CleanerFilesEngine "$ENGINE"
if [ -n "$PROFILE" ]; then
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
    sign CleanerFiles-profile "$APP"
else
    sign CleanerFiles "$APP"
fi
codesign --verify --strict --deep "$APP"

APP="$(cd "$APP" && pwd)"
echo "CFM_APP_BUNDLE=$APP" > "$(dirname "$APP")/bundle.env"
echo "Built $APP"
