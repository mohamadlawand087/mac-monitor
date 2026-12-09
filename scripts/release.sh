#!/usr/bin/env bash
# Build, sign, notarize and package Mac Monitor, then render the Homebrew cask.
#
# Usage:  TEAM_ID=ABCDE12345 GITHUB_REPO=owner/mac-monitor scripts/release.sh 0.1.0
# Env:    TEAM_ID (required), GITHUB_REPO (required),
#         NOTARY_PROFILE (default macmonitor-notary)
# Build number (CURRENT_PROJECT_VERSION): "X.Y.Z" -> X*10000 + Y*100 + Z
#         (monotonically increasing while Y and Z stay below 100).
set -euo pipefail

STEP="startup"
trap 'echo "release.sh FAILED during step: ${STEP}" >&2' ERR

die() { echo "error: $*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-macmonitor-notary}"

# ---- Preflight (nothing is built until all of these pass) -------------------
STEP="preflight"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || die "version must look like 1.2.3 (got '${VERSION}'). Usage: scripts/release.sh <version>"
[[ -n "${TEAM_ID:-}" ]] || die "TEAM_ID is not set (your 10-character Apple Team ID)"
[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] \
  || die "TEAM_ID must be 10 uppercase letters/digits (got '${TEAM_ID}')"
[[ -n "${GITHUB_REPO:-}" ]] || die "GITHUB_REPO is not set (e.g. owner/mac-monitor)"
[[ "$GITHUB_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] \
  || die "GITHUB_REPO must look like owner/name using only letters, digits, '.', '_' or '-' (got '${GITHUB_REPO}')"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

command -v xcodegen >/dev/null 2>&1 || die "xcodegen not found (brew install xcodegen)"
xcrun --find notarytool >/dev/null 2>&1 || die "xcrun notarytool not available (check DEVELOPER_DIR=${DEVELOPER_DIR})"
xcrun --find stapler >/dev/null 2>&1 || die "xcrun stapler not available (check DEVELOPER_DIR=${DEVELOPER_DIR})"

IDENTITIES="$(security find-identity -v -p codesigning)"
[[ "$IDENTITIES" =~ Developer\ ID\ Application:.*\(${TEAM_ID}\) ]] \
  || die "Developer ID Application certificate not found for team ${TEAM_ID}. Create one in Xcode > Settings > Accounts > Manage Certificates, or the Apple developer portal."

if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  cat >&2 <<MSG
error: notarytool keychain profile '${NOTARY_PROFILE}' is missing or invalid. Run once:

  xcrun notarytool store-credentials "${NOTARY_PROFILE}" \\
    --apple-id "<apple-id-email>" --team-id "${TEAM_ID}" --password "<app-specific-password>"
MSG
  exit 1
fi

IFS=. read -r MAJOR MINOR PATCH <<<"$VERSION"
BUILD_NUMBER=$(( 10#$MAJOR * 10000 + 10#$MINOR * 100 + 10#$PATCH ))

# ---- Paths -------------------------------------------------------------------
WORK="$ROOT/build/release"
DIST="$ROOT/dist"
ARCHIVE="$WORK/MacMonitor.xcarchive"
EXPORT_DIR="$WORK/export"
APP="$EXPORT_DIR/MacMonitor.app"
ZIP="$DIST/MacMonitor-${VERSION}.zip"
cd "$ROOT"
rm -rf "$WORK" "$DIST"
mkdir -p "$WORK" "$DIST"

# ---- Build -------------------------------------------------------------------
STEP="xcodegen generate"
xcodegen generate

STEP="xcodebuild archive"
xcodebuild archive \
  -project MacMonitor.xcodeproj -scheme MacMonitor -configuration Release \
  -archivePath "$ARCHIVE" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
  DEVELOPMENT_TEAM="$TEAM_ID" OTHER_CODE_SIGN_FLAGS="--timestamp"

STEP="prepare ExportOptions"
EXPORT_PLIST="$WORK/ExportOptions.plist"
cp "$ROOT/ExportOptions.plist" "$EXPORT_PLIST"
/usr/libexec/PlistBuddy -c "Add :teamID string $TEAM_ID" "$EXPORT_PLIST"

STEP="xcodebuild -exportArchive"
xcodebuild -exportArchive -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$EXPORT_PLIST" -exportPath "$EXPORT_DIR"

STEP="codesign verify"
codesign --verify --deep --strict --verbose=2 "$APP"
SIGN_INFO="$(codesign -dvv "$APP" 2>&1)"
[[ "$SIGN_INFO" =~ flags=[^$'\n']*runtime ]] || die "hardened runtime flag missing from signed app"
[[ "$SIGN_INFO" == *"Timestamp="* ]] || die "secure timestamp missing from signed app"

# ---- Notarize ----------------------------------------------------------------
STEP="zip for notarization"
SUBMIT_ZIP="$WORK/MacMonitor-submit.zip"
ditto -c -k --keepParent "$APP" "$SUBMIT_ZIP"

STEP="notarytool submit"
xcrun notarytool submit "$SUBMIT_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait

STEP="stapler staple"
xcrun stapler staple "$APP"

STEP="final zip"
ditto -c -k --keepParent "$APP" "$ZIP"

STEP="spctl assess"
SPCTL_OUT="$(spctl -a -vv -t exec "$APP" 2>&1 || true)"
echo "$SPCTL_OUT"
grep -q "source=Notarized Developer ID" <<<"$SPCTL_OUT" \
  || die "Gatekeeper assessment did not report 'source=Notarized Developer ID'"

# ---- Cask --------------------------------------------------------------------
STEP="sha256"
SHA256="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
echo "sha256: $SHA256"

STEP="render cask"
TEMPLATE="$ROOT/packaging/mac-monitor.rb.template"
CASK="$DIST/mac-monitor.rb"
RENDERED="$(<"$TEMPLATE")"
RENDERED="${RENDERED//'{{VERSION}}'/$VERSION}"
RENDERED="${RENDERED//'{{SHA256}}'/$SHA256}"
RENDERED="${RENDERED//'{{GITHUB_REPO}}'/$GITHUB_REPO}"
printf '%s\n' "$RENDERED" >"$CASK"
! grep -q '{{' "$CASK" || die "unrendered placeholder left in $CASK"

STEP="done"
echo
echo "Release artifacts:"
echo "  $ZIP"
echo "  $CASK"
echo "Next: gh release create v${VERSION} '$ZIP' --repo '$GITHUB_REPO', then copy the cask into the tap."
