#!/bin/bash
# release.sh
# SNAP: Builds, checks, signs, and (optionally) publishes a release
# Created by Sevag Bardakjian
# Copyright © 2026 Sevag Bardakjian
# SPDX-License-Identifier: GPL-3.0-only
# Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md
#
#   scripts/release.sh               build, check, zip, and sign into release/
#   scripts/release.sh --publish     then tag and create the GitHub release
#   --skip-tests                     skip the test run (not recommended)
#
# Before running: bump MARKETING_VERSION (CURRENT_PROJECT_VERSION follows it,
# 1.5.8 -> 10508), date the CHANGELOG entry, update WhatsNew in Updates.swift,
# and write release/RELEASE_NOTES-<version>.md with a {{SHA256}} placeholder
# where the zip's checksum goes. Builds aren't byte-for-byte reproducible, so
# the script fills it in (or replaces an older checksum) each run, and
# --publish uploads that same zip in the same run.
#
# Needs: Xcode, a Developer ID Application certificate in the Keychain (the
# only one there, or the one named by SNAP_SIGNING_IDENTITY), a notarytool
# Keychain profile named SNAP-notary (or the one named by SNAP_NOTARY_PROFILE),
# made once with:
#   xcrun notarytool store-credentials SNAP-notary --apple-id <Apple ID> --team-id <Team ID>
# (it asks for an app-specific password from account.apple.com), the release
# signing key in the Keychain (scripts/sign-release.swift), and an
# authenticated `gh` for --publish.
#
# The app is signed with the Developer ID, the hardened runtime, and Apple's
# secure timestamp. That signature also matters at run time: macOS 27 gives
# the ARP table and the connection list to arp and netstat only when the app
# that starts them is signed this way. (Builds signed to run locally fall
# back to launchd for those; see Shell.runViaLaunchd.)
#
# The desktop widgets (SNAPWidgets.appex, in Contents/PlugIns) are signed
# first, sandboxed, with their own entitlements. Both entitlements files
# name the shared app group with $(TeamIdentifierPrefix), which this script
# fills in from the signing identity's team, so the Team ID never goes
# into the repository.

set -euo pipefail
cd "$(dirname "$0")/.."

PUBLISH=0
TESTS=1
for arg in "$@"; do
  case "$arg" in
    --publish) PUBLISH=1 ;;
    --skip-tests) TESTS=0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

