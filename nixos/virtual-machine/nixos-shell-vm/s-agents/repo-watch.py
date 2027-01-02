#!/usr/bin/env python3
"""Periodic mirror/fetch watcher for every esp0xdeadbeef repository on s-agents.

Clones missing repositories into the persistent github directory and fetches
existing checkouts. A clean checkout on its default branch is fast-forwarded;
dirty, diverged, or non-default-branch work is never discarded.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path


@dataclass
class Config:
    owner: str
    root: Path
    state_file: Path
    gh_token_file: Path
    gh_bin: str = "gh"
    git_bin: str = "git"
    extra_repos: tuple[str, ...] = ()


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def load_config() -> Config:
    return Config(
        owner=os.environ.get("REPO_WATCHER_OWNER", "esp0xdeadbeef"),
        root=Path(os.environ.get("REPO_WATCHER_ROOT", "/persist/home/deadbeef/github")),
        state_file=Path(
            os.environ.get("REPO_WATCHER_STATE", "/persist/agent-queue/repo-sync-state.json")
        ),
        gh_token_file=Path(
            os.environ.get("REPO_WATCHER_GH_TOKEN_FILE", "/run/secrets/gh-token")
        ),
        gh_bin=os.environ.get("REPO_WATCHER_GH_BIN", "gh"),
        git_bin=os.environ.get("REPO_WATCHER_GIT_BIN", "git"),
        extra_repos=tuple(
            name.strip()
            for name in re.split(r"[,\s]+", os.environ.get("REPO_WATCHER_EXTRA_REPOS", ""))
            if name.strip()
        ),
    )


def run(
    cmd: list[str],
    *,
    env: dict[str, str],
    timeout: int = 300,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        env=env,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


def build_env(cfg: Config) -> dict[str, str]:
    env = os.environ.copy()
    env.setdefault("HOME", "/home/deadbeef")
    env["PATH"] = (
        "/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:"
        + env.get("PATH", "/usr/bin:/bin")
    )
    if cfg.gh_token_file.is_file() and not env.get("GH_TOKEN"):
        token = cfg.gh_token_file.read_text(encoding="utf-8").strip()
        env["GH_TOKEN"] = token
        env["GITHUB_TOKEN"] = token
    return env


def list_repos(cfg: Config, env: dict[str, str]) -> list[dict]:
    p = run(
        [
            cfg.gh_bin,
            "repo",
            "list",
            cfg.owner,
            "--limit",
            "1000",
            "--json",
            "name,isArchived,isFork,defaultBranchRef,url",
        ],
        env=env,
        timeout=120,
    )
    if p.returncode != 0:
        raise RuntimeError(f"gh repo list {cfg.owner} failed: {p.stderr.strip() or p.stdout.strip()}")
    data = json.loads(p.stdout or "[]")
    if not isinstance(data, list):
        raise RuntimeError("gh repo list returned non-list JSON")
    return sorted(
        (r for r in data if isinstance(r, dict) and isinstance(r.get("name"), str)),
        key=lambda r: r["name"],
    )


def default_branch(repo: dict) -> str:
    ref = repo.get("defaultBranchRef")
    if isinstance(ref, dict) and isinstance(ref.get("name"), str) and ref["name"]:
        return ref["name"]
    return "main"


def sync_one(cfg: Config, repo: dict, env: dict[str, str]) -> dict:
    name = repo["name"]
    dest = cfg.root / name
    branch = default_branch(repo)
    result: dict = {"name": name, "path": str(dest), "branch": branch}

    if dest.exists():
        if not (dest / ".git").exists():
            result.update(action="error", error="destination exists but is not a git repository")
            return result
        p = run(
            [cfg.git_bin, "-C", str(dest), "fetch", "--prune", "--tags", "origin"],
            env=env,
            timeout=300,
        )
        if p.returncode != 0:
            result.update(action="error", error=f"fetch failed: {p.stderr.strip() or p.stdout.strip()}")
            return result

        current = run(
            [cfg.git_bin, "-C", str(dest), "symbolic-ref", "--quiet", "--short", "HEAD"],
            env=env,
            timeout=30,
        ).stdout.strip()
        dirty_paths: set[str] = set()
        status = run(
            [cfg.git_bin, "-C", str(dest), "status", "--porcelain"],
            env=env,
            timeout=60,
        )
        for line in status.stdout.splitlines():
            path = line[3:].strip()
            if " -> " in path:
                old_path, new_path = path.split(" -> ", 1)
                dirty_paths.update({old_path.strip(), new_path.strip()})
            elif path:
                dirty_paths.add(path)
        dirty = bool(dirty_paths)

        if current == branch:
            has_remote = run(
                [
                    cfg.git_bin,
                    "-C",
                    str(dest),
                    "rev-parse",
                    "--verify",
                    "--quiet",
                    f"refs/remotes/origin/{branch}",
                ],
                env=env,
                timeout=30,
            )
            if has_remote.returncode == 0:
                ahead = run(
                    [
                        cfg.git_bin,
                        "-C",
                        str(dest),
                        "rev-list",
                        "--count",
                        f"origin/{branch}..{branch}",
                    ],
                    env=env,
                    timeout=60,
                ).stdout.strip()
                if ahead == "0":
                    # A dirty checkout may still fast-forward when the local
                    # modifications touch paths the incoming commits do not.
                    # This keeps the persistent agent checkout/queue current
                    # without discarding local work.
                    incoming_paths: set[str] = set()
                    if dirty:
                        incoming = run(
                            [
                                cfg.git_bin,
                                "-C",
                                str(dest),
                                "diff",
                                "--name-only",
                                f"HEAD..origin/{branch}",
                            ],
                            env=env,
                            timeout=60,
                        )
                        incoming_paths = {
                            line.strip()
                            for line in incoming.stdout.splitlines()
                            if line.strip()
                        }
                    if not dirty or not (dirty_paths & incoming_paths):
                        ff = run(
                            [
                                cfg.git_bin,
                                "-C",
                                str(dest),
                                "merge",
                                "--ff-only",
                                f"origin/{branch}",
                            ],
                            env=env,
                            timeout=120,
                        )
                        if ff.returncode == 0:
                            result["action"] = "fetched+fast-forwarded"
                            if dirty:
                                result["note"] = (
                                    "dirty unrelated working tree preserved"
                                )
                        else:
                            result.update(
                                action="fetched",
                                note=f"fast-forward skipped: {ff.stderr.strip() or ff.stdout.strip()}",
                            )
                        return result

        result["action"] = "fetched"
        if current != branch:
            result["note"] = f"on branch {current or 'detached'}"
        elif dirty:
            result["note"] = "dirty working tree preserved"
        else:
            result["note"] = "local commits preserved"
        return result

    cfg.root.mkdir(parents=True, exist_ok=True)
    p = run(
        [cfg.gh_bin, "repo", "clone", f"{cfg.owner}/{name}", str(dest)],
        env=env,
        timeout=600,
    )
    if p.returncode != 0:
        # Private repos explicitly listed for the agent may not be visible to
        # the restricted GitHub API token; the s-agents SSH identity can still
        # clone them. Never fall back to another host's credentials.
        if dest.exists():
            shutil.rmtree(dest, ignore_errors=True)
        p = run(
            [
                cfg.git_bin,
                "clone",
                f"ssh://git@github.com/{cfg.owner}/{name}.git",
                str(dest),
            ],
            env=env,
            timeout=600,
        )
        if p.returncode != 0:
            result.update(action="error", error=f"clone failed: {p.stderr.strip() or p.stdout.strip()}")
            return result
    result["action"] = "cloned"
    return result


def sync_all(cfg: Config) -> dict:
    env = build_env(cfg)
    cfg.root.mkdir(parents=True, exist_ok=True)
    repos = list_repos(cfg, env)
    known = {str(repo.get("name")) for repo in repos}
    for name in cfg.extra_repos:
        if name in known:
            continue
        repos.append({"name": name, "defaultBranchRef": {"name": "main"}})
        known.add(name)
    results = [sync_one(cfg, repo, env) for repo in repos]
    state = {
        "timestamp": now(),
        "owner": cfg.owner,
        "root": str(cfg.root),
        "total": len(results),
        "errors": sum(1 for r in results if r.get("action") == "error"),
        "repos": results,
    }
    cfg.state_file.parent.mkdir(parents=True, exist_ok=True)
    tmp = cfg.state_file.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    tmp.replace(cfg.state_file)
    return state


def selftest() -> int:
    work = Path(tempfile.mkdtemp(prefix="repo-watch-selftest-"))
    try:
        env = os.environ.copy()
        env["GIT_AUTHOR_NAME"] = "repo-watch-selftest"
        env["GIT_AUTHOR_EMAIL"] = "selftest@example.invalid"
        env["GIT_COMMITTER_NAME"] = "repo-watch-selftest"
        env["GIT_COMMITTER_EMAIL"] = "selftest@example.invalid"
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_SYSTEM"] = "/dev/null"

        remote = work / "remotes" / "alpha.git"
        remote.parent.mkdir(parents=True)
        subprocess.run(["git", "init", "--bare", "-q", "-b", "main", str(remote)], env=env, check=True)
        seed = work / "seed"
        subprocess.run(["git", "clone", "-q", str(remote), str(seed)], env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        (seed / "README.md").write_text("v1\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(seed), "add", "-A"], env=env, check=True)
        subprocess.run(["git", "-C", str(seed), "commit", "-q", "-m", "v1"], env=env, check=True)
        subprocess.run(["git", "-C", str(seed), "branch", "-M", "main"], env=env, check=True)
        subprocess.run(["git", "-C", str(seed), "push", "-q", "-u", "origin", "main"], env=env, check=True)
        subprocess.run(
            ["git", "-C", str(remote), "symbolic-ref", "HEAD", "refs/heads/main"],
            env=env,
            check=True,
        )

        gh = work / "fake-gh"
        gh.write_text(
            f"""#!/bin/sh
