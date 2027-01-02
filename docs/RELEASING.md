# Releasing

Releases are built, signed with Developer ID, notarised and checked on the product owner's Mac with `scripts/release.sh`. CI has no signing keys and runs tests only. The reasons are in [security.md](security.md) section 14 and [ADR 0004](adr/0004-distribution-developer-id-arm64-macos27.md).

The app does not update itself yet. That comes with the roadmap tasks `M9-T11` and `M9-T12`, which add the update key and `appcast.xml` to the steps below.

## One-time setup

1. The **Developer ID Application** certificate (team `W6GD3S4634`) in the login keychain. `scripts/release.sh` names it by its SHA-1, so a renewed certificate means a new value for `ID` there, and a new profile. To see what the keychain has:

   ```bash
   security find-identity -v -p codesigning
   ```

2. The credentials for notarisation in the login keychain, with an app-specific password from account.apple.com. The command asks for the password:

   ```bash
   xcrun notarytool store-credentials cshot-notary --apple-id <apple-id> --team-id W6GD3S4634
   ```

3. The **Developer ID provisioning profile** of the app `org.crusell.cleanerfiles`, from developer.apple.com, in a folder outside the repository. Without it the app cannot store a password. Never use a development profile: it names the Macs of the team, and the script refuses it.

## Each release

1. Raise `CFBundleShortVersionString` and `CFBundleVersion` in `scripts/Info.plist` and, to the same values, in `scripts/Askpass-Info.plist`, and merge to `main` with all tests green. The build number must always go up, because updates will compare it. The engine gets both from the app.
2. Rehearse. This sends nothing to Apple for notarisation and needs no tag:

   ```bash
   PROVISIONING_PROFILE=<file> scripts/release.sh --no-notarize
   ```

3. Tag the commit `v<version>`, without pushing the tag yet:

   ```bash
   git tag v<version>
   ```

4. Make the release. The working tree must be clean. This uploads the app and then the disk image to Apple and waits for each answer:

   ```bash
   PROVISIONING_PROFILE=<file> scripts/release.sh
   ```

   If Apple refuses a file, the script stops. The log, with the ID that the script printed, says why:

   ```bash
   xcrun notarytool log <id> --keychain-profile cshot-notary
   ```

5. Try the disk image as a new user would: the row "Notarized build" in [testing.md](testing.md) section 16.
6. Push the tag, and attach the four files of `build/release/` to the GitHub release of that tag: `CleanerFiles-<version>.dmg`, `CleanerFiles-<version>.zip`, `CleanerFiles.dmg` and `CleanerFiles.zip`. The names without a version keep `https://github.com/crusell/cleanerfiles/releases/latest/download/CleanerFiles.dmg` pointing at the newest release. GitHub does not count a pre-release as the latest.

## What the script checks

The script stops at the first of these that fails:

- A full release: no change that is not committed, the tag `v<version>` on the commit, and the identity.
- The profile: for Developer ID, for this app and for this certificate. Also that `cfm-askpass` has the version of the app.
- Before the upload, and again on the app out of the zip: every executable is on the entitlement allow-list and for arm64 only, no `get-task-allow`, no `EngineProbe`, no `CFM_ADHOC_PEERS`, no path of the Mac that built it, macOS 27.0 as the minimum, and a valid signature on every item.
- After the upload: Apple accepted both files, the tickets are attached, and Gatekeeper (`spctl`) accepts the app and the disk image.

A rehearsal signed ad hoc starts, but it cannot talk to its engine ([security.md](security.md) section 13.1). Use one with the real identity to try anything that needs the engine.
