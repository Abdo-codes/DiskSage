#!/usr/bin/env bash

set -euo pipefail

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
configuration=${1:-release}

case "$configuration" in
  debug|release) ;;
  *) printf 'Usage: %s [debug|release]\n' "$0" >&2; exit 64 ;;
esac

version=$(tr -d '[:space:]' < "$project_dir/VERSION")
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'Invalid VERSION: %s\n' "$version" >&2
  exit 65
fi

cd "$project_dir"
build_flags=(-c "$configuration")
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  build_flags+=(--arch arm64 --arch x86_64)
fi

swift build "${build_flags[@]}"

binary_path=$(swift build "${build_flags[@]}" --show-bin-path)/DiskSage
app_path="$project_dir/.build/$configuration/DiskSage.app"
contents_path="$app_path/Contents"

rm -rf "$app_path"
mkdir -p "$contents_path/MacOS" "$contents_path/Resources"
cp "$binary_path" "$contents_path/MacOS/DiskSage"

# SwiftPM dependencies locate their resource bundles through Bundle.main.resourceURL.
shopt -s nullglob
for resource_bundle in "$(dirname -- "$binary_path")"/*.bundle; do
  ditto "$resource_bundle" "$contents_path/Resources/$(basename -- "$resource_bundle")"
done

"$project_dir/Scripts/build-icon.sh" "$contents_path/Resources/AppIcon.icns" "$contents_path/Resources"

sed "s/__VERSION__/$version/g" "$project_dir/Resources/Info.plist.template" > "$contents_path/Info.plist"
if [[ -f "$contents_path/Resources/Assets.car" ]]; then
  /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "$contents_path/Info.plist" >/dev/null
fi
plutil -lint "$contents_path/Info.plist" >/dev/null

sign_identity=${CODE_SIGN_IDENTITY:--}
if [[ "$sign_identity" == "-" ]]; then
  codesign --force --deep --sign - "$app_path"
else
  codesign --force --options runtime --timestamp --sign "$sign_identity" "$contents_path/MacOS/DiskSage"
  codesign --force --options runtime --timestamp --sign "$sign_identity" "$app_path"
  codesign --verify --deep --strict --verbose=2 "$app_path"
fi

printf 'Built %s\n' "$app_path"
