#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: Scripts/package-release.sh [version]

Builds a universal DiskSage release bundle (optionally signed and notarized),
creates dist/DiskSage-<version>.zip + .sha256, and renders dist/Casks/disksage.rb.
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -gt 1 ]]; then
  usage >&2
  exit 64
fi

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$project_dir"

repo_version=$(tr -d '[:space:]' < "$project_dir/VERSION")
if [[ ! "$repo_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'error: invalid VERSION: %s\n' "$repo_version" >&2
  exit 65
fi

version=${1:-$repo_version}
if [[ "$version" != "$repo_version" && "${ALLOW_VERSION_MISMATCH:-0}" != "1" ]]; then
  printf 'error: release version %s does not match VERSION %s\n' "$version" "$repo_version" >&2
  exit 65
fi

universal=${UNIVERSAL:-1}
sign_identity=${CODE_SIGN_IDENTITY:-}
if [[ "${NOTARIZE:-0}" == "1" && -z "$sign_identity" ]]; then
  sign_identity="Developer ID Application"
fi

UNIVERSAL="$universal" CODE_SIGN_IDENTITY="${sign_identity:--}" \
  "$project_dir/Scripts/build-app.sh" release

app_path="$project_dir/.build/release/DiskSage.app"
if [[ ! -d "$app_path" ]]; then
  printf 'error: expected app bundle at %s\n' "$app_path" >&2
  exit 66
fi

dist_root="$project_dir/dist"
zip_name="DiskSage-$version.zip"
zip_path="$dist_root/$zip_name"
sha_path="$zip_path.sha256"
notary_zip_path="$project_dir/.build/release/DiskSage-notary.zip"
cask_path="$dist_root/Casks/disksage.rb"

mkdir -p "$dist_root/Casks"
rm -f "$zip_path" "$sha_path" "$notary_zip_path" "$cask_path"

if [[ "${NOTARIZE:-0}" == "1" ]]; then
  : "${APPLE_ID:?APPLE_ID is required when NOTARIZE=1}"
  : "${APPLE_TEAM_ID:?APPLE_TEAM_ID is required when NOTARIZE=1}"
  : "${APPLE_APP_SPECIFIC_PASSWORD:?APPLE_APP_SPECIFIC_PASSWORD is required when NOTARIZE=1}"

  ditto -c -k --keepParent "$app_path" "$notary_zip_path"
  trap 'rm -f "$notary_zip_path"' EXIT
  xcrun notarytool submit "$notary_zip_path" \
    --apple-id "$APPLE_ID" \
    --team-id "$APPLE_TEAM_ID" \
    --password "$APPLE_APP_SPECIFIC_PASSWORD" \
    --wait
  rm -f "$notary_zip_path"
  xcrun stapler staple "$app_path"
  xcrun stapler validate "$app_path"
  spctl --assess --type execute --verbose "$app_path"
fi

ditto -c -k --keepParent "$app_path" "$zip_path"
(cd "$dist_root" && shasum -a 256 "$zip_name" > "$zip_name.sha256")
sha256=$(awk '{ print $1 }' "$sha_path")

"$project_dir/Scripts/render-homebrew-cask.sh" "$version" "$sha256" "$cask_path"

cat <<SUMMARY
Release package ready:
  App:    $app_path
  Zip:    $zip_path
  SHA256: $sha256
  Cask:   $cask_path
SUMMARY
