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
asc_key_temp=""
verify_dir=""

cleanup() {
  rm -f "$notary_zip_path"
  if [[ -n "$asc_key_temp" ]]; then
    rm -f "$asc_key_temp"
  fi
  if [[ -n "$verify_dir" ]]; then
    rm -rf "$verify_dir"
  fi
}
trap cleanup EXIT

mkdir -p "$dist_root/Casks"
rm -f "$zip_path" "$sha_path" "$notary_zip_path" "$cask_path"

if [[ "${NOTARIZE:-0}" == "1" ]]; then
  ditto -c -k --norsrc --noextattr --keepParent "$app_path" "$notary_zip_path"

  if [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" && ( -n "${ASC_PRIVATE_KEY_PATH:-}" || -n "${ASC_PRIVATE_KEY_P8:-}" ) ]]; then
    if [[ -n "${ASC_PRIVATE_KEY_PATH:-}" ]]; then
      api_key_path="$ASC_PRIVATE_KEY_PATH"
    else
      asc_key_temp=$(mktemp "${TMPDIR:-/tmp}/disksage-asc-key-XXXXXX.p8")
      chmod 600 "$asc_key_temp"
      if [[ "$ASC_PRIVATE_KEY_P8" == *"BEGIN PRIVATE KEY"* ]]; then
        printf '%s\n' "$ASC_PRIVATE_KEY_P8" > "$asc_key_temp"
      else
        printf '%s' "$ASC_PRIVATE_KEY_P8" | tr -d '[:space:]' | base64 -D -o "$asc_key_temp"
      fi
      api_key_path="$asc_key_temp"
    fi

    if [[ ! -f "$api_key_path" ]]; then
      printf 'error: ASC private key not found at %s\n' "$api_key_path" >&2
      exit 67
    fi

    xcrun notarytool submit "$notary_zip_path" \
      --key "$api_key_path" \
      --key-id "$ASC_KEY_ID" \
      --issuer "$ASC_ISSUER_ID" \
      --wait
  else
    : "${APPLE_ID:?APPLE_ID (or ASC_KEY_ID/ASC_ISSUER_ID/ASC_PRIVATE_KEY_P8) is required when NOTARIZE=1}"
    : "${APPLE_TEAM_ID:?APPLE_TEAM_ID is required when NOTARIZE=1}"
    : "${APPLE_APP_SPECIFIC_PASSWORD:?APPLE_APP_SPECIFIC_PASSWORD is required when NOTARIZE=1}"

    xcrun notarytool submit "$notary_zip_path" \
      --apple-id "$APPLE_ID" \
      --team-id "$APPLE_TEAM_ID" \
      --password "$APPLE_APP_SPECIFIC_PASSWORD" \
      --wait
  fi

  rm -f "$notary_zip_path"
  xcrun stapler staple "$app_path"
  xcrun stapler validate "$app_path"
  spctl --assess --type execute --verbose "$app_path"
fi

ditto -c -k --norsrc --noextattr --keepParent "$app_path" "$zip_path"
(cd "$dist_root" && shasum -a 256 "$zip_name" > "$zip_name.sha256")
sha256=$(awk '{ print $1 }' "$sha_path")

"$project_dir/Scripts/render-homebrew-cask.sh" "$version" "$sha256" "$cask_path"

(cd "$dist_root" && shasum -a 256 -c "$zip_name.sha256")
ruby -c "$cask_path"

verify_dir=$(mktemp -d "${TMPDIR:-/tmp}/disksage-verify-XXXXXX")
unzip -q "$zip_path" -d "$verify_dir"
codesign --verify --deep --strict --verbose=2 "$verify_dir/DiskSage.app"
if [[ "${NOTARIZE:-0}" == "1" ]]; then
  xcrun stapler validate "$verify_dir/DiskSage.app"
  spctl --assess --type execute --verbose "$verify_dir/DiskSage.app"
fi

cat <<SUMMARY
Release package ready:
  App:    $app_path
  Zip:    $zip_path
  SHA256: $sha256
  Cask:   $cask_path
SUMMARY
