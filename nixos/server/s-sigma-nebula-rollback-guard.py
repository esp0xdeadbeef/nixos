#!/usr/bin/env python3
"""Autonomous Nebula lighthouse rollback guard for s-sigma.

Pings the configured Nebula mesh lighthouses over the nebula.mesh interface.
After every configured lighthouse stays unreachable for a configured number of
consecutive probes AND a configured elapsed time since boot, switches the host
back to the known-good gen-1446 system closure, selects a matching gen-1446
boot entry with bootctl, and reboots into it. Fails closed on a missing target
or boot entry and is a no-op when already running gen 1446.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import subprocess
import sys
import time
from pathlib import Path

DEFAULT_LIGHTHOUSES = (
    "100.64.0.1",
    "100.64.0.2",
    "100.64.0.15",
    "100.64.0.20",
)
DEFAULT_INTERFACE = "nebula.mesh"
DEFAULT_TARGET = "/nix/store/nmlsyiqpxazcy8zy2xi5pajqvww13c3j-nixos-system-s-sigma-26.11.20261223.a70507a"
DEFAULT_TARGET_LINK = "/nix/var/nix/profiles/system-1446-link"
DEFAULT_STATE_DIR = "/persist/nebula-rollback-guard"
DEFAULT_CURRENT_SYSTEM = "/run/current-system"
DEFAULT_SYSTEM_PROFILE = "/nix/var/nix/profiles/system"
DEFAULT_NIX_ENV = "nix-env"
DEFAULT_PING = "ping"
DEFAULT_FAILURES = 8
DEFAULT_MIN_UPTIME = 600
DEFAULT_PING_TIMEOUT = 5
DEFAULT_BOOT_DIR = "/boot"
DEFAULT_BOOT_ENTRY_GLOB = "nixos-generation-1446-*.efi"
DEFAULT_BOOTCTL = "bootctl"


def now_iso(ts: float) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ts))


def append_log(log_path: Path, record: dict) -> None:
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with log_path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(record, sort_keys=True) + "\n")


def load_state(path: Path) -> dict:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def save_state(path: Path, state: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(state, sort_keys=True), encoding="utf-8")
    os.replace(tmp, path)


def uptime_seconds(uptime_path: Path = Path("/proc/uptime")) -> float:
    try:
        return float(uptime_path.read_text(encoding="utf-8").split()[0])
    except (OSError, ValueError, IndexError):
        return 0.0


def ping_argv(interface: str, address: str, timeout: int, pinger: str) -> list[str]:
    return [
        pinger,
        "-c", "1",
        "-W", str(timeout),
        "-I", interface,
        "-n",
        address,
    ]


def ping_ok(interface: str, address: str, timeout: int, pinger: str, runner=None) -> bool:
    argv = ping_argv(interface, address, timeout, pinger)
    if runner is not None:
        return bool(runner(argv))
    try:
        return subprocess.run(
            argv,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=timeout + 5,
            check=False,
        ).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def resolve_target(target: str, target_link: str) -> str | None:
    # Prefer the exact gen-1446 store closure, then the profile generation link.
    if os.path.isdir(target) and os.access(target, os.R_OK | os.X_OK):
        return target
    try:
        resolved = os.path.realpath(target_link)
    except OSError:
        return None
    if resolved and resolved != target_link and os.path.isdir(resolved) and os.access(
        resolved, os.R_OK | os.X_OK
    ):
        return resolved
    return None


def target_readable(closure: str) -> bool:
    return (
        os.path.isdir(closure)
        and os.access(closure, os.R_OK | os.X_OK)
        and os.access(os.path.join(closure, "bin", "switch-to-configuration"), os.X_OK)
    )


def current_system_path(current_system: str) -> str:
    try:
        return os.path.realpath(current_system)
    except OSError:
        return current_system


def is_on_target(current_system: str, target: str, target_link: str) -> bool:
    current = current_system_path(current_system)
    if current and current == target:
        return True
    try:
        link = os.path.realpath(target_link)
    except OSError:
        return False
    return bool(link) and link != target_link and current == link


def find_boot_entry(boot_dir: str, entry_glob: str) -> str | None:
    # Lanzaboote writes Type-2 UKIs under /boot/EFI/Linux; systemd-boot takes
    # the basename as the entry id for `bootctl set-default`.
    root = Path(boot_dir)
    for relative in ("EFI/Linux", "loader/entries"):
        matches = sorted((root / relative).glob(entry_glob))
        if matches:
            return matches[-1].name
    return None


def set_boot_default(
    boot_dir: str,
    entry_glob: str,
    bootctl: str,
    runner=None,
) -> tuple[bool, str]:
    entry = find_boot_entry(boot_dir, entry_glob)
    if entry is None:
        return False, f"boot entry missing: {boot_dir}/EFI/Linux/{entry_glob}"
    argv = [bootctl, "set-default", entry]
    if runner is not None:
        return runner(argv)
    try:
        res = subprocess.run(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return False, f"bootctl failed: {exc}"
    return res.returncode == 0, res.stdout.strip()[:200]


def rollback(
    closure: str,
    system_profile: str,
    nix_env: str,
    reboot_runner,
    profile_runner=None,
    boot_default_runner=None,
) -> tuple[bool, str]:
    # Update the boot/system profile to gen 1446, pin the gen-1446 boot entry
    # so a previous manual default cannot boot the broken generation again,
    # then reboot into it. A live switch is not safe when the new generation
    # itself broke the network/overlay path.
    argv = [nix_env, "-p", system_profile, "--set", closure]
    if profile_runner is not None:
        ok, detail = profile_runner(argv)
        if not ok:
            return False, detail
    else:
        try:
            env_rc = subprocess.run(
                argv,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                check=False,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            return False, f"nix-env failed: {exc}"
        if env_rc.returncode != 0:
            return False, f"nix-env exit {env_rc.returncode}: {env_rc.stdout.strip()[:200]}"
    if boot_default_runner is not None:
        ok, detail = boot_default_runner()
        if not ok:
            return False, detail
    return reboot_runner()


def run_once(
    args: argparse.Namespace,
    *,
    ping_runner=None,
    reboot_runner=None,
    profile_runner=None,
    boot_default_runner=None,
) -> int:
    if reboot_runner is None:
        def reboot_runner() -> tuple[bool, str]:
            try:
                res = subprocess.run(
                    ["systemctl", "reboot"],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                    check=False,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                return False, f"reboot failed: {exc}"
            return res.returncode == 0, res.stdout.strip()[:200]
    if boot_default_runner is None:
        def boot_default_runner() -> tuple[bool, str]:
            return set_boot_default(
                args.boot_dir, args.boot_entry_glob, args.bootctl
            )

    state_dir = Path(args.state_dir)
    state_path = state_dir / "state.json"
    log_path = state_dir / "events.jsonl"
    ts = time.time()

    if is_on_target(args.current_system, args.target, args.target_link):
        rec = {
            "ts": ts,
            "iso": now_iso(ts),
            "outcome": "already_on_target",
            "target": args.target,
        }
        append_log(log_path, rec)
        print("nebula-rollback-guard: already on gen-1446 target; no-op")
        return 0

    healthy = False
    for address in args.lighthouses:
        if ping_ok(
            args.interface,
            address,
            args.ping_timeout,
            args.pinger,
            runner=ping_runner,
        ):
            healthy = True
            break

    state = load_state(state_path)
    failures = int(state.get("consecutive_failures", 0))
    if healthy:
        failures = 0
        outcome = "healthy"
    else:
        failures += 1
        outcome = "probe_failed"

    # Time since boot, so a boot/transient restart starts with a fresh window.
    uptime = uptime_seconds()
    min_uptime = int(args.min_uptime)
    threshold_failures = int(args.failures)
    sustained = failures >= threshold_failures and uptime >= min_uptime

    rec = {
        "ts": ts,
        "iso": now_iso(ts),
        "outcome": outcome,
        "consecutive_failures": failures,
        "failures_threshold": threshold_failures,
        "uptime_seconds": round(uptime, 1),
        "min_uptime": min_uptime,
        "sustained": sustained,
    }

    if not sustained:
        state.update(
            {
                "consecutive_failures": failures,
                "last_update": ts,
                "last_outcome": outcome,
            }
        )
        save_state(state_path, state)
        append_log(log_path, rec)
        return 0

    closure = resolve_target(args.target, args.target_link)
    if closure is None:
        rec["outcome"] = "target_missing"
        rec["rolled_back"] = False
        state.update(
            {
                "consecutive_failures": failures,
                "last_update": ts,
                "last_outcome": "target_missing",
            }
        )
        save_state(state_path, state)
        append_log(log_path, rec)
        print("nebula-rollback-guard: gen-1446 target missing; fail closed, no rollback")
        return 0

    if not target_readable(closure):
        rec["outcome"] = "target_unreadable"
        rec["rolled_back"] = False
        state.update(
            {
                "consecutive_failures": failures,
                "last_update": ts,
                "last_outcome": "target_unreadable",
            }
        )
        save_state(state_path, state)
        append_log(log_path, rec)
        print("nebula-rollback-guard: gen-1446 target unreadable; fail closed, no rollback")
        return 0

    ok, detail = rollback(
        closure,
        args.system_profile,
        args.nix_env,
        reboot_runner,
        profile_runner,
        boot_default_runner,
    )
    rec.update(
        {
            "outcome": "rolled_back" if ok else "rollback_failed",
            "rolled_back": ok,
            "target": closure,
            "detail": detail,
        }
    )
    if ok:
        state = {
            "consecutive_failures": failures,
            "last_update": ts,
            "last_outcome": "rolled_back",
            "rollback": {
                "ts": ts,
                "target": closure,
            },
        }
    else:
        state.update(
            {
                "consecutive_failures": failures,
                "last_update": ts,
                "last_outcome": "rollback_failed",
            }
        )
    save_state(state_path, state)
    append_log(log_path, rec)
    print(
        "nebula-rollback-guard: rollback reboot %s to %s"
        % ("succeeded" if ok else "failed", closure)
    )
    return 0 if ok else 1


def selftest() -> None:
    import tempfile

    class FakePinger:
        def __init__(self, result: bool, calls: list | None = None):
            self.result = result
            self.calls = calls if calls is not None else []

        def __call__(self, argv):
            self.calls.append(argv)
            return self.result

    class FakeReboot:
        def __init__(self, ok: bool = True):
            self.calls: int = 0
            self.ok = ok

        def __call__(self) -> tuple[bool, str]:
            self.calls += 1
            return self.ok, "fake reboot"

    class FakeProfile:
        def __init__(self, ok: bool = True):
            self.calls: list[list[str]] = []
            self.ok = ok

        def __call__(self, argv: list[str]) -> tuple[bool, str]:
            self.calls.append(list(argv))
            return self.ok, "fake profile"

    class FakeBootDefault:
        def __init__(self, ok: bool = True, calls: list | None = None):
            self.calls = calls if calls is not None else []
            self.ok = ok

        def __call__(self, argv: list[str]) -> tuple[bool, str]:
            self.calls.append(list(argv))
            return self.ok, "fake bootctl"

    def make_args(tmp: Path, **over) -> argparse.Namespace:
        target = tmp / "gen1446" / "bin"
        target.mkdir(parents=True, exist_ok=True)
        stc = target / "switch-to-configuration"
        stc.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        stc.chmod(0o755)
        closure = tmp / "gen1446"
        current = tmp / "current"
        current.mkdir(exist_ok=True)
        boot_dir = tmp / "boot"
        entry_dir = boot_dir / "EFI" / "Linux"
        entry_dir.mkdir(parents=True, exist_ok=True)
        (entry_dir / "nixos-generation-1446-abc.efi").write_text("efi", encoding="utf-8")
        ns = argparse.Namespace(
            lighthouses=list(DEFAULT_LIGHTHOUSES),
            interface=DEFAULT_INTERFACE,
            ping_timeout=1,
            pinger="ping",
            failures=2,
            min_uptime=0,
            target=str(closure),
            target_link=str(tmp / "system-1446-link"),
            state_dir=str(tmp / "state"),
            current_system=str(current),
            system_profile=str(tmp / "profile"),
            nix_env="nix-env",
            boot_dir=str(boot_dir),
            boot_entry_glob="nixos-generation-1446-*.efi",
            bootctl="bootctl",
        )
        for key, value in over.items():
            setattr(ns, key, value)
        return ns

    def boot_runner(ns: argparse.Namespace, boot: FakeBootDefault):
        return lambda: set_boot_default(
            ns.boot_dir, ns.boot_entry_glob, ns.bootctl, runner=boot
        )

    with tempfile.TemporaryDirectory(prefix="nebula-rollback-guard-") as tmp_s:
        tmp = Path(tmp_s)

        # 1. healthy -> no rollback (one reachable lighthouse is enough)
        calls = FakeReboot()
        ping = FakePinger(True)
        boot = FakeBootDefault()
        ns = make_args(tmp / "healthy")
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, boot_default_runner=boot_runner(ns, boot))
        assert rc == 0 and calls.calls == 0, calls.calls
        assert ping.calls and ping.calls[0][:1] == ["ping"], ping.calls
        assert "nebula.mesh" in ping.calls[0] and "100.64.0.1" in ping.calls[0], ping.calls
        assert boot.calls == [], boot.calls
        events = (tmp / "healthy" / "state" / "events.jsonl").read_text().splitlines()
        assert json.loads(events[-1])["outcome"] == "healthy"

        # 1b. healthy via a replacement lighthouse even when .1 fails
        class FakeSelectivePinger:
            def __init__(self):
                self.calls = []
            def __call__(self, argv):
                self.calls.append(argv)
                return "100.64.0.15" in argv
        calls = FakeReboot()
        ping = FakeSelectivePinger()
        boot = FakeBootDefault()
        ns = make_args(tmp / "healthy-fallback")
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, boot_default_runner=boot_runner(ns, boot))
        assert rc == 0 and calls.calls == 0 and boot.calls == [], (calls.calls, boot.calls)
        assert any("100.64.0.15" in argv for argv in ping.calls), ping.calls
        events = (tmp / "healthy-fallback" / "state" / "events.jsonl").read_text().splitlines()
        assert json.loads(events[-1])["outcome"] == "healthy"

        # 2. transient failures below threshold -> no rollback
        calls = FakeReboot()
        ping = FakePinger(False)
        boot = FakeBootDefault()
        ns = make_args(tmp / "transient")
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, boot_default_runner=boot_runner(ns, boot))
        assert rc == 0 and calls.calls == 0 and boot.calls == []
        state = json.loads((tmp / "transient" / "state" / "state.json").read_text())
        assert state["consecutive_failures"] == 1
        assert state["last_outcome"] == "probe_failed"

        # 3. sustained failures -> profile set, boot entry pinned, then reboot
        calls = FakeReboot()
        profile = FakeProfile()
        boot = FakeBootDefault()
        ping = FakePinger(False)
        ns = make_args(tmp / "sustained")
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile, boot_default_runner=boot_runner(ns, boot))
        assert rc == 0 and calls.calls == 0 and boot.calls == []
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile, boot_default_runner=boot_runner(ns, boot))
        assert rc == 0
        expected_closure = str(tmp / "sustained" / "gen1446")
        assert calls.calls == 1, calls.calls
        assert profile.calls == [
            ["nix-env", "-p", ns.system_profile, "--set", expected_closure]
        ], profile.calls
        assert boot.calls == [["bootctl", "set-default", "nixos-generation-1446-abc.efi"]], boot.calls
        state = json.loads((tmp / "sustained" / "state" / "state.json").read_text())
        assert state["last_outcome"] == "rolled_back"
        assert state["rollback"]["target"] == str(tmp / "sustained" / "gen1446")
        events = (tmp / "sustained" / "state" / "events.jsonl").read_text().splitlines()
        assert json.loads(events[-1])["rolled_back"] is True

        # 3b. bootctl failure -> fail closed, no reboot
        calls = FakeReboot()
        profile = FakeProfile()
        boot = FakeBootDefault(ok=False)
        ping = FakePinger(False)
        ns = make_args(tmp / "bootfail")
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile, boot_default_runner=boot_runner(ns, boot))
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile, boot_default_runner=boot_runner(ns, boot))
        assert rc == 1 and calls.calls == 0, (rc, calls.calls)
        assert len(boot.calls) == 1, boot.calls
        events = (tmp / "bootfail" / "state" / "events.jsonl").read_text().splitlines()
        assert json.loads(events[-1])["outcome"] == "rollback_failed"
        assert json.loads(events[-1])["rolled_back"] is False

        # 3c. missing boot entry -> fail closed, no reboot
        calls = FakeReboot()
        profile = FakeProfile()
        boot_calls = []
        ping = FakePinger(False)
        ns = make_args(tmp / "bootentry-missing")
        ns.boot_entry_glob = "nixos-generation-9999-*.efi"
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile,
                      boot_default_runner=lambda: set_boot_default(ns.boot_dir, ns.boot_entry_glob, ns.bootctl, runner=lambda argv: (boot_calls.append(argv) or (True, ""))))
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile,
                      boot_default_runner=lambda: set_boot_default(ns.boot_dir, ns.boot_entry_glob, ns.bootctl, runner=lambda argv: (boot_calls.append(argv) or (True, ""))))
        assert rc == 1 and calls.calls == 0 and boot_calls == [], (rc, calls.calls, boot_calls)
        events = (tmp / "bootentry-missing" / "state" / "events.jsonl").read_text().splitlines()
        assert json.loads(events[-1])["outcome"] == "rollback_failed"
        assert "boot entry missing" in json.loads(events[-1])["detail"]

        # 4. missing target -> fail closed, no rollback
        calls = FakeReboot()
        profile = FakeProfile()
        boot = FakeBootDefault()
        ping = FakePinger(False)
        ns = make_args(tmp / "missing")
        ns.target = str(tmp / "missing" / "does-not-exist")
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile, boot_default_runner=boot_runner(ns, boot))
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile, boot_default_runner=boot_runner(ns, boot))
        assert rc == 0 and calls.calls == 0 and boot.calls == [], (calls.calls, boot.calls)
        assert profile.calls == [], profile.calls
        events = (tmp / "missing" / "state" / "events.jsonl").read_text().splitlines()
        assert json.loads(events[-1])["outcome"] == "target_missing"
        assert json.loads(events[-1])["rolled_back"] is False

        # 5. already on gen 1446 -> no-op
        calls = FakeReboot()
        profile = FakeProfile()
        boot = FakeBootDefault()
        ping = FakePinger(False)
        ns = make_args(tmp / "already")
        ns.current_system = str(tmp / "already" / "gen1446")
        rc = run_once(ns, ping_runner=ping, reboot_runner=calls, profile_runner=profile, boot_default_runner=boot_runner(ns, boot))
        assert rc == 0 and calls.calls == 0 and boot.calls == [], (calls.calls, boot.calls)
        assert profile.calls == [], profile.calls
        events = (tmp / "already" / "state" / "events.jsonl").read_text().splitlines()
        assert json.loads(events[-1])["outcome"] == "already_on_target"

    print("nebula-rollback-guard self-test passed")


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--selftest", action="store_true")
    p.add_argument(
        "--lighthouse",
        dest="lighthouses",
        action="append",
        default=None,
        help="Lighthouse overlay address to probe (repeatable; any reachable is healthy).",
    )
    p.add_argument("--interface", default=os.environ.get("NEBULA_ROLLBACK_INTERFACE", DEFAULT_INTERFACE))
    p.add_argument("--ping-timeout", type=int, default=int(os.environ.get("NEBULA_ROLLBACK_PING_TIMEOUT", DEFAULT_PING_TIMEOUT)))
    p.add_argument("--pinger", default=os.environ.get("NEBULA_ROLLBACK_PINGER", DEFAULT_PING))
    p.add_argument("--failures", type=int, default=int(os.environ.get("NEBULA_ROLLBACK_FAILURES", DEFAULT_FAILURES)))
    p.add_argument("--min-uptime", type=int, default=int(os.environ.get("NEBULA_ROLLBACK_MIN_UPTIME", DEFAULT_MIN_UPTIME)))
    p.add_argument("--target", default=os.environ.get("NEBULA_ROLLBACK_TARGET", DEFAULT_TARGET))
    p.add_argument("--target-link", default=os.environ.get("NEBULA_ROLLBACK_TARGET_LINK", DEFAULT_TARGET_LINK))
    p.add_argument("--state-dir", default=os.environ.get("NEBULA_ROLLBACK_STATE_DIR", DEFAULT_STATE_DIR))
    p.add_argument("--current-system", default=os.environ.get("NEBULA_ROLLBACK_CURRENT_SYSTEM", DEFAULT_CURRENT_SYSTEM))
    p.add_argument("--system-profile", default=os.environ.get("NEBULA_ROLLBACK_SYSTEM_PROFILE", DEFAULT_SYSTEM_PROFILE))
    p.add_argument("--nix-env", default=os.environ.get("NEBULA_ROLLBACK_NIX_ENV", DEFAULT_NIX_ENV))
    p.add_argument("--boot-dir", default=os.environ.get("NEBULA_ROLLBACK_BOOT_DIR", DEFAULT_BOOT_DIR))
    p.add_argument("--boot-entry-glob", default=os.environ.get("NEBULA_ROLLBACK_BOOT_ENTRY_GLOB", DEFAULT_BOOT_ENTRY_GLOB))
    p.add_argument("--bootctl", default=os.environ.get("NEBULA_ROLLBACK_BOOTCTL", DEFAULT_BOOTCTL))
    return p


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    if args.selftest:
        selftest()
        return 0
    if not args.lighthouses:
        env_value = os.environ.get("NEBULA_ROLLBACK_LIGHTHOUSES", "")
        args.lighthouses = [item.strip() for item in env_value.split(",") if item.strip()]
    if not args.lighthouses:
        args.lighthouses = list(DEFAULT_LIGHTHOUSES)
    state_dir = Path(args.state_dir)
    state_dir.mkdir(parents=True, exist_ok=True)
    lock_path = state_dir / "lock"
    with lock_path.open("w", encoding="utf-8") as lock_fh:
        try:
            fcntl.flock(lock_fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("nebula-rollback-guard: another instance is running; skipping")
            return 0
        return run_once(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
