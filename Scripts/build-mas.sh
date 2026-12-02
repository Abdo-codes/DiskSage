#!/usr/bin/env bash

set -euo pipefail

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
mode=${1:-verify}

case "$mode" in
  verify|test|archive|export) ;;
  *)
    printf 'Usage: %s [verify|test|archive|export]\n' "$0" >&2
    exit 64
    ;;
esac

version=$(tr -d '[:space:]' < "$project_dir/VERSION")
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'Invalid VERSION: %s\n' "$version" >&2
  exit 65
fi

if ! grep -q "MARKETING_VERSION: \"$version\"" "$project_dir/project.yml"; then
  printf 'project.yml MARKETING_VERSION does not match VERSION (%s)\n' "$version" >&2
  exit 66
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  printf 'xcodegen is required to build the Mac App Store target.\n' >&2
  exit 67
fi

cd "$project_dir"
xcodegen generate --spec "$project_dir/project.yml" --project "$project_dir" >/dev/null

derived_data="$project_dir/.build/mas-derived"
archive_path="$project_dir/.build/mas/DiskSage-MAS.xcarchive"
export_dir="$project_dir/.build/mas/export"
common_flags=(
  -project "$project_dir/DiskSage.xcodeproj"
  -scheme DiskSage-MAS
  -derivedDataPath "$derived_data"
  -skipPackagePluginValidation
  -skipMacroValidation
)

run_tests() {
  xcodebuild test "${common_flags[@]}" \
    -destination 'platform=macOS' \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="-"
}

verify_app_bundle() {
  local app_path=$1
  local plist_path="$app_path/Contents/Info.plist"
  local resources_path="$app_path/Contents/Resources"

  [[ -d "$app_path" ]] || { printf 'Missing archived app at %s\n' "$app_path" >&2; exit 70; }
  plutil -lint "$plist_path" >/dev/null

  local bundle_id short_version category encryption lsui
  bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist_path")
  short_version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$plist_path")
  category=$(/usr/libexec/PlistBuddy -c "Print :LSApplicationCategoryType" "$plist_path")
  encryption=$(/usr/libexec/PlistBuddy -c "Print :ITSAppUsesNonExemptEncryption" "$plist_path")
  lsui=$(/usr/libexec/PlistBuddy -c "Print :LSUIElement" "$plist_path")

  [[ "$bundle_id" == "com.abdoeaita.DiskSage" ]] || { printf 'Unexpected bundle id: %s\n' "$bundle_id" >&2; exit 71; }
  [[ "$short_version" == "$version" ]] || { printf 'Unexpected version: %s\n' "$short_version" >&2; exit 72; }
  [[ "$category" == "public.app-category.developer-tools" ]] || { printf 'Unexpected category: %s\n' "$category" >&2; exit 73; }
  [[ "$encryption" == "false" || "$encryption" == "0" ]] || { printf 'Unexpected encryption flag: %s\n' "$encryption" >&2; exit 74; }
  [[ "$lsui" == "true" || "$lsui" == "1" ]] || { printf 'Unexpected LSUIElement: %s\n' "$lsui" >&2; exit 75; }

  if [[ ! -f "$resources_path/Assets.car" && ! -f "$resources_path/AppIcon.icns" ]]; then
    printf 'Missing compiled app icon resources in %s\n' "$resources_path" >&2
    exit 76
  fi

  local entitlements
  entitlements=$(codesign -d --entitlements - --xml "$app_path" 2>/dev/null)
  for required in \
    "com.apple.security.app-sandbox" \
    "com.apple.security.files.user-selected.read-write" \
    "com.apple.security.files.bookmarks.app-scope"; do
    if ! printf '%s\n' "$entitlements" | grep -q "$required"; then
      printf 'Missing required sandbox entitlement: %s\n' "$required" >&2
      exit 77
    fi
  done

  if printf '%s\n' "$entitlements" | grep -qE "temporary-exception|com\.apple\.security\.network"; then
    printf 'Unexpected sandbox exception or network entitlement found:\n%s\n' "$entitlements" >&2
    exit 78
  fi
}

case "$mode" in
  test)
    run_tests
    ;;
  verify)
    run_tests
    rm -rf "$archive_path"
    xcodebuild archive "${common_flags[@]}" \
      -configuration Release \
      -archivePath "$archive_path" \
      CODE_SIGN_STYLE=Manual \
      CODE_SIGN_IDENTITY="-"
    verify_app_bundle "$archive_path/Products/Applications/DiskSage.app"
    printf 'Verified MAS tests, Release archive, Info.plist, icon, and strict App Sandbox entitlements.\n'
    ;;
  archive)
    rm -rf "$archive_path"
    xcodebuild archive "${common_flags[@]}" \
      -configuration Release \
      -archivePath "$archive_path"
    verify_app_bundle "$archive_path/Products/Applications/DiskSage.app"
    printf 'Built signed MAS archive at %s\n' "$archive_path"
    ;;
  export)
    rm -rf "$archive_path" "$export_dir"
    xcodebuild archive "${common_flags[@]}" \
      -configuration Release \
      -archivePath "$archive_path"
    verify_app_bundle "$archive_path/Products/Applications/DiskSage.app"
    xcodebuild -exportArchive \
      -archivePath "$archive_path" \
      -exportPath "$export_dir" \
      -exportOptionsPlist "$project_dir/Resources/ExportOptions-MAS.plist"
    printf 'Exported MAS installer package under %s\n' "$export_dir"
    ;;
esac
