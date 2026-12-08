#!/usr/bin/env python3
"""Install or remove Relay's login-time, loopback-only Desktop connection."""
import argparse
import json
import os
import plistlib
import pwd
import re
import shlex
import socket
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ALIAS = "codex-relay"
LABEL = "local.codexrelay.desktop"
PORT = 50831
HOME = Path.home()
ROOT = HOME / "Library/Application Support/CodexRelay"
CONNECTION = ROOT / "Desktop Connection"
PLIST = HOME / "Library/LaunchAgents" / f"{LABEL}.plist"
SSH_CONFIG = HOME / ".ssh/config"
DOMAIN = f"gui/{os.getuid()}"
USER = pwd.getpwuid(os.getuid()).pw_name
SERVICE = f"{DOMAIN}/{LABEL}"
BEGIN = b"# BEGIN Codex Relay Desktop connection\n"
END = b"# END Codex Relay Desktop connection\n"
MANAGED_BLOCK = re.compile(re.escape(BEGIN) + rb".*?" + re.escape(END), re.DOTALL)
SOURCE = Path(__file__).resolve().parent


def run(*args, **kwargs):
    return subprocess.run(args, **kwargs)


def loaded():
    return run("/bin/launchctl", "print", SERVICE, stdout=subprocess.DEVNULL,
               stderr=subprocess.DEVNULL).returncode == 0


def read_config():
    if SSH_CONFIG.is_symlink():
        raise RuntimeError(f"Resolve the symbolic link at {SSH_CONFIG} before changing it.")
    return SSH_CONFIG.read_bytes() if SSH_CONFIG.exists() else b""


def write(path, data, mode=0o600):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        try:
            os.fchmod(file.fileno(), mode)
            file.write(data)
            file.close()
            os.replace(file.name, path)
        finally:
            Path(file.name).unlink(missing_ok=True)


def write_config(data):
    mode = stat.S_IMODE(SSH_CONFIG.stat().st_mode) if SSH_CONFIG.exists() else 0o600
    write(SSH_CONFIG, data, mode)


def server_path(path):
    return '"' + str(path).replace("\\", "\\\\").replace('"', '\\"') + '"'


def key_pair(name):
    path = CONNECTION / name
    if not path.exists():
        run("/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", LABEL,
            "-f", str(path), check=True, stdin=subprocess.DEVNULL)
    return path, run("/usr/bin/ssh-keygen", "-y", "-f", str(path), check=True,
                     capture_output=True, text=True).stdout.strip()


def remove():
    current = read_config()
    if loaded():
        run("/bin/launchctl", "bootout", SERVICE, check=True)
    (CONNECTION / "enabled").unlink(missing_ok=True)
    PLIST.unlink(missing_ok=True)
    filtered = MANAGED_BLOCK.sub(b"", current, count=1)
    if current != filtered:
        write_config(filtered)
    print("Removed the Relay Desktop connection.")


