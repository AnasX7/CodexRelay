#!/usr/bin/env python3
"""Build, install, and reopen the local copy of Relay in Applications."""

import fcntl
import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path


APP = Path("/Applications/Codex Relay.app")
BINARY = "Contents/MacOS/CodexRelay"
STATE = Path.home() / "Library/Application Support/CodexRelay/state.json"


def codesign_metadata(*args):
    result = subprocess.run(["/usr/bin/codesign", *args], check=True, capture_output=True, text=True)
    return (result.stdout + result.stderr).splitlines()


def relay_processes():
    listing = subprocess.check_output(["/bin/ps", "-x", "-o", "pid=,command="], text=True)
    processes = {}
    for row in listing.splitlines():
        fields = row.strip().split(maxsplit=1)
        if len(fields) == 2 and fields[1].endswith("/" + BINARY):
            processes[int(fields[0])] = fields[1]
    return processes


def wait_for(condition, message):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if condition():
            return
        time.sleep(0.25)
    raise RuntimeError(message)


def open_app():
    subprocess.run(["/usr/bin/open", "-gj", "-a", str(APP)], check=True)


def install():
    if APP.is_symlink():
        raise RuntimeError(f"Use a regular app bundle at {APP}.")

    environment = os.environ.copy()
    requirement = None
    if APP.exists():
        with (APP / "Contents/Info.plist").open("rb") as info:
            if plistlib.load(info).get("CFBundleIdentifier") != "local.codexrelay.app":
                raise RuntimeError(f"{APP} belongs to a different app.")
        details = codesign_metadata("-dvv", str(APP))
        authority = next((line.removeprefix("Authority=") for line in details if line.startswith("Authority=")), None)
        if authority:
            environment.setdefault("RELAY_SIGNING_IDENTITY", authority)
            requirements = codesign_metadata("-dr", "-", str(APP))
            requirement = next((line for line in requirements if line.startswith("designated => ")), None)
            if not requirement:
                raise RuntimeError("Could not read the installed app’s signing requirement.")

    staging = Path(tempfile.mkdtemp(dir=APP.parent, prefix=".relay-update-"))
    candidate, backup = staging / APP.name, staging / "Previous.app"
    try:
        environment["RELAY_APP_PATH"] = str(candidate)
        build = Path(__file__).with_name("build-app.sh")
        subprocess.run([str(build), *sys.argv[1:]], env=environment, check=True)
        if requirement and requirement not in codesign_metadata("-dr", "-", str(candidate)):
            raise RuntimeError("The update has a different signing identity. Use the installed app’s signing identity.")

        running = relay_processes()
        if any(path != str(APP / BINARY) for path in running.values()):
            raise RuntimeError("Quit the other copy of Relay before updating the Applications copy.")
        if running:
            with STATE.open() as state_file:
                jobs = json.load(state_file)["jobs"]
            if any(job["status"] in ("running", "queued") for job in jobs):
                raise RuntimeError("Relay has active tasks. Update when they finish.")
            for pid in running:
                os.kill(pid, signal.SIGTERM)

        switched = False
        try:
            wait_for(lambda: not relay_processes(), "The previous Relay app did not close.")
            if APP.exists():
                APP.rename(backup)
            candidate.rename(APP)
            switched = True
            open_app()
            wait_for(lambda: str(APP / BINARY) in relay_processes().values(), "Relay did not reopen.")
        except (OSError, RuntimeError, subprocess.CalledProcessError, KeyboardInterrupt):
            if switched:
                for pid, path in relay_processes().items():
                    if path == str(APP / BINARY):
                        os.kill(pid, signal.SIGTERM)
                wait_for(lambda: not relay_processes(), "Could not close the update during rollback.")
                APP.rename(candidate)
            if backup.exists():
                backup.rename(APP)
            if running and not relay_processes():
                open_app()
            raise
        if backup.exists():
            shutil.rmtree(backup)
    finally:
        if backup.exists():
            print(f"Previous app preserved at {backup}.", file=sys.stderr)
        else:
            shutil.rmtree(staging)

    print(f"Installed and opened {APP}")


if __name__ == "__main__":
    if sys.platform != "darwin" or os.getuid() == 0:
        sys.exit("Run as your logged-in macOS user.")
    if not os.access(APP.parent, os.W_OK):
        sys.exit("This account needs write access to /Applications.")
    try:
        lock = os.open(APP.parent / ".codex-relay-install.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        with os.fdopen(lock, "w") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError("Another Relay installation is already running.") from None
            install()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
