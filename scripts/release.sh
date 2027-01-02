#!/bin/zsh
# Builds a signed, notarised CleanerFiles.dmg and CleanerFiles.zip in build/release/ and verifies them.
# Usage: PROVISIONING_PROFILE=<file> scripts/release.sh [--no-notarize]
# A full release needs a clean working tree at the tag v<version>, and the Developer ID profile of the app, which
# scripts/bundle.sh embeds. Notarising sends the app to Apple.
# --no-notarize is a local rehearsal: it sends nothing, asks for no tag and no profile, and signs ad hoc when the
# Developer ID identity is missing. CODESIGN_IDENTITY overrides the identity (- for ad hoc).
# The certificate and the credentials for notarisation are in the login keychain: docs/RELEASING.md.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "release.sh: $1" >&2; exit 1; }

case "$#:${1:-}" in
  0:) notarize=1 ;;
  1:--no-notarize) notarize= ;;
  *) echo "usage: scripts/release.sh [--no-notarize]" >&2; exit 2 ;;
esac

KEYCHAIN_PROFILE=cshot-notary
OUT=build/release
APP=$OUT/CleanerFiles.app
# The certificate "Developer ID Application: Cristoffer Crusell (W6GD3S4634)". By its SHA-1, because a renewed
# certificate has the same name, and the provisioning profile holds only this one.
ID=${CODESIGN_IDENTITY:-F1B3CD5996567676568C4520343B907513AF8293}
profile=${PROVISIONING_PROFILE:-}
version=$(plutil -extract CFBundleShortVersionString raw scripts/Info.plist)
# Compiled into cfm-askpass, so bundle.sh cannot set it.
for key in CFBundleShortVersionString CFBundleVersion; do
  [[ $(plutil -extract $key raw scripts/Askpass-Info.plist) == $(plutil -extract $key raw scripts/Info.plist) ]] \
    || fail "$key differs in scripts/Askpass-Info.plist and scripts/Info.plist"
done

if [[ -n $notarize ]]; then
  [[ -z $(git status --porcelain) ]] || fail "the working tree has changes that are not committed"
  tags=$(git tag --points-at HEAD)
  [[ $'\n'$tags$'\n' == *$'\n'"v$version"$'\n'* ]] || fail "this commit does not have the tag v$version"
  [[ $ID != - ]] || fail "a release cannot be signed ad hoc"
  [[ -n $profile ]] || fail "PROVISIONING_PROFILE is not set: the app could not store a password"
fi
if [[ $ID != - ]]; then
  identities=$(security find-identity -v -p codesigning)
  if [[ $identities != *"$ID"* ]]; then
    [[ -z $notarize ]] || fail "no signing identity $ID in the keychain"
    echo "No signing identity $ID; signing ad hoc for this rehearsal"
    ID=-
  fi
fi
sign_flags="-o runtime --timestamp"
if [[ $ID == - ]]; then
  sign_flags=
  # bundle.sh takes a profile only with a real identity.
  profile=
fi
if [[ -n $profile ]]; then
  # macOS ends an app at launch whose profile is for another app or certificate, and nothing before that reports it. A
  # development profile names the Macs of the team, and would end up in a public download.
  plist=$(security cms -D -i "$profile")
  field() { plutil -extract "$1" raw -o - - <<< "$plist" 2>/dev/null || true; }
  [[ $(field ProvisionsAllDevices) == true ]] || fail "the provisioning profile is not one for Developer ID"
  [[ $(field 'Entitlements.com\.apple\.application-identifier') == W6GD3S4634.org.crusell.cleanerfiles ]] \
    || fail "the provisioning profile is for another app"
  certificate=$(field DeveloperCertificates.0 | base64 -D | shasum | cut -d ' ' -f 1)
  [[ $(grep -F "$ID" <<< "$identities") == *"${certificate:u}"* ]] \
    || fail "the provisioning profile is for another certificate"
fi

rm -rf $OUT
mkdir -p $OUT
# BoringSSL compiles the paths of its source files in, and with them the name of the user who builds.
BUNDLE_CONFIG=release BUNDLE_APP=$APP CODESIGN_IDENTITY=$ID PROVISIONING_PROFILE=$profile \
  BUILD_FLAGS="-Xcc -fmacro-prefix-map=$PWD/=" SIGN_FLAGS=$sign_flags scripts/bundle.sh

