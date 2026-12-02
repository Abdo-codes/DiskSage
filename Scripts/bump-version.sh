#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: Scripts/bump-version.sh <version> [build-number]

Updates VERSION and project.yml (MARKETING_VERSION and optional CURRENT_PROJECT_VERSION).
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -lt 1 || $# -gt 2 ]]; then
  usage >&2
  exit 64
fi

version=$1
build_number=${2:-}

if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'error: version must look like 0.3.1, got %s\n' "$version" >&2
  exit 64
fi

if [[ -n "$build_number" && ! "$build_number" =~ ^[0-9]+$ ]]; then
  printf 'error: build-number must be an integer, got %s\n' "$build_number" >&2
  exit 64
fi

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
version_file="$project_dir/VERSION"
project_file="$project_dir/project.yml"

if [[ ! -f "$version_file" || ! -f "$project_file" ]]; then
  printf 'error: expected VERSION and project.yml in %s\n' "$project_dir" >&2
  exit 66
fi

python3 - "$project_file" "$version" "$build_number" <<'PY'
import pathlib
import re
import sys

project_path = pathlib.Path(sys.argv[1])
version = sys.argv[2]
build_number = sys.argv[3]

content = project_path.read_text(encoding="utf-8")

content, marketing_count = re.subn(
    r'^([ \t]*MARKETING_VERSION:\s*)"[^"]*"([ \t]*)$',
    rf'\g<1>"{version}"\g<2>',
    content,
    flags=re.MULTILINE,
)
if marketing_count != 1:
    sys.stderr.write(
        f"error: expected 1 MARKETING_VERSION entry in {project_path}, found {marketing_count}\n"
    )
    sys.exit(65)

if build_number:
    content, build_count = re.subn(
        r'^([ \t]*CURRENT_PROJECT_VERSION:\s*)"[^"]*"([ \t]*)$',
        rf'\g<1>"{build_number}"\g<2>',
        content,
        flags=re.MULTILINE,
    )
    if build_count != 1:
        sys.stderr.write(
            f"error: expected 1 CURRENT_PROJECT_VERSION entry in {project_path}, found {build_count}\n"
        )
        sys.exit(65)

project_path.write_text(content, encoding="utf-8")
PY

printf '%s\n' "$version" > "$version_file"

if ! grep -q "MARKETING_VERSION: \"$version\"" "$project_file"; then
  printf 'error: failed to verify MARKETING_VERSION in %s\n' "$project_file" >&2
  exit 65
fi

if [[ -n "$build_number" ]] && ! grep -q "CURRENT_PROJECT_VERSION: \"$build_number\"" "$project_file"; then
  printf 'error: failed to verify CURRENT_PROJECT_VERSION in %s\n' "$project_file" >&2
  exit 65
fi

if [[ -n "$build_number" ]]; then
  printf 'Updated DiskSage version to %s (build %s)\n' "$version" "$build_number"
else
  printf 'Updated DiskSage version to %s\n' "$version"
fi
