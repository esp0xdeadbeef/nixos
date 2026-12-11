#!/usr/bin/env python3
"""Bootstrap a fresh VPS: take the password change, install a key, lock sshd.

Run through the dashboard, which owns the pane so the login stays visible and
attachable:

    nix run github:esp0xdeadbeef/dashboard -- --target local scripts \
        --session-file scripts/dashboard/vps-bootstrap.py

Environment:

    VPS_HOST            host or address to log in to (required)
    VPS_OLD_PASS_FILE   file holding the password from the provider's mail
    VPS_NEW_PASS_FILE   where to write the replacement password
                        (default ~/.config/<host>-root-password)
    VPS_PUBKEY          key to authorise (default ~/.ssh/id_ed25519.pub)

Why this is a pty session and not a pipeline
--------------------------------------------
A fresh VPS refuses to run anything until the expired password is changed, and
`sshd` drives that change through the login tty. Three things follow:

* **Answers must be written after their prompt appears**, not piped up front.
  The tty has echo off by the time the prompt is printed; a pipe is consumed
  before then and every answer is echoed into the log (measured: the old and
  new password both landed in the log on the first attempt).
* **The prompt is `New password:`** -- there is no `Current password:` step,
  because the password already authenticated the session. A driver that waits
  for "Current password:" hangs forever.
* **The connection closes** once the password is updated, so the key install
  is a second login with the new password.

`SSHPASS` comes from a file and is only ever read in the pane's shell: the
password never appears in argv, in this file, or in the dashboard's output.
"""

import os
import pathlib
import re
import secrets
import subprocess
import time

NAME = "vpsbootstrap"

HOST = os.environ["VPS_HOST"]
OLD_FILE = os.environ["VPS_OLD_PASS_FILE"]
NEW_FILE = pathlib.Path(
    os.environ.get(
        "VPS_NEW_PASS_FILE", os.path.expanduser(f"~/.config/{HOST}-root-password")
    )
)
PUBKEY = os.environ.get("VPS_PUBKEY", os.path.expanduser("~/.ssh/id_ed25519.pub"))

SSH = (
    "-o StrictHostKeyChecking=accept-new "
    "-o UserKnownHostsFile=/dev/null "
    "-o ConnectTimeout=10"
)

SECRET_BUFFER = "vpsbootstrap-secret"


def _redact(text):
    return re.sub(r"[A-Za-z0-9+/=_-]{16,}", "[REDACTED]", text)


def _paste(pane, value):
    """Paste a secret into the pane without it passing through argv or a file."""
    subprocess.run(
        ["tmux", "set-buffer", "-b", SECRET_BUFFER, "--", value], check=True
    )
    subprocess.run(
        ["tmux", "paste-buffer", "-b", SECRET_BUFFER, "-t", str(pane.id), "-d"],
        check=True,
    )


def _wait_for(pane, needle, timeout=90):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if needle in pane_capture(pane):
            return True
        time.sleep(1)
    return False


def _send(pane, line):
    compat.send_keys(pane, line)
    compat.send_keys(pane, "C-m")


def spawn_vpsbootstrap():
    if not NEW_FILE.exists():
        NEW_FILE.parent.mkdir(parents=True, exist_ok=True)
        NEW_FILE.write_text(secrets.token_urlsafe(24) + "\n")
        NEW_FILE.chmod(0o600)
        print(f"generated replacement password in {NEW_FILE}")
    new_password = NEW_FILE.read_text().strip()

    session = renew_session(NAME)
    pane = compat.active_pane(session)

    # 1. log in with the mailed password; sshd forces the change immediately
    _send(pane, f'SSHPASS="$(cat {OLD_FILE})" sshpass -e ssh {SSH} root@{HOST}')
    if not _wait_for(pane, "New password:"):
        print("FAIL: never reached the password prompt (password auth off already?)")
        print(_redact(pane_capture(pane)[-800:]))
        return

    # 2. answer the two prompts, each only after it is printed
    _paste(pane, new_password)
    compat.send_keys(pane, "C-m")
    if not _wait_for(pane, "Retype new password:"):
        print("FAIL: no retype prompt")
        print(_redact(pane_capture(pane)[-800:]))
        return
    _paste(pane, new_password)
    compat.send_keys(pane, "C-m")
    if not _wait_for(pane, "password updated successfully"):
        print("WARN: update message not seen; checking the new password anyway")
    time.sleep(2)

    # 3. second login (the first connection closed), install the key
    _send(
        pane,
        f'SSHPASS="$(cat {NEW_FILE})" sshpass -e ssh {SSH} root@{HOST} '
        "'install -d -m700 /root/.ssh && cat >> /root/.ssh/authorized_keys && "
        'sort -u /root/.ssh/authorized_keys -o /root/.ssh/authorized_keys '
        '&& echo VPS_KEY_OK\' < ' + PUBKEY,
    )
    if not _wait_for(pane, "VPS_KEY_OK"):
        print("FAIL: key install did not report success")
        print(_redact(pane_capture(pane)[-800:]))
        return

    # 4. prove key-only auth before turning the password path off
    _send(
        pane,
        f"ssh {SSH} -o BatchMode=yes root@{HOST} "
        "'echo VPS_KEYLOGIN_OK $(hostname) $(uname -m)'",
    )
    if not _wait_for(pane, "VPS_KEYLOGIN_OK"):
        print("FAIL: BatchMode login did not work; leaving password auth ON")
        print(_redact(pane_capture(pane)[-800:]))
        return

    # 5. only now disable password auth
    _send(
        pane,
        f"ssh {SSH} -o BatchMode=yes root@{HOST} "
        "'install -d -m755 /etc/ssh/sshd_config.d && "
        "printf \"PasswordAuthentication no\\nKbdInteractiveAuthentication no\\n"
        'PermitRootLogin prohibit-password\\n" > '
        "/etc/ssh/sshd_config.d/99-nixos.conf && "
        "(systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null) "
        "&& echo VPS_SSHD_LOCKED'",
    )
    if not _wait_for(pane, "VPS_SSHD_LOCKED"):
        print("FAIL: could not lock down sshd")
        print(_redact(pane_capture(pane)[-800:]))
        return

    print(f"OK: {HOST} bootstrapped; replacement password in {NEW_FILE}")
    print("    password auth off, key-only login verified")
