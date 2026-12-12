# ![Codex Relay](docs/banner.jpg)

Codex Relay is a macOS menu bar app that runs Codex tasks from WhatsApp messages you send with `@codex`. It starts in Dry Run and uses a separate Codex home. Relay is an independent project.

[Download source](https://github.com/AnasX7/CodexRelay/releases/latest) · [Build and install](#build-and-install) · [Release notes](RELEASE_NOTES.md)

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

To build from the current checkout, install or update Relay in `/Applications`, and reopen it in one step, run:

```sh
./scripts/install-app.py
```

The installer reuses the Applications copy’s signing identity when that certificate is available. If Swift’s default build system stalls, run `./scripts/install-app.py --build-system native`.

Codex runs the installer after app changes in checkouts that contain the local opt-in file `.relay-local-install`. See [AGENTS.md](AGENTS.md) for the workflow.

## Try Dry Run

1. Sign in to WhatsApp on the Mac and let it sync.
2. Open the Relay menu bar icon, then **Settings → WhatsApp → Check Connection**. Grant access when macOS asks, or use **Open Full Disk Access…** to add the installed app.
3. Keep **Dry Run** enabled and choose **Start Monitoring**. Send a fresh message that begins with `@codex`, then check **Recent Commands** for the result.

The menu bar icon shows when Relay is working, when a task finishes, or when it needs attention. Open the menu for elapsed time and queued tasks, or open **Recent Commands** to review the result.

## Use Codex and connected apps

Install the Codex CLI and save its executable under **Settings → Advanced**. Sign in to Relay’s separate Codex home before enabling **Live execution**.

```sh
relay_codex_home="$HOME/Library/Application Support/CodexRelay/codex-home"
env CODEX_HOME="$relay_codex_home" codex -c 'cli_auth_credentials_store="file"' login
```

Enable **Use connected apps and plugins** to let Codex choose an app for your request. Use a WhatsApp reply or a caption beginning with `@codex` to include a message or attachment. Live commands can change local files and use connected services.

To continue a saved Relay chat, reply to your earlier `@codex` message in WhatsApp and begin the reply with `@codex`. Send a fresh `@codex` message to start a new chat.

In **Advanced**, use **Personal Instructions** to set your writing style, sign-off, or default project. The plugin switches control which connected apps Relay can use.

For a recent email Relay sent, try `@codex Reply to their latest email and thank them`. Relay looks in the current WhatsApp chat first and can use a single recent send from another chat. If Relay needs more detail, use `@codex Reply to name@example.com in the Gmail thread “Subject”`. Relay verifies the recipient and message before approving a send.

An explicit send with an email address, or a reply Relay can match to a verified Gmail conversation, can send directly from WhatsApp. Put the address in the command or reply to a message you sent containing just the address. For a quoted address, try `@codex Send an email to the quoted address saying the plan is ready`. When Relay needs your decision, choose **Review Gmail Request…** in the Relay menu. Requests expire after two minutes.

To see Relay chats in Codex Desktop, run the connection installer for your installed copy.

```sh
/usr/bin/python3 scripts/desktop-connection.py install "$HOME/Applications/Codex Relay.app"
```

Use `/Applications/Codex Relay.app` in that command if you used the one-step installer.

**Upgrading to 1.1.5** — Open the updated Relay first. It moves version-specific standalone Codex paths to `current/bin/codex` when available. If you set up the Desktop connection with a version-specific path, run the connection installer above once more to update the SSH service.

In Relay’s Advanced settings, choose **Open Codex Desktop Connection…** and enable **codex-relay** in Desktop. You can also opt in to **Resume monitoring after login** in Relay’s WhatsApp settings.

## Contributing

Use Conventional Commits for commit messages.

[MIT License](LICENSE)
