#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: Scripts/render-homebrew-cask.sh <version> <sha256> [output-path]

Renders the Homebrew cask for a DiskSage GitHub Release asset.
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -lt 2 || $# -gt 3 ]]; then
  usage >&2
  exit 64
fi

version=$1
sha256=$2
output_path=${3:-dist/Casks/disksage.rb}

if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+){1,2}([.-][0-9A-Za-z]+)?$ ]]; then
  printf 'error: version must look like 0.3.0, got %s\n' "$version" >&2
  exit 64
fi

if [[ ! "$sha256" =~ ^[0-9a-f]{64}$ ]]; then
  printf 'error: sha256 must be 64 lowercase hex characters\n' >&2
  exit 64
fi

mkdir -p "$(dirname -- "$output_path")"

cat >"$output_path" <<CASK
cask "disksage" do
  version "$version"
  sha256 "$sha256"

  url "https://github.com/Abdo-codes/DiskSage/releases/download/v#{version}/DiskSage-#{version}.zip"
  name "DiskSage"
  desc "Safe macOS menu bar app for reclaiming developer disk space"
  homepage "https://github.com/Abdo-codes/DiskSage"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"

  app "DiskSage.app"
  binary "#{appdir}/DiskSage.app/Contents/MacOS/DiskSage", target: "disksage"

  uninstall quit: "com.abdoeaita.DiskSage"

  zap trash: [
    "~/.config/disksage",
    "~/Library/Application Support/DiskSage",
    "~/Library/Logs/DiskSage",
    "~/Library/Preferences/com.abdoeaita.DiskSage.plist",
  ]
end
CASK

printf 'Wrote %s\n' "$output_path"
