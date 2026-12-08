#!/bin/sh
set -eu

socket=$1
codex=$2
command=${SSH_ORIGINAL_COMMAND:-}
export CODEX_HOME="${socket%/app-server-control/*}"

proxy() {
    [ -S "$socket" ] || exit 1
    exec "$codex" app-server proxy --sock "$socket"
}

case "$command" in
    "codex app-server proxy") proxy ;;
    "codex --version") exec "$codex" --version ;;
esac

# Desktop prefixes its wrapped SSH commands with an eight-byte handshake marker.
# Only replay the marker and a fixed, local operation. Never execute the SSH command.
case "$command" in
    *CODEX_REMOTE_PAYLOAD*) ;;
    *) exit 1 ;;
esac
marker=$(printf '%s\n' "$command" | /usr/bin/grep -oE '(\\[0-7]{3}){8}' || true)
case "$marker" in
    *'
'*|"") exit 1 ;;
esac

case "$command" in
    *"app-server proxy"*)
        [ -S "$socket" ] || exit 1
        printf '%b' "$marker"
        proxy
        ;;
    *'uid=$(id -u)'*|*"app-server --listen"*)
        [ -S "$socket" ] || exit 1
        printf '%b' "$marker"
        /usr/bin/id -u
        ;;
    *"codex --version"*|*"codex -V"*)
        printf '%b' "$marker"
        exec "$codex" --version
        ;;
    *"command -v codex"*)
        printf '%b' "$marker"
        exec "$codex" --version
        ;;
    *) exit 1 ;;
esac