fail() { echo "release: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }

# ---- Version checks -------------------------------------------------------

PBX=SNAP.xcodeproj/project.pbxproj
VERSION=$(grep -o 'MARKETING_VERSION = [0-9.]*;' "$PBX" | grep -v '= 1.0;' | sort -u | sed 's/.*= \(.*\);/\1/')
[ "$(echo "$VERSION" | wc -l | tr -d ' ')" = 1 ] || fail "the app's Debug and Release versions differ: $VERSION"
IFS=. read -r MAJ MIN PAT <<< "$VERSION"
BUILD=$(( MAJ * 10000 + MIN * 100 + ${PAT:-0} ))
grep -q "CURRENT_PROJECT_VERSION = $BUILD;" "$PBX" || fail "set CURRENT_PROJECT_VERSION to $BUILD for $VERSION"
grep -qE "^## \[$VERSION\] - [0-9]{4}-[0-9]{2}-[0-9]{2}" CHANGELOG.md || fail "CHANGELOG.md needs a dated '## [$VERSION] - YYYY-MM-DD' entry"
grep -q "static let version = \"$VERSION\"" SNAP/Updates.swift || fail "update WhatsNew (version and items) in SNAP/Updates.swift"
NOTES="release/RELEASE_NOTES-$VERSION.md"
[ -f "$NOTES" ] || fail "write $NOTES first"
[ -z "$(git status --porcelain)" ] || fail "commit or stash your changes first"
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || fail "release from main"
echo "SNAP $VERSION (build $BUILD) from $(git rev-parse --short HEAD)"

# ---- Tests and build ------------------------------------------------------

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

if [ $TESTS = 1 ]; then
  step "Running tests"
  xcodebuild test -project SNAP.xcodeproj -scheme SNAP -derivedDataPath "$WORK/test" > "$WORK/test.log" 2>&1 \
    || { tail -30 "$WORK/test.log"; fail "tests failed (log above)"; }
  grep -E 'Executed [0-9]+ tests' "$WORK/test.log" | tail -1
fi

step "Building the universal Release app"
xcodebuild -project SNAP.xcodeproj -scheme SNAP -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$WORK/build" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build > "$WORK/build.log" 2>&1 \
  || { tail -30 "$WORK/build.log"; fail "build failed (log above)"; }
APP="$WORK/build/Build/Products/Release/SNAP.app"

step "Signing with Developer ID"
# Use the certificate's SHA-1, not its name, so nothing personal is printed
IDENTITY=${SNAP_SIGNING_IDENTITY:-}
if [ -z "$IDENTITY" ]; then
  IDS=$(security find-identity -v -p codesigning | grep '"Developer ID Application:' || true)
  [ "$(printf '%s' "$IDS" | grep -c .)" = 1 ] \
    || fail "need exactly one valid Developer ID Application certificate in the Keychain, or set SNAP_SIGNING_IDENTITY"
  IDENTITY=$(printf '%s' "$IDS" | awk '{print $2}')
fi
WIDGETS="$APP/Contents/PlugIns/SNAPWidgets.appex"
[ -d "$WIDGETS" ] || fail "the widget extension isn't in SNAP.app/Contents/PlugIns"
# The entitlements files name the app group as
# $(TeamIdentifierPrefix)com.sevagbardakjian.snap, so the Team ID isn't in
# the repository. codesign doesn't expand build settings, so read the
# signing identity's team (by signing a scratch copy of /usr/bin/true) and
# write expanded copies. The Team ID is never printed.
cp /usr/bin/true "$WORK/team-probe"
codesign --force -s "$IDENTITY" "$WORK/team-probe" > "$WORK/sign.log" 2>&1 \
  || { cat "$WORK/sign.log"; fail "codesign failed (if macOS asked for the key, allow it and run again)"; }
TEAM=$(codesign -dvv "$WORK/team-probe" 2>&1 | sed -n 's/^TeamIdentifier=//p')
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || fail "couldn't read the signing identity's team"
GROUP="$TEAM.com.sevagbardakjian.snap"
for f in SNAP/SNAP.entitlements SNAPWidgets/SNAPWidgets.entitlements; do
  grep -qF '$(TeamIdentifierPrefix)com.sevagbardakjian.snap' "$f" || fail "$f doesn't name the app group"
  sed 's/\$(TeamIdentifierPrefix)/'"$TEAM"'./g' "$f" > "$WORK/$(basename "$f")"
  plutil -lint -s "$WORK/$(basename "$f")" || fail "couldn't expand $f"
done
# Sign with the project's entitlements files: re-signing without them drops
# the entitlements Xcode added (1.5.10 shipped with none), and it leaves out
# the get-task-allow (debugging) entitlement Xcode adds to locally signed
# builds. The extension first, then the app that contains it.
codesign --force --options runtime --timestamp --entitlements "$WORK/SNAPWidgets.entitlements" -s "$IDENTITY" "$WIDGETS" > "$WORK/sign.log" 2>&1 \
  || { cat "$WORK/sign.log"; fail "codesign failed on the widget extension"; }
codesign --force --options runtime --timestamp --entitlements "$WORK/SNAP.entitlements" -s "$IDENTITY" "$APP" > "$WORK/sign.log" 2>&1 \
  || { cat "$WORK/sign.log"; fail "codesign failed (if macOS asked for the key, allow it and run again)"; }
for BUNDLE in "$WIDGETS" "$APP"; do
  NAME=$(basename "$BUNDLE")
  SIGNATURE=$(codesign -dvv "$BUNDLE" 2>&1)
  grep -q '^Authority=Developer ID Application:' <<< "$SIGNATURE" || fail "$NAME isn't signed with a Developer ID"
  grep -q 'flags=.*runtime' <<< "$SIGNATURE" || fail "the hardened runtime is off for $NAME"
  grep -q '^Timestamp=' <<< "$SIGNATURE" || fail "the signature of $NAME has no secure timestamp"
  ENTITLEMENTS=$(codesign -d --entitlements - --xml "$BUNDLE" 2>/dev/null)
  if grep -q get-task-allow <<< "$ENTITLEMENTS"; then fail "$NAME has the get-task-allow (debugging) entitlement"; fi
  grep -q "<string>$GROUP</string>" <<< "$ENTITLEMENTS" || fail "$NAME doesn't have the app group entitlement"
  if grep -q TeamIdentifierPrefix <<< "$ENTITLEMENTS"; then fail "$NAME has an unexpanded app group"; fi
done
ENTITLEMENTS=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)
grep -q 'com.apple.security.personal-information.location' <<< "$ENTITLEMENTS" || fail "the Location entitlement is missing"
WIDGET_ENTITLEMENTS=$(codesign -d --entitlements - --xml "$WIDGETS" 2>/dev/null)
grep -A1 'com.apple.security.app-sandbox' <<< "$WIDGET_ENTITLEMENTS" | grep -q '<true/>' || fail "the widget extension isn't sandboxed"
echo "Developer ID, hardened runtime, timestamped (app and widget extension, app group expanded)"

