#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

app="${1:?Usage: scripts/package-update.sh /path/to/Still.app /path/to/output-directory}"
output_dir="${2:?Specify an output directory}"
identity="${STILL_SIGN_IDENTITY:-}"
if [[ -z "$identity" && -f .still-signing-identity ]]; then
    identity="$(cat .still-signing-identity)"
fi
[[ -n "$identity" && "$identity" != "-" ]] || { echo "Still release signing identity is required." >&2; exit 1; }
requirement="$(cat scripts/release-signing.requirement)"
image_requirement="$(sed 's/^identifier "ai\.still\.context" /identifier "ai.still.context.update-image" /' scripts/release-signing.requirement)"
/usr/bin/codesign --verify --deep --strict -R "=$requirement" "$app"
arch="$(/usr/bin/lipo -archs "$app/Contents/MacOS/Still")"
case "$arch" in
    arm64|x86_64) ;;
    *) echo "Build one Still architecture per update asset." >&2; exit 1 ;;
esac
mkdir -p "$output_dir"
output="$output_dir/Still-$arch.dmg"
[[ ! -e "$output" ]] || { echo "Update asset already exists at $output." >&2; exit 1; }
stage="$(mktemp -d "$output_dir/.still-image.XXXXXX")"
trap 'rm -r "$stage"' EXIT
mkdir "$stage/payload"
/usr/bin/ditto "$app" "$stage/payload/Still.app"
/usr/bin/hdiutil create -quiet -srcfolder "$stage/payload" -volname Still -format UDZO "$stage/Still.dmg"
/usr/bin/codesign --sign "$identity" --identifier ai.still.context.update-image "$stage/Still.dmg"
/usr/bin/codesign --verify --strict -R "=$image_requirement" "$stage/Still.dmg"
mv "$stage/Still.dmg" "$output"
printf 'Built and verified %s\n' "$output"
