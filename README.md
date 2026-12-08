# Codex Relay

Codex Relay is a macOS menu bar app that runs Codex tasks from WhatsApp messages you send with `@codex`. It starts in Dry Run and uses a separate Codex home. Relay is an independent project.

## Build and install

Use macOS 14 or later with Swift 5.9 or later. Install the Xcode Command Line Tools with `xcode-select --install` if needed.

```sh
swift test
./scripts/build-app.sh
mkdir -p "$HOME/Applications"
ditto 'dist/Codex Relay.app' "$HOME/Applications/Codex Relay.app"
open "$HOME/Applications/Codex Relay.app"
```

For a newer release, quit Relay and repeat the build and install steps at the same app path.

## Try Dry Run

1. Sign in to WhatsApp on the Mac and let it sync.
2. Open the Relay menu bar icon, then **Settings → WhatsApp → Check Connection**. Grant access when macOS asks, or use **Open Full Disk Access…** to add the installed app.
3. Keep **Dry Run** enabled and choose **Start Monitoring**. Send a fresh message that begins with `@codex`, then check **Recent Commands** for the result.

## Use Codex and connected apps

Install the Codex CLI and save its executable under **Settings → Advanced**. Sign in to Relay’s separate Codex home before enabling **Live execution**.

```sh
relay_codex_home="$HOME/Library/Application Support/CodexRelay/codex-home"
env CODEX_HOME="$relay_codex_home" codex -c 'cli_auth_credentials_store="file"' login
```

Enable **Use connected apps and plugins** to let Codex choose an app for your request. Use a WhatsApp reply or a caption beginning with `@codex` to include a message or attachment. Live commands can change local files and use connected services.

To see Relay chats in Codex Desktop, run the connection installer for your installed copy.

```sh
/usr/bin/python3 scripts/desktop-connection.py install "$HOME/Applications/Codex Relay.app"
```

In Relay’s Advanced settings, choose **Open Codex Desktop Connection…** and enable **codex-relay** in Desktop. You can also opt in to **Resume monitoring after login** in Relay’s WhatsApp settings.

## Contributing

Use Conventional Commits for commit messages.

[MIT License](LICENSE)