step "Checking the app"
ARCHS=$(lipo -archs "$APP/Contents/MacOS/SNAP")
[[ "$ARCHS" == *arm64* && "$ARCHS" == *x86_64* ]] || fail "not universal: $ARCHS"
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")" = "$VERSION" ] || fail "version mismatch"
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")" = "$BUILD" ] || fail "build number mismatch"
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$WIDGETS/Contents/Info.plist")" = "$VERSION" ] || fail "the widget extension's version doesn't match"
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$WIDGETS/Contents/Info.plist")" = "$BUILD" ] || fail "the widget extension's build number doesn't match"
WARCHS=$(lipo -archs "$WIDGETS/Contents/MacOS/SNAPWidgets")
[[ "$WARCHS" == *arm64* && "$WARCHS" == *x86_64* ]] || fail "the widget extension isn't universal: $WARCHS"
codesign --verify --deep --strict "$APP" || fail "code signature doesn't verify"
for BIN in "$APP/Contents/MacOS/SNAP" "$WIDGETS/Contents/MacOS/SNAPWidgets"; do
  if strings "$BIN" | grep -q "$HOME"; then fail "$(basename "$BIN") contains paths from this Mac"; fi
done
echo "universal ($ARCHS), version $VERSION, build $BUILD, Developer ID signature OK, widget extension OK, no local paths"

# ---- Zip, checksum, signature ---------------------------------------------

step "Notarizing with Apple"
# Apple checks the signed app for malware and issues a ticket; stapling the
# ticket to the app lets Gatekeeper open it without asking, even offline.
# The notarytool credentials live in the Keychain under a profile made once
# with `xcrun notarytool store-credentials` (see the header).
NOTARY_PROFILE=${SNAP_NOTARY_PROFILE:-SNAP-notary}
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" > /dev/null 2>&1 \
  || fail "no notarytool profile named \"$NOTARY_PROFILE\" in the Keychain (run xcrun notarytool store-credentials first)"
ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
xcrun notarytool submit "$WORK/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait \
  --output-format json > "$WORK/notary.json" 2> "$WORK/notary.err" \
  || { cat "$WORK/notary.err"; fail "notarytool couldn't submit the app"; }
NOTARY_STATUS=$(plutil -extract status raw -o - "$WORK/notary.json" 2>/dev/null || echo unknown)
NOTARY_ID=$(plutil -extract id raw -o - "$WORK/notary.json" 2>/dev/null || echo "")
if [ "$NOTARY_STATUS" != "Accepted" ]; then
  [ -n "$NOTARY_ID" ] && xcrun notarytool log "$NOTARY_ID" --keychain-profile "$NOTARY_PROFILE" 2>&1 | tail -40
  fail "Apple didn't notarize the app (status: $NOTARY_STATUS); its log is above"
