# Distribution — packages, signing, notarisation, updates

Packaging uses the scripts in `scripts/` and the
`.github/workflows/release.yml` workflow.

| Platform | Artifact | Built by |
| --- | --- | --- |
| macOS | `dist/OpenDive-<version>.dmg` + `.dmg.sha256` | `scripts/build_dmg.sh` (release.yml `macos` job) |
| Windows | `dist/OpenDive-<version>-x64.msi` + `.sha256` | WiX 5 on `clients/windows/installer/opendive.wxs` (release.yml `windows` job) |
| Linux | `dist/OpenDive-<version>-x86_64.AppImage` + `.sha256` | `scripts/build_appimage.sh` (release.yml `linux` job) |

The version comes from `app/Info.plist` `CFBundleShortVersionString` (fallback
`python/opendive/__init__.py` `__version__`) — bump it before tagging `vX.Y.Z`.

## Release flow

1. Bump `CFBundleShortVersionString` / `CFBundleVersion` in `app/Info.plist`.
2. `git tag vX.Y.Z && git push origin vX.Y.Z`.
3. `release.yml` creates the GitHub Release (`prepare`), then:
   - **macos** — `scripts/build_app.sh` → `scripts/build_dmg.sh`; if the Apple
     secrets are configured (below) it imports the Developer ID certificate,
     signs with hardened runtime, runs `scripts/notarize.sh` (submit + staple +
     re-hash), then uploads `OpenDive-*.dmg` and `.sha256`.
   - **windows** — `cargo build -p opendive-windows --release --locked`, then
     `dotnet tool install --global wix --version 5.0.2` and
     `wix build clients/windows/installer/opendive.wxs -arch x64 -d Version=… -d ExePath=…`,
     uploads the MSI + sha256.
   - **linux** — `cargo build -p opendive-linux --release --locked` on
     ubuntu-24.04 (PipeWire 1.0.5 headers: libspa needs 0.3.65 or newer),
     `scripts/build_appimage.sh` (downloads the
     official `appimagetool` when `APPIMAGETOOL` is unset, runs it with
     `--appimage-extract-and-run` so no FUSE is needed), uploads the AppImage +
     sha256.
4. `workflow_dispatch` runs the same three builds without creating a release or
   uploading anything.

Not exercised locally: the Windows MSI (no Windows host / dotnet here), the
ubuntu-24.04 release build, and the notarisation path (no Developer ID on this
Mac — see below). The macOS DMG, `install.sh` checksum path, and the AppImage
packaging (in Docker with a stub binary) are verified locally.

## macOS signing

`scripts/build_app.sh` picks the first of:

1. `OPENDIVE_SIGN_IDENTITY` (explicit override),
2. the first `Developer ID Application: …` identity in the keychain — signed
   with `--options runtime --timestamp` (hardened runtime + secure timestamp:
   both required by `notarytool`),
3. the local self-signed `OpenDive Dev` certificate — stable designated
   requirement, so TCC grants (Accessibility, Screen Recording, Microphone)
   survive rebuilds,
4. ad-hoc (`codesign --sign -`) — TCC grants reset on every rebuild.

### Developer ID + notarisation

Needs an Apple Developer Program membership (a Developer ID Application
certificate installed in the login keychain).

```bash
bash scripts/build_app.sh          # signs with the Developer ID
bash scripts/build_dmg.sh          # dist/OpenDive-<version>.dmg + .sha256
# one-time: store notary credentials in the keychain
xcrun notarytool store-credentials OpenDiveNotary \
    --apple-id you@example.com --team-id TEAMID --password <app-specific-password>
OPENDIVE_NOTARY_PROFILE=OpenDiveNotary bash scripts/notarize.sh
```

`scripts/notarize.sh` refuses an app that is not signed with a Developer ID
(notarytool rejects it), submits with `notarytool … --wait`, staples the ticket,
and rewrites the `.sha256` (stapling changes the DMG). Without
`OPENDIVE_NOTARY_PROFILE` it accepts `APPLE_ID` + `APPLE_TEAM_ID` +
`APPLE_APP_PASSWORD`.

