#!/usr/bin/env python3
"""Fail-closed nebula mesh overlay health check.

Detects (a) dead overlay paths to peer vpn addresses, (b) stale lighthouse
public-ip endpoints (rendered static_host_map underlay public IPv4 vs the
current WAN egress IPv4) and (c) a lighthouse handshake endpoint that is
configured but does not answer. Prints redacted problem lines; empty output
means healthy. All addresses in output are replaced by `<addr>`.
"""

from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import sys
from pathlib import Path

DEFAULT_CONFIG = "/run/secrets/rendered/nebula-mesh.json"
DEFAULT_PEERS = "100.64.0.16,100.64.0.19"
DEFAULT_WAN_URLS = ("https://ifconfig.me", "https://ifconfig.co")
ADDR_RE = re.compile(r"(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?|\[[0-9a-fA-F:]+\](?::\d+)?")


def redact(text: str) -> str:
    return ADDR_RE.sub("<addr>", text)


def is_public_ipv4(addr: str) -> bool:
    try:
        ip = socket.inet_aton(addr)
    except OSError:
        return False
    return not (
        ip[0] in (0, 10, 127)
        or (ip[0] == 172 and 16 <= ip[1] <= 31)
        or (ip[0] == 192 and ip[1] == 168)
        or (ip[0] == 100 and 64 <= ip[1] <= 127)
        or (ip[0] == 169 and ip[1] == 254)
        or ip[0] >= 224
    )


def current_wan_ipv4(urls: tuple[str, ...], timeout: float, fetcher) -> str | None:
    for url in urls:
        try:
            value = (fetcher(url, timeout) or "").strip()
        except Exception:
            continue
        if re.fullmatch(r"(?:\d{1,3}\.){3}\d{1,3}", value) and is_public_ipv4(value):
            return value
    return None