fi
xcrun stapler staple "$APP" > "$WORK/staple.log" 2>&1 || { cat "$WORK/staple.log"; fail "couldn't staple the ticket to the app"; }
xcrun stapler validate "$APP" > /dev/null 2>&1 || fail "the stapled ticket doesn't validate"
GATEKEEPER=$(spctl -a -vv -t exec "$APP" 2>&1)
grep -q 'source=Notarized Developer ID' <<< "$GATEKEEPER" || { echo "$GATEKEEPER"; fail "Gatekeeper doesn't see the app as notarized"; }
echo "notarized and stapled"

step "Zipping and signing"
mkdir -p release
ZIP="release/SNAP-$VERSION.zip"
rm -f "$ZIP" "$ZIP.sha256" "$ZIP.sig"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
(cd release && shasum -a 256 "SNAP-$VERSION.zip" > "SNAP-$VERSION.zip.sha256")
SHA=$(cut -d' ' -f1 "$ZIP.sha256")
swift scripts/sign-release.swift sign "$ZIP"
swift scripts/sign-release.swift verify "$ZIP" "$ZIP.sig" scripts/release-signing-key.pub
mkdir "$WORK/unzip" && ditto -x -k "$ZIP" "$WORK/unzip"
codesign --verify --deep --strict "$WORK/unzip/SNAP.app" || fail "the unzipped app's signature doesn't verify"
UNZIPPED=$(codesign -dvv "$WORK/unzip/SNAP.app" 2>&1)   # not piped: grep -q would end it early under pipefail
grep -q '^Authority=Developer ID Application:' <<< "$UNZIPPED" || fail "the unzipped app lost its Developer ID signature"
UNZIPPED_WIDGETS=$(codesign -dvv "$WORK/unzip/SNAP.app/Contents/PlugIns/SNAPWidgets.appex" 2>&1)
grep -q '^Authority=Developer ID Application:' <<< "$UNZIPPED_WIDGETS" || fail "the unzipped widget extension lost its Developer ID signature"
xcrun stapler validate "$WORK/unzip/SNAP.app" > /dev/null 2>&1 || fail "the unzipped app lost its notarization ticket"
echo "$ZIP  $(stat -f %z "$ZIP") bytes"
echo "SHA-256 $SHA"

if grep -q '{{SHA256}}' "$NOTES"; then
  sed -i '' "s/{{SHA256}}/$SHA/g" "$NOTES"
elif grep -qE '[0-9a-f]{64}' "$NOTES"; then
  sed -i '' -E "s/[0-9a-f]{64}/$SHA/g" "$NOTES"      # a checksum from an earlier run
else
  fail "add {{SHA256}} to $NOTES where the zip's checksum goes"
fi
echo "Checksum written into $NOTES"

[ $PUBLISH = 1 ] || { echo; echo "Ready. Run again with --publish to tag and create the GitHub release."; exit 0; }

# ---- Publish --------------------------------------------------------------

step "Publishing"
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "push main first (HEAD isn't on GitHub)"
git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null && fail "tag v$VERSION already exists"
TITLE=$(head -1 "$NOTES" | sed -E 's/^\*\*(.*)\*\*.*/\1/; s/\.$//')
read -r -p "Publish SNAP $VERSION to GitHub as the latest release? [y/N] " answer
[ "$answer" = y ] || [ "$answer" = Y ] || fail "not published"
git tag -a "v$VERSION" -m "SNAP $VERSION: $TITLE"
git push origin "v$VERSION"
gh release create "v$VERSION" "$ZIP" "$ZIP.sig" --repo Sevoog/SNAP --title "SNAP $VERSION" \
  --notes-file "$NOTES" --verify-tag --latest
DIGEST=$(gh api "repos/Sevoog/SNAP/releases/tags/v$VERSION" --jq ".assets[] | select(.name == \"SNAP-$VERSION.zip\") | .digest")
[ "$DIGEST" = "sha256:$SHA" ] || fail "GitHub's copy has a different checksum ($DIGEST)"
echo "Published: https://github.com/Sevoog/SNAP/releases/tag/v$VERSION (checksum matches)"
