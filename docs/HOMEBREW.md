# Homebrew Distribution

DiskSage is distributed directly through the `Abdo-codes/tap` Homebrew tap,
backed by a Developer ID signed and notarized GitHub Release archive.

The release workflow builds a universal (`arm64` + `x86_64`) `DiskSage.app`,
notarizes and staples it, publishes `DiskSage-<version>.zip`, `.sha256`, and
`disksage.rb` to the GitHub Release, and updates `Casks/disksage.rb` in
`Abdo-codes/homebrew-tap`.

## User install

```sh
brew install --cask Abdo-codes/tap/disksage
```

Or tap the repository first:

```sh
brew tap Abdo-codes/tap
brew install --cask disksage
```

Installing the cask places `DiskSage.app` in `/Applications` and links the
read-only `disksage` CLI binary on your `PATH`.

## Published locations

- Tap repository: <https://github.com/Abdo-codes/homebrew-tap>
- Cask path: <https://github.com/Abdo-codes/homebrew-tap/blob/main/Casks/disksage.rb>
- GitHub Releases: <https://github.com/Abdo-codes/DiskSage/releases>

## Maintainer automation

The public tap repository is `Abdo-codes/homebrew-tap`, which Homebrew users
install from as `Abdo-codes/tap`.

The `Release` GitHub Actions workflow expects these secrets on
`Abdo-codes/DiskSage`:

- `MACOS_CERTIFICATE_P12`: base64-encoded Developer ID Application `.p12`
- `MACOS_CERTIFICATE_PASSWORD`: password for the `.p12`
- Notarization credentials (either Apple ID or App Store Connect API key):
  - Apple ID mode: `APPLE_ID`, `APPLE_TEAM_ID` (`85R85ZNGEX`), and `APPLE_APP_SPECIFIC_PASSWORD`
  - API key mode: `ASC_KEY_ID`, `ASC_ISSUER_ID`, and `ASC_PRIVATE_KEY_P8`
- Tap push access (either SSH deploy key or PAT):
  - `HOMEBREW_TAP_DEPLOY_KEY`: write-scoped SSH deploy key for `Abdo-codes/homebrew-tap` (preferred)
  - `HOMEBREW_TAP_TOKEN`: optional fallback token with contents write access to `Abdo-codes/homebrew-tap`

Configure this repository variable on `Abdo-codes/DiskSage`:

- `HOMEBREW_TAP_REPOSITORY`: `Abdo-codes/homebrew-tap`

If `HOMEBREW_TAP_REPOSITORY` or both tap auth secrets (`HOMEBREW_TAP_DEPLOY_KEY`
and `HOMEBREW_TAP_TOKEN`) are missing, the release workflow still publishes the
ZIP, checksum, and cask to the GitHub Release and skips pushing to the tap.

## Release flow

1. Bump `VERSION` and `project.yml` (`MARKETING_VERSION`, optional `CURRENT_PROJECT_VERSION`):

   ```sh
   ./Scripts/bump-version.sh <version> [build-number]
   ```

2. Merge the release prep PR to `main`, then tag and push:

   ```sh
   git tag v<version> origin/main
   git push origin v<version>
   ```

3. The `Release` workflow publishes `DiskSage-<version>.zip`,
   `DiskSage-<version>.zip.sha256`, and `disksage.rb`, and updates
   `Casks/disksage.rb` in `Abdo-codes/homebrew-tap`. You can also verify signing,
   notarization, and tap authentication without publishing via
   `gh workflow run release.yml -f dry_run=true`.
4. Verify the tap:

   ```sh
   brew fetch --cask Abdo-codes/tap/disksage
   ```

## Local dry run

Build a universal ad-hoc archive and cask locally under `dist/`:

```sh
./Scripts/package-release.sh
```

Or build only the current host architecture:

```sh
UNIVERSAL=0 ./Scripts/package-release.sh
```

Ad-hoc dry-run packages are only for validating local bundling; Homebrew users
receive the Developer ID signed and notarized package produced by CI.