CI secrets for the `macos` job (optional; without them the job ships a
self-signed/ad-hoc DMG):

| Secret | Value |
| --- | --- |
| `MACOS_CERT_P12` | base64 of the Developer ID Application `.p12` |
| `MACOS_CERT_PASSWORD` | the `.p12` password |
| `MACOS_KEYCHAIN_PASSWORD` | any password for the job's temporary keychain |
| `APPLE_ID` | the Apple ID for notarytool |
| `APPLE_TEAM_ID` | the 10-character team ID |
| `APPLE_APP_PASSWORD` | an app-specific password for the Apple ID |

### Gatekeeper without a Developer ID (self-signed build)

A DMG built with `OpenDive Dev` (or ad-hoc) is not notarised, so on a clean Mac
Gatekeeper blocks the first launch:

- Finder: right-click **OpenDive.app** → **Open** → **Open** again (macOS
  remembers the exception), or
- Terminal: `xattr -dr com.apple.quarantine /Applications/OpenDive.app`, or
- trust the certificate once (after which `spctl` accepts builds signed with
  it): `security add-trusted-cert -d -r trustRoot -k ~/Library/Keychains/login.keychain-db <cert.cer>`
  where `<cert.cer>` is exported from the `OpenDive Dev` certificate.

Check what Gatekeeper thinks: `spctl --assess --type execute --verbose /Applications/OpenDive.app`
(notarised: `source=Notarized Developer ID`; self-signed: `rejected`).
`scripts/install.sh` downloads with `curl` (no quarantine attribute) and
verifies the published `.sha256` before copying to `/Applications`.

## Update check

- CLI: `opendive update --check` (human text), `opendive update --check --json`
  (one JSON object: `current`, `latest`, `update_available`, `url`, `notes`,
  `asset_url`, `asset_name`, `error`; exit 2 when the feed fails),
  `opendive update --download DIR` (streams the DMG, verifies the published
  `.dmg.sha256`, deletes a mismatch).
- App: `BrainModel` runs `opendive update --check --json` at launch (skip with
  `OPENDIVE_NO_UPDATE_CHECK=1`) and shows a banner — "OpenDive <v> is
  available" with **Download** (opens the release page) and **Dismiss** —
  plus a **Check for Updates…** item in the menu-bar menu. A failed or empty
  feed is only logged (`~/.opendive/app.log`: `update check: …`), never shown
  as an update.
- Feed: `https://api.github.com/repos/subindesign/opendive/releases/latest`
  (`opendive/update.py`). The repo is private, so an unauthenticated feed read
  answers 404 ("no release published yet") until the repo or a token makes it
  reachable — the code path is pinned by `tests/test_update.py` with
  `httpx.MockTransport`.

## Linux AppImage

```bash
cargo build -p opendive-linux --release
bash scripts/build_appimage.sh target/release/opendive-linux
# → dist/OpenDive-<version>-<arch>.AppImage + .sha256
```

The AppDir is assembled from the binary, `clients/linux/packaging/opendive.desktop`,
`opendive.png` (generated by `scripts/gen_icon.py`) and an `AppRun` that execs
`usr/bin/opendive-linux`. `APPIMAGETOOL=/path/to/appimagetool` skips the
download.

## Windows MSI

`clients/windows/installer/opendive.wxs` (WiX 5, `Package` schema v4):

```powershell
dotnet tool install --global wix --version 5.0.2
cargo build -p opendive-windows --release --locked
wix build clients/windows/installer/opendive.wxs `
    -d Version=0.1.0 -d ExePath=target/release/opendive-windows.exe `
    -o dist/OpenDive-0.1.0-x64.msi
```

per-machine install into `Program Files\OpenDive`, major-upgrade rule; one
component (`opendive-windows.exe`). No Start Menu shortcut yet.