# The checks that need no notarisation come before anything is sent.
executables=(
  $APP/Contents/Helpers/cfm-askpass
  $APP/Contents/XPCServices/CleanerFilesEngine.xpc/Contents/MacOS/CleanerFilesEngine
  $APP/Contents/MacOS/CleanerFiles
)
check_app() {
  local item entitlements
  # Fails for every executable that is not on the list, EngineProbe of a debug bundle excepted.
  scripts/check-entitlements "$1"
  [[ ! -e $1/Contents/MacOS/EngineProbe ]] || fail "EngineProbe is in the app"
  for item in "${executables[@]/#$APP/$1}"; do
    codesign --verify --strict "$item"
    entitlements=$(codesign -d --entitlements - --xml "$item" 2>/dev/null)
    [[ $entitlements != *get-task-allow* ]] || fail "get-task-allow in $item"
    # The flag that drops the check of XPC peers (docs/security.md section 13.1).
    if LC_ALL=C grep -qaF CFM_ADHOC_PEERS "$item"; then fail "built with CFM_ADHOC_PEERS: $item"; fi
    [[ $(lipo -archs "$item") == arm64 ]] || fail "not for arm64 only: $item"
  done
  if LC_ALL=C grep -rqaF "$HOME/" "$1"; then fail "a path of this Mac is in $1"; fi
  codesign --verify --strict --deep "$1"
  [[ $(plutil -extract LSMinimumSystemVersion raw "$1/Contents/Info.plist") == 27.0 ]] || fail "not for macOS 27.0"
}
check_app $APP

submit() {
  # notarytool also ends with 0 when Apple refuses the file.
  local answer
  answer=$(xcrun notarytool submit "$1" --keychain-profile $KEYCHAIN_PROFILE --wait) || { echo "$answer"; return 1; }
  echo "$answer"
  [[ $answer == *"status: Accepted"* ]] || fail "Apple did not accept $1"
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [[ -n $notarize ]]; then
  ditto -c -k --keepParent $APP "$work/upload.zip"
  submit "$work/upload.zip"
  xcrun stapler staple $APP
fi

zip=$OUT/CleanerFiles-$version.zip
dmg=$OUT/CleanerFiles-$version.dmg
ditto -c -k --keepParent $APP $zip

# HFS+ with its "open this folder" flag set, so that a double-click in Finder opens the window with the app and the
# Applications shortcut. bless --openfolder does not work on Apple silicon, so the flag (finderInfo[2] in the volume
# header, at byte 1112 of an image without a partition map) is set to the root folder (id 2) directly.
mkdir "$work/stage"
ditto $APP "$work/stage/CleanerFiles.app"
ln -s /Applications "$work/stage/Applications"
hdiutil create -quiet -volname CleanerFiles -srcfolder "$work/stage" -fs HFS+ -layout NONE -format UDRW "$work/rw.dmg"
[[ $(dd if="$work/rw.dmg" bs=1 skip=1024 count=2 status=none) == "H+" ]] || fail "the disk image has no HFS+ header"
printf '\x00\x00\x00\x02' | dd of="$work/rw.dmg" bs=1 seek=1112 conv=notrunc status=none
hdiutil convert -quiet "$work/rw.dmg" -format UDZO -o $dmg
dmg_flags=(--identifier org.crusell.cleanerfiles.dmg)
[[ $ID == - ]] || dmg_flags+=(--timestamp)
codesign --sign $ID $dmg_flags $dmg
if [[ -n $notarize ]]; then
  submit $dmg
  xcrun stapler staple $dmg
fi

# What a user gets: the app out of the zip, and the disk image.
ditto -x -k $zip "$work/unpacked"
check_app "$work/unpacked/CleanerFiles.app"
codesign --verify --strict $dmg
hdiutil verify -quiet $dmg
if [[ -n $notarize ]]; then
  xcrun stapler validate "$work/unpacked/CleanerFiles.app"
  spctl -a -vv "$work/unpacked/CleanerFiles.app"
  xcrun stapler validate $dmg
  spctl -a -vv -t install $dmg
fi

# Names that stay the same, for github.com/crusell/cleanerfiles/releases/latest/download/CleanerFiles.dmg.
cp $dmg $OUT/CleanerFiles.dmg
cp $zip $OUT/CleanerFiles.zip
ls -lh $OUT
[[ -n $notarize ]] || echo "A rehearsal: not notarised, so do not publish these files."