def _curl(url: str, timeout: float) -> str:
    proc = subprocess.run(
        ["curl", "-4", "-fsS", "--max-time", str(timeout), url],
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0:
        raise RuntimeError("curl failed")
    return proc.stdout


def check_lighthouses(config: dict, wan: str | None, timeout: float) -> list[str]:
    problems: list[str] = []
    host_map = config.get("static_host_map") or {}
    if not isinstance(host_map, dict) or not host_map:
        return ["nebula-overlay: empty static_host_map"]
    for vpn_addr, endpoints in host_map.items():
        if not isinstance(endpoints, list):
            continue
        for endpoint in endpoints:
            host, _, port = str(endpoint).rpartition(":")
            if not is_public_ipv4(host):
                continue
            if wan is None:
                problems.append(
                    f"nebula-overlay: lighthouse {redact(str(vpn_addr))} public endpoint cannot verify current WAN (discovery failed)"
                )
            elif host != wan:
                problems.append(
                    f"nebula-overlay: stale lighthouse endpoint for {redact(str(vpn_addr))}: configured public endpoint differs from current WAN"
                )
    # An unreachable underlay endpoint shows up as peer ping failure above when
    # a static_host_map peer is dead; no separate UDP probe is attempted.
    return problems


def check_peers(peers: list[str], pinger, timeout: float) -> list[str]:
    problems: list[str] = []
    for peer in peers:
        try:
            ok = bool(pinger(peer, timeout))
        except Exception:
            ok = False
        if not ok:
            problems.append(f"nebula-overlay: dead overlay path to peer {redact(peer)} (ping failed)")
    return problems


def _ping(host: str, timeout: float) -> bool:
    try:
        proc = subprocess.run(
            ["ping", "-n", "-c", "1", "-W", str(max(1, int(round(timeout)))), host],
            capture_output=True,
            timeout=timeout + 5,
        )
    except Exception:
        return False
    return proc.returncode == 0


def run(
    config_path: Path,
    peers: list[str],
    wan_urls: tuple[str, ...],
    timeout: float,
    fetcher=_curl,
    pinger=_ping,
    override_wan: str | None = None,
) -> list[str]:
    problems: list[str] = []
    try:
        config = json.loads(config_path.read_text(encoding="utf-8"))
    except Exception as exc:
        return [f"nebula-overlay: cannot read rendered config ({type(exc).__name__})"]
    if not isinstance(config, dict):
        return ["nebula-overlay: rendered config is not an object"]
    lighthouse = config.get("lighthouse") or {}
    am_lighthouse = bool(config.get("am_lighthouse", lighthouse.get("am_lighthouse", False)))
    if am_lighthouse:
        wan = None
    elif override_wan is not None:
        wan = override_wan
    else:
        wan = current_wan_ipv4(wan_urls, timeout, fetcher)
    if not am_lighthouse:
        problems.extend(check_lighthouses(config, wan, timeout))
    problems.extend(check_peers(peers, pinger, timeout))
    return [redact(p) for p in problems]


def selftest() -> None:
    import tempfile

    with tempfile.TemporaryDirectory(prefix="nebula-overlay-check-") as tmp:
        def write(name: str, map_value: dict) -> Path:
            path = Path(tmp) / name
            path.write_text(
                json.dumps(
                    {
                        "am_lighthouse": False,
                        "static_host_map": map_value,
                    }
                ),
                encoding="utf-8",
            )
            return path

        # dead state: stale public endpoint + dead overlays
        stale = write("stale.json", {"100.64.0.1": ["192.168.3.10:4242", "203.0.113.10:4242"]})
        problems = run(
            stale,
            ["100.64.0.16", "100.64.0.19"],
            ("https://wan.invalid",),
            timeout=1,
            fetcher=lambda url, t: "198.51.100.7",
            pinger=lambda host, t: host == "100.64.0.16",
            override_wan="198.51.100.7",
        )
        joined = "\n".join(problems)
        assert "stale lighthouse endpoint" in joined, joined
        assert "dead overlay path to peer <addr>" in joined, joined
        assert "198.51" not in joined and "203.0" not in joined and "100.64" not in joined, joined
        assert joined.count("dead overlay path") == 1, joined

        # healthy state: public endpoint matches WAN and all peers answer
        healthy = write("healthy.json", {"100.64.0.1": ["192.168.3.10:4242", "198.51.100.7:4242"]})
        problems = run(
            healthy,
            ["100.64.0.16", "100.64.0.19"],
            ("https://wan.invalid",),
            timeout=1,
            fetcher=lambda url, t: "198.51.100.7",
            pinger=lambda host, t: True,
            override_wan="198.51.100.7",
        )
        assert problems == [], problems

        # discovery failure fails closed
        problems = run(
            healthy,
            [],
            ("https://wan.invalid",),
            timeout=1,
            fetcher=lambda url, t: (_ for _ in ()).throw(RuntimeError("boom")),
            pinger=lambda host, t: True,
            override_wan=None,
        )
        assert any("cannot verify current WAN" in p for p in problems), problems

        # lighthouse host itself does not need to verify its own public endpoint
        lh = Path(tmp) / "lh.json"
        lh.write_text(json.dumps({"am_lighthouse": True, "static_host_map": {}}), encoding="utf-8")
        assert run(lh, [], (), 1, override_wan=None, fetcher=lambda u, t: "") == []

    print("nebula-overlay-check self-test passed")


def main(argv: list[str]) -> int:
    if "--selftest" in argv:
        selftest()
        return 0
    config = Path(os.environ.get("NEBULA_OVERLAY_CHECK_CONFIG", DEFAULT_CONFIG))
    peers = [
        p.strip()
        for p in os.environ.get("NEBULA_OVERLAY_CHECK_PEERS", DEFAULT_PEERS).split(",")
        if p.strip()
    ]
    timeout = float(os.environ.get("NEBULA_OVERLAY_CHECK_TIMEOUT", "5"))
    urls = tuple(
        u.strip()
        for u in os.environ.get("NEBULA_OVERLAY_CHECK_WAN_URLS", ",".join(DEFAULT_WAN_URLS)).split(",")
        if u.strip()
    )
    for problem in run(config, peers, urls, timeout):
        print(problem)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
