# Codex Relay

## Local app updates

When `.relay-local-install` exists at the repository root, finish changes that affect the app or its packaging by installing and reopening Relay on this Mac. Run the relevant checks, then run `./scripts/install-app.py --build-system native` from the repository root. If the installer reports active Relay tasks, wait for them to finish and retry.

Verify Relay is running from `/Applications/Codex Relay.app` and report the installed version. For documentation-only changes, finish after reviewing the edits.
