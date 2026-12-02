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
- `APPLE_ID`: Apple ID for `notarytool`
- `APPLE_TEAM_ID`: Apple Developer team ID (`85R85ZNGEX`)
- `APPLE_APP_SPECIFIC_PASSWORD`: app-specific password for notarization
- `HOMEBREW_TAP_TOKEN`: token with contents write access to `Abdo-codes/homebrew-tap`

Configure this repository variable on `Abdo-codes/DiskSage`:

- `HOMEBREW_TAP_REPOSITORY`: `Abdo-codes/homebrew-tap`

If `HOMEBREW_TAP_REPOSITORY` or `HOMEBREW_TAP_TOKEN` is missing, the release
workflow still publishes the ZIP, checksum, and cask to the GitHub Release and
skips pushing to the tap.

## Release flow

1. Ensure `VERSION` and `project.yml` (`MARKETING_VERSION`) match the release version.
2. Tag and push:

   ```sh
   git tag v<version>
   git push origin v<version>
   ```

3. The `Release` workflow publishes `DiskSage-<version>.zip`,
   `DiskSage-<version>.zip.sha256`, and `disksage.rb`, and updates
   `Casks/disksage.rb` in `Abdo-codes/homebrew-tap`.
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
