import os
import socket
import subprocess
import tempfile
from pathlib import Path

dispatcher = Path(__file__).resolve().parents[1] / "scripts/desktop-ssh-command.sh"
marker = r"\243\314\304\065\212\214\373\076"
wire_marker = bytes.fromhex("a3 cc c4 35 8a 8c fb 3e")

with tempfile.TemporaryDirectory(prefix="relay-ssh-", dir="/tmp") as tmp:
    home = Path(tmp)
    endpoint = home / "app-server-control/app-server-control.sock"
    endpoint.parent.mkdir()
    codex = home / "fake codex"
    codex.write_text('#!/bin/sh\nprintf "%s\\n%s\\n" "$CODEX_HOME" "$*"\n')
    codex.chmod(0o700)

    def run(command):
        return subprocess.run(["/bin/sh", str(dispatcher), str(endpoint), str(codex)],
                              env=dict(os.environ, SSH_ORIGINAL_COMMAND=command), capture_output=True)

    assert run("uname -a").returncode != 0
    assert run("codex app-server proxy").returncode != 0
    assert run(f"CODEX_REMOTE_PAYLOAD {marker} {marker} codex -V").returncode != 0
    result = run(f"CODEX_REMOTE_PAYLOAD {marker} codex -V; touch '{home}/unexpected'")
    assert result.stdout == wire_marker + f"{home}\n--version\n".encode()
    assert not (home / "unexpected").exists()
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(endpoint))
        version_probe = run(f"CODEX_REMOTE_PAYLOAD {marker} command -v codex")
        assert version_probe.stdout == result.stdout
        bootstrap = run(f"CODEX_REMOTE_PAYLOAD {marker} uid=$(id -u)")
        assert bootstrap.stdout == wire_marker + f"{os.getuid()}\n".encode()
        proxy = run("codex app-server proxy")
        assert proxy.stdout == f"{home}\napp-server proxy --sock {endpoint}\n".encode()
        assert run(f"CODEX_REMOTE_PAYLOAD {marker} codex app-server proxy").stdout == wire_marker + proxy.stdout

print("Desktop SSH dispatcher checks passed.")
