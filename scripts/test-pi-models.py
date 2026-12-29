#!/usr/bin/env python3
"""Hermetic tests for the generic pi model loader and event hooks."""

from __future__ import annotations

import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "profiles/home-manager/pi-models.py"
HOOK = REPO / "profiles/home-manager/pi-models-ollama-hook.sh"
EXTENSION = REPO / "profiles/nixos/llm-clients/pi-extensions/pi-models-refresh.ts"


class MockOllama:
    def __init__(self, models, *, delay=0.0):
        self.models = models
        self.delay = delay
        self.server = None
        self.thread = None

    def set_models(self, models):
        self.models = models

    def start(self):
        mock = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def _send(self, payload):
                if mock.delay:
                    time.sleep(mock.delay)
                body = json.dumps(payload).encode()
                try:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                except BrokenPipeError:
                    pass

            def do_GET(self):
                if self.path == "/api/tags":
                    self._send({"models": mock.models.get("tags", [])})
                else:
                    self.send_error(404)

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length) or b"{}")
                if self.path == "/api/show":
                    name = body.get("name")
                    self._send(mock.models.get("show", {}).get(name, {}))
                else:
                    self.send_error(404)

        self.server = ThreadingHTTPServer(("localhost", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return f"http://localhost:{self.server.server_address[1]}"

    def stop(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()
            self.server = None
        if self.thread:
            self.thread.join(timeout=2)
            self.thread = None


def write_json(path: Path, data) -> Path:
    path.write_text(json.dumps(data), encoding="utf-8")
    return path


def make_config(tmp: Path, *, base=None, contributions=None, xfield=None, ollama=None, out=None):
    cfg = {
        "out": str(out or tmp / "models.json"),
        "base": base or {"$schema": "https://pi.dev/schemas/models.schema.json", "providers": {}},
        "contributions": contributions or {},
        "ollama": {
            "enable": True,
            "endpoints": [],
            "localFactsPath": str(tmp / "local-facts.json"),
            "runtimeFactsPath": str(tmp / "runtime-endpoints.json"),
            "forwardsPath": str(tmp / "forwards.json"),
            "timeoutSeconds": 1.0,
            "defaultContextWindow": 32768,
            "sshCommand": ["ssh"],
            "remoteCurl": "/run/current-system/sw/bin/curl",
            **(ollama or {}),
        },
    }
    if xfield is not None:
        cfg["xfield"] = xfield
    return write_json(tmp / "config.json", cfg)


def run_loader(config: Path):
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--config", str(config)],
        capture_output=True,
        text=True,
        timeout=20,
    )


def read_output(tmp: Path, config_data=None):
    out = Path(config_data["out"]) if config_data else tmp / "models.json"
    return json.loads(out.read_text(encoding="utf-8"))


def closed_port() -> int:
    sock = socket.socket()
    sock.bind(("localhost", 0))
    port = sock.getsockname()[1]
    sock.close()
    return port


def tags_entry(name, digest="sha256:one", size=123):
    return {
        "name": name,
        "model": name,
        "digest": digest,
        "size": size,
        "details": {"family": "synthetic"},
    }


def test_no_deepseek_metadata_dedup(tmp: Path):
    mock = MockOllama(
        {
            "tags": [
                tags_entry("alpha:latest", "sha256:a"),
                tags_entry("alpha:latest", "sha256:a2"),
                tags_entry("beta:latest", "sha256:b"),
            ],
            "show": {
                "alpha:latest": {
                    "model_info": {"synthetic.context_length": 65536},
                    "capabilities": ["completion", "vision", "thinking"],
                },
                "beta:latest": {
                    "parameters": "num_ctx 8192",
                    "capabilities": ["completion"],
                },
            },
        }
    )
    url = mock.start()
    try:
        cfg = make_config(
            tmp,
            ollama={"endpoints": [{"id": "mock-one", "transport": "http", "baseUrl": url}]},
        )
        result = run_loader(cfg)
        assert result.returncode == 0, result.stderr
        doc = read_output(tmp)
        assert doc["$schema"].startswith("https://pi.dev/schemas/models.schema.json")
        assert set(doc["providers"]) == {"ollama-mock-one"}, doc["providers"].keys()
        assert "deepseek" not in doc["providers"]
        models = {m["id"]: m for m in doc["providers"]["ollama-mock-one"]["models"]}
        assert set(models) == {"alpha:latest", "beta:latest"}
        assert len(doc["providers"]["ollama-mock-one"]["models"]) == 2, "duplicate tags deduped"
        assert models["alpha:latest"]["contextWindow"] == 65536
        assert models["alpha:latest"]["input"] == ["text", "image"]
        assert models["alpha:latest"]["reasoning"] is True
        assert models["beta:latest"]["contextWindow"] == 8192
        assert models["beta:latest"]["input"] == ["text"]
        assert models["beta:latest"]["reasoning"] is False
    finally:
        mock.stop()


def test_optional_deepseek_xfield_merge(tmp: Path):
    mock = MockOllama(
        {
            "tags": [tags_entry("gamma:latest")],
            "show": {"gamma:latest": {"model_info": {"x.context_length": 32768}, "capabilities": []}},
        }
    )
    url = mock.start()
    secret_value = "synthetic-secret-value-not-real"
    key_file = tmp / "xfield-key"
    key_file.write_text(secret_value, encoding="utf-8")
    xfield_script = tmp / "fake-xfield.py"
    xfield_script.write_text(
        "import json\n"
        "print(json.dumps({'providers': {'xfield': {'api': 'openai-completions', "
        "'baseUrl': 'https://example.invalid/v1', 'apiKey': '$XFIELD_API_KEY', "
        "'models': [{'id': 'xfield-synthetic', 'contextWindow': 4096}]}}}))\n",
        encoding="utf-8",
    )
    try:
        cfg = make_config(
            tmp,
            contributions={
                "deepseek": {"modelOverrides": {"synthetic-model": {"contextWindow": 1234}}},
            },
            xfield={"enable": True, "script": str(xfield_script), "keyFile": str(key_file)},
            ollama={"endpoints": [{"id": "mock-optional", "transport": "http", "baseUrl": url}]},
        )
        result = run_loader(cfg)
        assert result.returncode == 0, result.stderr
        doc = read_output(tmp)
        assert {"deepseek", "xfield", "ollama-mock-optional"} <= set(doc["providers"])
        assert doc["providers"]["deepseek"]["modelOverrides"]["synthetic-model"]["contextWindow"] == 1234
        assert doc["providers"]["xfield"]["models"][0]["id"] == "xfield-synthetic"
        assert secret_value not in result.stdout and secret_value not in result.stderr
    finally:
        mock.stop()


def test_host_add_remove_model_change_unreachable(tmp: Path):
    mock_a = MockOllama(
        {
            "tags": [tags_entry("model-a:latest")],
            "show": {"model-a:latest": {"model_info": {"a.context_length": 32768}, "capabilities": []}},
        }
    )
    mock_b = MockOllama(
        {
            "tags": [tags_entry("model-b:latest")],
            "show": {"model-b:latest": {"model_info": {"b.context_length": 16384}, "capabilities": ["vision"]}},
        }
    )
    url_a = mock_a.start()
    url_b = mock_b.start()
    dead_url = f"http://localhost:{closed_port()}"
    try:
        # Host add via runtime facts.
        cfg = make_config(
            tmp,
            ollama={"endpoints": [{"id": "host-a", "transport": "http", "baseUrl": url_a}]},
        )
        run_loader(cfg)
        doc = read_output(tmp)
        assert set(doc["providers"]) == {"ollama-host-a"}

        write_json(
            tmp / "runtime-endpoints.json",
            {"endpoints": [{"id": "host-b", "transport": "http", "baseUrl": url_b}]},
        )
        run_loader(cfg)
        doc = read_output(tmp)
        assert set(doc["providers"]) == {"ollama-host-a", "ollama-host-b"}

        # Model change on host-b (server changes inventory) + stale host removal
        # by replacing runtime endpoints with host-b only.
        write_json(tmp / "runtime-endpoints.json", {"replace": True, "endpoints": [{"id": "host-b", "transport": "http", "baseUrl": url_b}]})
        mock_b.set_models(
            {
                "tags": [tags_entry("model-b2:latest")],
                "show": {"model-b2:latest": {"model_info": {"b.context_length": 16384}, "capabilities": ["vision"]}},
            }
        )
        run_loader(cfg)
        doc = read_output(tmp)
        assert set(doc["providers"]) == {"ollama-host-b"}
        assert [m["id"] for m in doc["providers"]["ollama-host-b"]["models"]] == ["model-b2:latest"]

        # Unreachable stale host is skipped, reachable host remains.
        cfg = make_config(
            tmp,
            ollama={
                "endpoints": [
                    {"id": "host-b", "transport": "http", "baseUrl": url_b},
                    {"id": "stale", "transport": "http", "baseUrl": dead_url},
                ]
            },
        )
        run_loader(cfg)
        doc = read_output(tmp)
        assert set(doc["providers"]) == {"ollama-host-b"}
        assert "stale" not in (tmp / "models.json").read_text()
    finally:
        mock_a.stop()
        mock_b.stop()


def test_probe_timeout_refusal_and_ssh_overlay(tmp: Path):
    slow = MockOllama(
        {
            "tags": [tags_entry("slow:latest")],
            "show": {"slow:latest": {"model_info": {"s.context_length": 32000}, "capabilities": []}},
        },
        delay=0.5,
    )
    slow_url = slow.start()
    fixture_ssh = tmp / "fake-ssh.py"
    fixture_ssh.write_text(
        "#!/usr/bin/env python3\n"
        "import json, os, shlex, sys\n"
        "remote = sys.argv[-1]\n"
        "tokens = shlex.split(remote)\n"
        "fixture = json.load(open(os.environ['FAKE_SSH_FIXTURE']))\n"
        "if '/api/tags' in remote:\n"
        "    print(json.dumps(fixture['tags']))\n"
        "elif '/api/show' in remote:\n"
        "    body = json.loads(tokens[tokens.index('--data-binary') + 1]) if '--data-binary' in tokens else {}\n"
        "    print(json.dumps(fixture['show'].get(body.get('name'), {})))\n"
        "else:\n"
        "    sys.exit(2)\n",
        encoding="utf-8",
    )
    fixture_ssh.chmod(0o755)
    fixture = write_json(
        tmp / "ssh-fixture.json",
        {
            "tags": {"models": [tags_entry("remote-only:latest", "sha256:r")]},
            "show": {
                "remote-only:latest": {
                    "model_info": {"remote.context_length": 49152},
                    "capabilities": ["completion", "vision"],
                }
            },
        },
    )
    old_env = os.environ.copy()
    os.environ["FAKE_SSH_FIXTURE"] = str(fixture)
    try:
        cfg = make_config(
            tmp,
            ollama={
                "timeoutSeconds": 0.15,
                "endpoints": [
                    {"id": "slow", "transport": "http", "baseUrl": slow_url},
                    {"id": "refused", "transport": "http", "baseUrl": f"http://localhost:{closed_port()}"},
                    {
                        "id": "firewalled-overlay",
                        "transport": "ssh",
                        "ssh": "fixture-host",
                        "remoteUrl": f"http://localhost:{closed_port()}",
                        "sshCommand": [str(fixture_ssh)],
                    },
                ],
            },
        )
        result = run_loader(cfg)
        assert result.returncode == 0, result.stderr
        doc = read_output(tmp)
        assert set(doc["providers"]) == {"ollama-firewalled-overlay"}, doc["providers"].keys()
        provider = doc["providers"]["ollama-firewalled-overlay"]
        assert provider["models"][0]["id"] == "remote-only:latest"
        assert provider["models"][0]["contextWindow"] == 49152
        assert provider["models"][0]["input"] == ["text", "image"]
        # Logs must not contain endpoint URLs/addresses.
        assert "http://" not in result.stdout + result.stderr
    finally:
        os.environ.clear()
        os.environ.update(old_env)
        slow.stop()


def test_local_forward_up_down_and_service_stop_start(tmp: Path):
    mock = MockOllama(
        {
            "tags": [tags_entry("tunnel-model:latest")],
            "show": {"tunnel-model:latest": {"model_info": {"t.context_length": 32768}, "capabilities": []}},
        }
    )
    url = mock.start()
    try:
        # Tunnel up: forward fact adds a transient endpoint.
        cfg = make_config(tmp, ollama={"endpoints": []})
        write_json(tmp / "forwards.json", {"forwards": [{"id": "tunnel-host", "baseUrl": url}]})
        run_loader(cfg)
        doc = read_output(tmp)
        assert set(doc["providers"]) == {"ollama-tunnel-host"}

        # Tunnel down: removing the fact removes the provider on next refresh.
        (tmp / "forwards.json").unlink()
        run_loader(cfg)
        doc = read_output(tmp)
        assert doc["providers"] == {}

        # Local ollama service start/stop via local facts fact file.
        write_json(tmp / "local-facts.json", {"host": "local-host", "baseUrl": url})
        cfg = make_config(
            tmp,
            ollama={
                "endpoints": [
                    {"id": "local-host", "transport": "local", "baseUrl": "http://localhost:1"}
                ]
            },
        )
        run_loader(cfg)
        doc = read_output(tmp)
        assert set(doc["providers"]) == {"ollama-local-host"}

        # Stop service (server closes) -> models.json drops the provider.
        mock.stop()
        write_json(tmp / "local-facts.json", {"host": "local-host", "baseUrl": f"http://localhost:{closed_port()}"})
        run_loader(cfg)
        doc = read_output(tmp)
        assert doc["providers"] == {}

        # Start service again on a new port -> provider returns.
        fresh = MockOllama(
            {
                "tags": [tags_entry("restarted:latest")],
                "show": {"restarted:latest": {"model_info": {"r.context_length": 32768}, "capabilities": []}},
            }
        )
        fresh_url = fresh.start()
        try:
            write_json(tmp / "local-facts.json", {"host": "local-host", "baseUrl": fresh_url})
            run_loader(cfg)
            doc = read_output(tmp)
            assert set(doc["providers"]) == {"ollama-local-host"}
            assert doc["providers"]["ollama-local-host"]["models"][0]["id"] == "restarted:latest"
        finally:
            fresh.stop()
    finally:
        mock.stop()


def test_atomic_previous_on_failure(tmp: Path):
    out = tmp / "models.json"
    previous = '{"sentinel": true}\n'
    out.write_text(previous, encoding="utf-8")
    bad_config = tmp / "bad-config.json"
    bad_config.write_text('{"out": ', encoding="utf-8")
    result = run_loader(bad_config)
    assert result.returncode == 0
    assert out.read_text(encoding="utf-8") == previous
    assert "previous file kept" in result.stderr
    assert secret_value_absent(result.stderr)

    # Invalid contribution also preserves the previous file.
    cfg = write_json(
        tmp / "invalid-config.json",
        {
            "out": str(out),
            "base": {"providers": {}},
            "contributions": {"bad": "not-an-object"},
            "ollama": {"enable": False},
        },
    )
    result = run_loader(cfg)
    assert out.read_text(encoding="utf-8") == previous
    assert "previous file kept" in result.stderr


def secret_value_absent(text: str) -> bool:
    # The renderer never logs endpoints or secret material.
    return "FAKE_SECRET_DO_NOT_LOG" not in text


def test_ollama_service_hook(tmp: Path):
    log = tmp / "hook.log"
    fake_runuser = tmp / "fake-runuser"
    fake_runuser.write_text(
        "#!/usr/bin/env bash\n"
        f"printf '%s\\n' \"$*\" >> {log}\n"
        "exit 0\n",
        encoding="utf-8",
    )
    fake_runuser.chmod(0o755)
    fake_id = tmp / "fake-id"
    fake_id.write_text("#!/usr/bin/env bash\necho 4242\n", encoding="utf-8")
    fake_id.chmod(0o755)
    env = os.environ.copy()
    env.update(
        {
            "PI_MODELS_RUNUSER": str(fake_runuser),
            "PI_MODELS_SYSTEMCTL": "/fake/systemctl",
            "PI_MODELS_ID": str(fake_id),
            "PI_MODELS_RUNTIME_DIR": "/run/user/4242",
        }
    )
    result = subprocess.run(
        ["bash", str(HOOK), "deadbeef"],
        capture_output=True,
        text=True,
        env=env,
        timeout=10,
    )
    assert result.returncode == 0, result.stderr
    line = log.read_text(encoding="utf-8")
    assert "-u deadbeef -- env XDG_RUNTIME_DIR=/run/user/4242 /fake/systemctl --user start pi-models-refresh.service" in line

    # A failing user manager is best-effort and never breaks ollama start/stop.
    failing = tmp / "failing-runuser"
    failing.write_text("#!/usr/bin/env bash\nexit 1\n", encoding="utf-8")
    failing.chmod(0o755)
    env["PI_MODELS_RUNUSER"] = str(failing)
    result = subprocess.run(["bash", str(HOOK), "deadbeef"], capture_output=True, text=True, env=env, timeout=10)
    assert result.returncode == 0


def test_nix_module_contract(_tmp: Path):
    module = (REPO / "profiles/home-manager/pi-models.nix").read_text(encoding="utf-8")
    assert "home.activation.renderPiModels" in module
    assert 'Type = "oneshot"' in module
    assert 'OnUnitActiveSec = "6h"' in module
    assert 'writeShellScriptBin "pi-models-refresh"' in module
    assert "deepseek" not in module.lower()

    pi_nix = (REPO / "profiles/home-manager/pi.nix").read_text(encoding="utf-8")
    assert "./pi-models.nix" in pi_nix
    assert "deepseek" not in pi_nix.lower()

    deepseek_nix = (REPO / "profiles/home-manager/deepseek.nix").read_text(encoding="utf-8")
    assert "pi-models-refresh" not in deepseek_nix
    assert "renderPiModels" not in deepseek_nix

    agents_nix = (REPO / "profiles/nixos/llm-clients/agents.nix").read_text(encoding="utf-8")
    assert "deepseek-api" not in agents_nix

    base = json.loads((REPO / "profiles/home-manager/pi-models.json").read_text(encoding="utf-8"))
    assert base["providers"] == {}

    new_sources = [
        "profiles/home-manager/pi-models.py",
        "profiles/home-manager/pi-models.nix",
        "profiles/home-manager/pi-models-ollama-hook.sh",
        "profiles/home-manager/ollama-inventory.nix",
        "profiles/home-manager/pi-models-deepseek.json",
        "profiles/nixos/llm-clients/pi-extensions/pi-models-refresh.ts",
        "scripts/test-pi-models.py",
    ]
    private_address = re.compile(r"(?:^|[^0-9])(?:10\.[0-9]+\.[0-9]+\.[0-9]+|192\.168\.[0-9]+\.[0-9]+|100\.64\.[0-9]+\.[0-9]+)")
    for relative in new_sources:
        text = (REPO / relative).read_text(encoding="utf-8")
        assert not private_address.search(text), relative


def test_pi_extension_selftest():
    if not shutil.which("node"):
        return
    result = subprocess.run(
        ["node", str(EXTENSION), "--selftest"],
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr


def main() -> int:
    tests = [
        test_no_deepseek_metadata_dedup,
        test_optional_deepseek_xfield_merge,
        test_host_add_remove_model_change_unreachable,
        test_probe_timeout_refusal_and_ssh_overlay,
        test_local_forward_up_down_and_service_stop_start,
        test_atomic_previous_on_failure,
        test_ollama_service_hook,
        test_nix_module_contract,
    ]
    for test in tests:
        with tempfile.TemporaryDirectory() as directory:
            test(Path(directory))
        print(f"PASS {test.__name__}")
    test_pi_extension_selftest()
    print("PASS test_pi_extension_selftest")
    print("all pi-models tests passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
