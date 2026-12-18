# Windows Release Bundle Acceptance

This checklist validates the **published artifact**, not merely the successful Flutter build.

## Required bundle contents

The Windows x86-64 Release artifact must contain:

- `vripper_native.exe`
- `vripper_core.dll`
- `flutter_secure_storage_windows_plugin.dll`
- `data/flutter_assets/`
- Flutter-generated plugin/runtime DLLs and any adjacent runtime data directories.

Do not distribute only the executable and Rust DLL. Copy or extract the complete contents of the CI artifact's Release directory.

## Automated CI gate

The native platform workflow checks the executable, Rust engine, secure-storage plugin DLL and Flutter assets before upload. It also writes `BUILD_MANIFEST.txt` listing the packaged files. A missing required file fails the Windows job before an artifact is published.

## Manual acceptance on a clean Windows machine

- [ ] Extract the entire artifact to a new directory.
- [ ] Launch `vripper_native.exe` without a development toolchain installed.
- [ ] Confirm there is no missing-DLL dialog.
- [ ] Open Settings and verify secure storage can initialize.
- [ ] Save and reload a non-secret preference.
- [ ] Save and reload a test credential; verify it is not present in preferences JSON or logs.
- [ ] Restart the app and confirm persisted settings remain available.
- [ ] Add a permitted test URL and verify the Rust coordinator receives it.
- [ ] Start and stop a test download; confirm queue state and output file.
- [ ] Confirm the original Java database and existing download folders remain unchanged during import tests.

## Evidence record

For each acceptance run, record:

- Artifact workflow run URL and commit SHA.
- Windows edition/build and architecture.
- Clean-machine result.
- Missing-DLL result.
- Secure-storage result.
- Startup, queue and download result.
- Relevant sanitized logs (never include credentials, cookies, tokens or private URLs).

## Current status

The CI bundle validation is implemented. A successful CI artifact and clean-machine execution are still required before marking Windows packaging accepted.