def install(app):
    app = app.resolve(strict=True)
    with (app / "Contents/Info.plist").open("rb") as info:
        metadata = plistlib.load(info)
        if metadata["CFBundleIdentifier"] != "local.codexrelay.app" or int(metadata["CFBundleVersion"]) < 6:
            raise RuntimeError("Build Relay v0.4 or later and supply its installed .app path.")
    run("/usr/bin/codesign", "--verify", "--strict", str(app), check=True)
    codex = Path(json.loads((ROOT / "state.json").read_bytes())["settings"]["codexPath"])
    if not codex.is_absolute() or not os.access(codex, os.X_OK):
        raise RuntimeError("Save the Codex executable in Relay’s Advanced settings first.")

    original_config = read_config()
    original_plist = PLIST.read_bytes() if PLIST.exists() else None
    original_enabled = (CONNECTION / "enabled").exists()
    was_loaded = loaded()
    unmanaged_config = MANAGED_BLOCK.sub(b"", original_config, count=1)
    if BEGIN in unmanaged_config or END in unmanaged_config:
        raise RuntimeError("Repair the existing Codex Relay SSH configuration block first.")
    if unmanaged_config == original_config:
        effective = run("/usr/bin/ssh", "-G", ALIAS, capture_output=True, text=True, check=True).stdout
        if f"hostname {ALIAS}\n" not in effective:
            raise RuntimeError(f"An SSH alias named {ALIAS} already exists.")
    if not was_loaded:
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", PORT))

    CONNECTION.mkdir(mode=0o700, exist_ok=True)
    os.chmod(CONNECTION, 0o700)
    SSH_CONFIG.parent.mkdir(mode=0o700, exist_ok=True)
    PLIST.parent.mkdir(exist_ok=True)
    host_key, host_public = key_pair("host")
    client_key, client_public = key_pair("desktop")
    authorized_keys = CONNECTION / "authorized_keys"
    known_hosts = CONNECTION / "known_hosts"
    write(authorized_keys, f"restrict {client_public}\n".encode())
    write(known_hosts, f"{ALIAS} {host_public}\n".encode())
    # Stage the helper files before replacing the running service.
    with tempfile.TemporaryDirectory(dir=CONNECTION) as staging:
        helper = Path(staging)
        dispatcher = helper / "desktop-command.sh"
        config = helper / "sshd_config"
        starter = helper / "launch-ssh.sh"
        write(dispatcher, (SOURCE / "desktop-ssh-command.sh").read_bytes())
        relay_socket = ROOT / "codex-home/app-server-control/app-server-control.sock"
        force_command = shlex.join(["/bin/sh", str(dispatcher), str(relay_socket), str(codex)])
        sshd_config = f"""Port {PORT}
ListenAddress 127.0.0.1
AddressFamily inet
PidFile none
HostKey {server_path(host_key)}
AuthorizedKeysFile {server_path(authorized_keys)}
AllowUsers {USER}
AuthenticationMethods publickey
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
DisableForwarding yes
PermitTTY no
PermitUserRC no
PermitUserEnvironment no
ForceCommand {force_command}
"""
        write(config, sshd_config.encode())
        run("/usr/sbin/sshd", "-t", "-f", str(config), check=True)
        open_relay = shlex.join(["/usr/bin/open", "-gj", "-a", str(app)])
        launch_sshd = shlex.join(["/usr/sbin/sshd", "-D", "-e", "-f", str(config)])
        write(starter, f"#!/bin/sh\n{open_relay}\nexec {launch_sshd}\n".encode())

        block = BEGIN + f"""Host {ALIAS}
    HostName 127.0.0.1
    Port {PORT}
    User {USER}
    IdentityFile {server_path(client_key)}
    IdentityAgent none
    IdentitiesOnly yes
    BatchMode yes
    StrictHostKeyChecking yes
    UserKnownHostsFile {server_path(known_hosts)}
    GlobalKnownHostsFile /dev/null
    HostKeyAlias {ALIAS}
    ServerAliveInterval 10
    ServerAliveCountMax 2
Host *
""".encode() + END
        installed = CONNECTION / "service"
        previous = CONNECTION / "service.previous"
        if previous.exists():
            raise RuntimeError(f"A previous installation was interrupted. Check {previous}.")
        # Replace the complete helper directory only while its listener is stopped.
        if was_loaded:
            run("/bin/launchctl", "bootout", SERVICE, check=True)
        if installed.exists():
            installed.rename(previous)
        try:
            # The forced command and launcher contain absolute paths to these helpers.
            for path in (config, starter):
                path.write_bytes(path.read_bytes().replace(os.fsencode(staging), os.fsencode(installed)))
            helper.rename(installed)
            write_config(block + unmanaged_config)
            write(PLIST, plistlib.dumps({
                "Label": LABEL,
                "ProgramArguments": ["/bin/sh", str(installed / starter.name)],
                "RunAtLoad": True,
                "KeepAlive": True,
                "StandardErrorPath": str(CONNECTION / "ssh.log")
            }))
            write(CONNECTION / "enabled", b"")
            run("/bin/launchctl", "bootstrap", DOMAIN, str(PLIST), check=True)
            for _ in range(20):
                probe = run("/usr/bin/ssh", "-o", "ConnectTimeout=2", ALIAS, "codex --version",
                            capture_output=True, text=True)
                if probe.returncode == 0:
                    print(f"{ALIAS} is ready ({probe.stdout.strip()}).")
                    break
                time.sleep(0.25)
            else:
                raise RuntimeError(f"Could not authenticate to Relay: {probe.stderr.strip()}")
        except Exception:
            if loaded():
                run("/bin/launchctl", "bootout", SERVICE, check=True)
            if installed.exists():
                installed.rename(helper)
            if previous.exists():
                previous.rename(installed)
            write_config(original_config)
            if original_plist is None:
                PLIST.unlink(missing_ok=True)
            else:
                write(PLIST, original_plist)
            if not original_enabled:
                (CONNECTION / "enabled").unlink(missing_ok=True)
            if was_loaded:
                run("/bin/launchctl", "bootstrap", DOMAIN, str(PLIST), check=True)
            raise
        if previous.exists():
            for path in previous.iterdir():
                path.unlink()
            previous.rmdir()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("install", "remove"))
    parser.add_argument("app", nargs="?", type=Path, default=SOURCE.parent / "dist/Codex Relay.app")
    args = parser.parse_args()
    if sys.platform != "darwin" or os.getuid() == 0:
        parser.error("Run as your logged-in macOS user, without sudo.")
    try:
        if args.action == "install":
            install(args.app)
        else:
            remove()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