set -eu
if [ "$1" = "repo" ] && [ "$2" = "list" ]; then
  printf '%s\\n' '[{{"name":"alpha","isArchived":false,"isFork":false,"defaultBranchRef":{{"name":"main"}},"url":"https://example.invalid/alpha"}}]'
  exit 0
fi
if [ "$1" = "repo" ] && [ "$2" = "clone" ]; then
  # args: repo clone owner/name dest
  git clone -q "{remote}" "$4"
  exit 0
fi
echo "unexpected fake gh args: $*" >&2
exit 2
""",
            encoding="utf-8",
        )
        gh.chmod(0o755)

        root = work / "github"
        state_file = work / "state.json"
        cfg = Config(
            owner="esp0xdeadbeef",
            root=root,
            state_file=state_file,
            gh_token_file=work / "missing-token",
            gh_bin=str(gh),
            git_bin="git",
        )
        os.environ.update({"PATH": env["PATH"]})
        first = sync_all(cfg)
        assert first["total"] == 1 and first["errors"] == 0, first
        assert first["repos"][0]["action"] == "cloned", first
        assert (root / "alpha" / "README.md").read_text(encoding="utf-8") == "v1\n"

        # New remote commit: clean default branch fast-forwards.
        (seed / "README.md").write_text("v2\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(seed), "commit", "-q", "-am", "v2"], env=env, check=True)
        subprocess.run(["git", "-C", str(seed), "push", "-q", "origin", "main"], env=env, check=True)
        second = sync_all(cfg)
        assert second["repos"][0]["action"] == "fetched+fast-forwarded", second
        assert (root / "alpha" / "README.md").read_text(encoding="utf-8") == "v2\n"

        # Dirty local edit plus remote commit: fetch happens, local work stays.
        (root / "alpha" / "README.md").write_text("local work\n", encoding="utf-8")
        (seed / "README.md").write_text("v3\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(seed), "commit", "-q", "-am", "v3"], env=env, check=True)
        subprocess.run(["git", "-C", str(seed), "push", "-q", "origin", "main"], env=env, check=True)
        third = sync_all(cfg)
        assert third["repos"][0]["action"] == "fetched", third
        assert "dirty" in third["repos"][0].get("note", ""), third
        assert (root / "alpha" / "README.md").read_text(encoding="utf-8") == "local work\n"

        # Dirty change on an unrelated path: fast-forward the clean paths while
        # preserving the local modification (no overlap with incoming files).
        subprocess.run(
            ["git", "-C", str(root / "alpha"), "checkout", "--", "README.md"],
            env=env,
            check=True,
        )
        (root / "alpha" / "local.lock").write_text("local dirty\n", encoding="utf-8")
        (seed / "README.md").write_text("v4\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(seed), "commit", "-q", "-am", "v4"], env=env, check=True)
        subprocess.run(["git", "-C", str(seed), "push", "-q", "origin", "main"], env=env, check=True)
        fourth = sync_all(cfg)
        assert fourth["repos"][0]["action"] == "fetched+fast-forwarded", fourth
        assert (root / "alpha" / "README.md").read_text(encoding="utf-8") == "v4\n"
        assert (root / "alpha" / "local.lock").read_text(encoding="utf-8") == "local dirty\n"

        # A directory that is not a git repo must not be deleted or overwritten.
        (root / "beta").mkdir()
        (root / "beta" / "keep.txt").write_text("keep\n", encoding="utf-8")
        os.environ["REPO_WATCHER_OWNER"] = cfg.owner
        result = sync_one(
            cfg,
            {"name": "beta", "defaultBranchRef": {"name": "main"}},
            build_env(cfg),
        )
        assert result["action"] == "error", result
        assert (root / "beta" / "keep.txt").read_text(encoding="utf-8") == "keep\n"

        print("repo-watch self-test passed: clone, fetch/ff, dirty-preserve, dirty-unrelated-ff, non-git safety")
        return 0
    except Exception as exc:
        print(f"repo-watch self-test FAILED: {exc}", file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--selftest", action="store_true", help="run hermetic self-test")
    args = parser.parse_args()
    if args.selftest:
        return selftest()

    cfg = load_config()
    try:
        state = sync_all(cfg)
    except Exception as exc:
        print(f"[{now()}] repo-watch failed: {exc}", file=sys.stderr)
        return 1
    for repo in state["repos"]:
        note = f" ({repo['note']})" if repo.get("note") else ""
        error = f": {repo['error']}" if repo.get("error") else ""
        print(f"[{now()}] {repo['name']}: {repo['action']}{note}{error}")
    return 0 if state["errors"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
