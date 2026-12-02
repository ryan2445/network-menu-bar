#!/bin/bash
set -euo pipefail

APP_NAME="Network Menu Bar"
BUNDLE_NAME="Network Menu Bar.app"
EXECUTABLE_NAME="network-menu-bar"

MAKE_DMG=false
VERSION=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dmg)
      MAKE_DMG=true
      if [ "${2:-}" != "" ] && [[ "${2:-}" != --* ]]; then
        VERSION="$2"
        shift
      fi
      ;;
    --version)
      if [ "${2:-}" = "" ]; then
        echo "Error: --version requires a value." >&2
        exit 1
      fi
      VERSION="$2"
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--version <ver>] [--dmg [<ver>]]" >&2
      exit 1
      ;;
  esac
  shift
done

if [ -z "$VERSION" ]; then
  GIT_TAG="$(git describe --tags --abbrev=0 2>/dev/null || true)"
  VERSION="${GIT_TAG:-1.0.0}"
fi
# Strip leading 'v' if provided
VERSION="${VERSION#v}"

echo "Building release binary (version $VERSION)..."
swift build -c release

echo "Creating app bundle..."
rm -rf "$BUNDLE_NAME"
mkdir -p "$BUNDLE_NAME/Contents/MacOS"
mkdir -p "$BUNDLE_NAME/Contents/Resources"

cp ".build/release/$EXECUTABLE_NAME" "$BUNDLE_NAME/Contents/MacOS/"
cp Info.plist "$BUNDLE_NAME/Contents/"

echo "Stamping bundle version ($VERSION)..."
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$BUNDLE_NAME/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$BUNDLE_NAME/Contents/Info.plist"

echo "Signing app bundle (ad-hoc)..."
codesign --force --deep --sign - "$BUNDLE_NAME"

echo "Verifying code signature..."
codesign --verify --deep --strict "$BUNDLE_NAME"

echo "Done! App bundle created: $BUNDLE_NAME (v$VERSION)"
echo ""
echo "To install, run:"
echo "  cp -r \"$BUNDLE_NAME\" /Applications/"
echo ""
echo "Then launch from /Applications or Spotlight."

if [ "$MAKE_DMG" = true ]; then
  echo ""
  echo "Generating DMG distribution..."
  ./scripts/create-dmg.sh "$VERSION"
fi
