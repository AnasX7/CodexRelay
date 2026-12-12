# Codex Relay 1.1.5

Relay now follows standalone Codex updates through `current/bin/codex`. This fixes connection failures when the Codex installer removes an older version.

If your Desktop connection used a version-specific path, open the updated Relay and [rerun the Desktop connection installer](README.md#use-codex-and-connected-apps) once.

## Codex Relay 1.1.0

- **Continue a chat.** Use WhatsApp’s Reply action on your earlier `@codex` message and start the reply with `@codex`. Relay continues the same saved chat in Codex Desktop with its previous context.
- **Start a new chat.** Send a fresh `@codex` message without using WhatsApp’s Reply action.

This source release builds locally on macOS 14 or later. [Build and setup instructions](README.md#build-and-install)
