#!/usr/bin/env bash
#
# Build a sideload-ready IPA.
#
# By default this produces an *unsigned* IPA — the format AltStore, SideStore and
# Sideloadly expect, because they re-sign it with your own Apple ID on your machine.
# Nothing here needs a developer account or your credentials.
#
#   ./scripts/build-ipa.sh              # unsigned (recommended for sideloading)
#   ./scripts/build-ipa.sh --signed     # sign with a local Apple Development identity
#                                       # (needs a provisioning profile for your device)
#   ./scripts/build-ipa.sh --version-only  # prepare the next version before a separate release build
#
# Each update advances both the patch version and build number in project.yml.
# The public version appears in Settings → About and the account panel footer.
# Pin either number instead:
#   MARKETING_VERSION=0.2.0 BUILD_NUMBER=7 ./scripts/build-ipa.sh
#
# Output: build/AppleSky-<version>-<build>.ipa — the filename is read back out of the
# built binary, so it always matches what Settings → About reports inside the app.
set -euo pipefail

cd "$(dirname "$0")/.."

SIGNED=0
VERSION_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --signed) SIGNED=1 ;;
    --bump)   ;; # Backwards compatible. Every release now bumps the patch.
    --version-only) VERSION_ONLY=1 ;;
    *) echo "error: unknown option $arg (expected --signed, --bump or --version-only)" >&2; exit 2 ;;
  esac
done

BUILD_DIR="build"

command -v xcodegen >/dev/null || { echo "error: xcodegen not found (brew install xcodegen)" >&2; exit 1; }

# --- Version bump -----------------------------------------------------------------
# Written back into project.yml so the number sticks: the next build carries on from
# here, and git shows you what shipped.
read_setting() { awk -F'"' "/^ +$1:/ {print \$2; exit}" project.yml; }
write_setting() { /usr/bin/sed -i '' -E "s/^( +$1: )\"[^\"]*\"/\1\"$2\"/" project.yml; }

CURRENT_VERSION=$(read_setting MARKETING_VERSION)
CURRENT_BUILD=$(read_setting CURRENT_PROJECT_VERSION)

NEW_VERSION="${MARKETING_VERSION:-$CURRENT_VERSION}"
if [[ -z "${MARKETING_VERSION:-}" ]]; then
  IFS=. read -r major minor patch <<<"$CURRENT_VERSION"
  NEW_VERSION="$major.$minor.$((patch + 1))"
fi
NEW_BUILD="${BUILD_NUMBER:-$((CURRENT_BUILD + 1))}"

[[ "$NEW_VERSION" != "$CURRENT_VERSION" ]] && write_setting MARKETING_VERSION "$NEW_VERSION"
[[ "$NEW_BUILD" != "$CURRENT_BUILD" ]] && write_setting CURRENT_PROJECT_VERSION "$NEW_BUILD"
echo "==> Version $CURRENT_VERSION ($CURRENT_BUILD) -> $NEW_VERSION ($NEW_BUILD)"

if [[ $VERSION_ONLY -eq 1 ]]; then exit 0; fi

echo "==> Generating Xcode project"
xcodegen generate --quiet

# Keep the latest archive (including dSYMs) at its usual path. Only replace
# that generated artifact, never the discovery catalog or previous IPAs.
mkdir -p "$BUILD_DIR"
STAGE=$(mktemp -d "$BUILD_DIR/.ipa.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
ARCHIVE="$BUILD_DIR/AppleSky.xcarchive"
rm -rf "$ARCHIVE"

echo "==> Archiving (Release, device arm64)"
SIGN_FLAGS=()
if [[ $SIGNED -eq 0 ]]; then
  SIGN_FLAGS=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" CODE_SIGN_ENTITLEMENTS="")
fi

VERSION_FLAGS=(MARKETING_VERSION="$NEW_VERSION" CURRENT_PROJECT_VERSION="$NEW_BUILD")

xcodebuild archive \
  -project AppleSky.xcodeproj \
  -scheme AppleSky \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" \
  -quiet \
  ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} ${VERSION_FLAGS[@]+"${VERSION_FLAGS[@]}"}

APP="$ARCHIVE/Products/Applications/AppleSky.app"
[[ -d "$APP" ]] || { echo "error: archive did not produce AppleSky.app" >&2; exit 1; }

# Read the version back out of the built app so the filename can never disagree with it.
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Info.plist")
MIN_OS=$(/usr/libexec/PlistBuddy -c "Print :MinimumOSVersion" "$APP/Info.plist")
IPA="$BUILD_DIR/AppleSky-$VERSION-$BUILD.ipa"

echo "==> Packaging IPA"
mkdir "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
(cd "$STAGE" && zip -qry package.ipa Payload)
mv "$STAGE/package.ipa" "$IPA"

echo
echo "Built $IPA"
echo "  version:      $VERSION (build $BUILD)   <- matches Settings > About in the app"
echo "  requires:     iOS $MIN_OS or later"
echo "  signed:       $([[ $SIGNED -eq 1 ]] && echo yes || echo 'no — re-signed by your sideload tool')"
echo "  size:         $(du -h "$IPA" | cut -f1)"
