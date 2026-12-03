#!/bin/sh
# Builds release archives from the committed code only (git archive HEAD), plus the app's
# artwork from Resources/ (the enclosure picture and the icon, made from G-Technology's
# artwork by tools/fetch-artwork.sh). The artwork ships in the app; it stays out of the
# repository. Nothing else untracked gets in: no firmware, no local settings.
#   tools/release.sh            → build/release/G-RAID-Utility-<version>.zip,
#                                 graidctl-<version>-macos.zip and SHA256SUMS.txt
set -e
cd "$(dirname "$0")/.."
ROOT=$(git rev-parse --show-toplevel)
VERSION=$(sed -n 's/.*CFBundleShortVersionString<\/key><string>\([^<]*\)<.*/\1/p' build.sh)
COMMIT=$(git rev-parse --short HEAD)
if [ -n "$(git status --porcelain -- .)" ]; then
  echo "Note: uncommitted changes in graidctl/ are not in this release (building $COMMIT)."
fi
# build.sh falls back to an ad-hoc signature when this identity is missing. Ad-hoc passes
# `codesign --verify` but changes every build, so Full Disk Access would not survive it.
IDENTITY=$(sed -n 's/^IDENTITY="\(.*\)"/\1/p' build.sh)
if [ -z "$IDENTITY" ]; then
  echo "Refusing to release: build.sh does not name a signing identity."
  exit 1
fi
if ! security find-identity -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
  echo "Refusing to release: signing identity \"$IDENTITY\" is not in the keychain. Ad-hoc signatures are not released."
  exit 1
fi

WORK=$(mktemp -d -t graid-release)
trap 'rm -rf "$WORK"' EXIT
git -C "$ROOT" archive HEAD graidctl | tar -x -C "$WORK"
ARTWORK="AppIcon.icns Img_Device_GRAID.png"
for f in $ARTWORK; do
  [ -e "Resources/$f" ] || { echo "Missing Resources/$f: run tools/fetch-artwork.sh first."; exit 1; }
  cp "Resources/$f" "$WORK/graidctl/Resources/"
done
# GRAIDCTL is forced to the binary just built. A value inherited from the environment would
# test some other graidctl than the one being packaged.
(cd "$WORK/graidctl" && ./build.sh >/dev/null && build/graidctl selftest >/dev/null && unset GRAIDCTL && GRAIDCTL="$(pwd)/build/graidctl" tests/fake_device.sh >/dev/null)
echo "Built and tested $COMMIT (version $VERSION)"

APP="$WORK/graidctl/build/G-RAID Utility.app"
# Only the artwork above may be in the app's resources.
EXTRA=$(ls "$APP/Contents/Resources/" | grep -vxF -e AppIcon.icns -e Img_Device_GRAID.png || true)
if [ -n "$EXTRA" ]; then
  echo "Refusing to package: unexpected resources in the app:"; echo "$EXTRA"; exit 1
fi
codesign --verify --strict "$APP"
# -dvvv is what prints Authority=. -dv does not, so it cannot tell a real identity from a bare signature.
sig=$(codesign -dvvv "$APP" 2>&1) || { echo "Refusing to release: codesign could not describe $APP."; exit 1; }
case "$sig" in
  *Signature=adhoc*)
    echo "Refusing to release: $APP is signed ad-hoc."
    exit 1
    ;;
esac
if ! printf '%s\n' "$sig" | grep -q "Authority=$IDENTITY"; then
  echo "Refusing to release: $APP is not signed by \"$IDENTITY\"."
  printf '%s\n' "$sig"
  exit 1
fi

OUT=build/release
rm -rf "$OUT"; mkdir -p "$OUT"
ditto -c -k --keepParent "$APP" "$OUT/G-RAID-Utility-$VERSION.zip"
mkdir "$WORK/cli" && cp "$WORK/graidctl/build/graidctl" "$WORK/cli/"
ditto -c -k "$WORK/cli" "$OUT/graidctl-$VERSION-macos.zip"
(cd "$OUT" && shasum -a 256 *.zip > SHA256SUMS.txt)
echo "Release files in $(pwd)/$OUT:"
(cd "$OUT" && ls -l && cat SHA256SUMS.txt)
