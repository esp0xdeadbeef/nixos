#!/usr/bin/env python3
"""Suggest newer Ollama models that fit each inference host's VRAM.

The model sets are curated in `profiles/nixos/llm/model-sets.nix`, and
`services.ollama.syncModels` prunes anything that is not declared there.  This
script finds new model families on ollama.com and picks the tag that fits each
host so the curating does not require browsing the library by hand.

Targets and their VRAM:

  * `s-tau` (the `s-llm-inference` VM, heavy model set): 16 GiB.  The Tesla
    P100 is passed through to the VM, so the host itself has no nvidia-smi to
    probe; the value is declared here.
  * `l-envil` (heavy model set): probed over SSH at 100.64.0.13 with
    `nvidia-smi`.
  * `l-esp` (workstation model set): probed locally with `nvidia-smi`.

For each target the script walks `https://ollama.com/search?o=newest&c=local`
plus the `q=abliterated` search (namespaced community derivatives such as
`huihui_ai/...`; disable with `--skip-abliterated-search`), skips families
already present in that host's declared model set, fetches the model's `/tags`
page, and chooses the largest parameter family that fits the usable VRAM
budget at the best available quantisation (q4_K_M preferred, like the existing
lists).  MLX-only tags are ignored: these hosts run CUDA.

Suggested tags are then provenance-checked before being reported:

  * registry manifest `curl --head` against `registry.ollama.ai` (a tag whose
    manifest 404s or is unreachable is dropped);
  * Hugging Face model source (linked from the Ollama model page): HF malware
    scan status via `/api/models/<id>/scan` and the repo tree.  Any
    `filesWithIssues` entry or pickle/executable model file (`.pkl`, `.pt`,
    `.bin`, ...) drops the candidate.  Note this is ClamAV malware scanning of
    files <2 GiB plus a format check -- it does NOT detect behavioural weight
    backdoors; weights can still be poisoned even in a `safetensors` repo.
    A pending scan is reported as `pending`; there is no authoritative online
    "is this model backdoored" oracle, only provenance/signal checks;
  * Reputation is established by ANY of these signals (they are heuristics,
    not a backdoor guarantee):
      - GitHub source repo stars >= `--min-stars` (default 100), resolved from
        model-card links or repo search;
      - Hugging Face model/GGUF likes >= `--min-hf-likes` (default 100);
      - Hugging Face model/GGUF downloads >= `--min-hf-downloads` (default
        1000);
      - Ollama model-page pull count >= `--min-ollama-downloads` (default
        5000).
    The HF signals matter for abliterated/derivative namespaces such as
    `huihui_ai/...` that have no GitHub repo of their own; HF collection links
    on the Ollama page are resolved through the HF collections API to find
    those model ids.  Candidates with no signal are dropped.

All HTTP requests (search, tag pages, HF, GitHub API, HEAD checks) are spaced
by `--request-delay` seconds (default 1s) so scraping stays polite.  Set
`GITHUB_TOKEN` to raise the GitHub API rate limit (the CI workflow passes the
actions token).

The output is a report plus ready-to-paste Nix lines; it never edits
`model-sets.nix` itself, because each entry carries hand-written provenance
comments (gated repos, abliterated mirrors, quant caveats) that a scraper
cannot invent.  Review the suggestions, add the useful ones, commit them.

The `.github/workflows/ollama-models-scrape.yml` workflow runs the same scrape
on a schedule with `--no-probe` (CI has no GPU and no mesh SSH), publishing the
report in the run summary and as an artifact.

Usage:
  scripts/ollama-models-scrape.py
  scripts/ollama-models-scrape.py --days 30 --format nix
  scripts/ollama-models-scrape.py --format json
  scripts/ollama-models-scrape.py --no-probe --output-dir /tmp/ollama-scrape
"""

from __future__ import annotations

import argparse
import datetime as dt
import html
import json
import math
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

SEARCH_URL = "https://ollama.com/search"
OLLAMA_URL = "https://ollama.com"
HF_README_URL = "https://huggingface.co/{model}/raw/main/README.md"
GITHUB_API_URL = "https://api.github.com"
REGISTRY_MANIFEST_URL = "https://registry.ollama.ai/v2/{path}/manifests/{tag}"
USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64) ollama-models-scrape/1"

# (target name, ollama host using the set, model-set key, vram source, fallback GiB)
#
# A vram source is `fixed:<GiB>`, `local`, or `ssh:<destination>`.  The fallback
# is used with --no-probe (CI runners have neither a GPU nor mesh SSH access);
# 8 GiB is l-envil's RTX 4070 Laptop (8188 MiB), 4 GiB is l-esp's RTX A1000
# Laptop (4096 MiB).
TARGETS = [
    ("s-tau", "s-llm-inference", "heavy", "fixed:16", 16.0),
    ("l-envil", "l-envil", "heavy", "ssh:deadbeef@100.64.0.13", 8.0),
    ("l-esp", "l-esp", "workstation", "local", 4.0),
]

# Lower is better.  Matches the conventions in model-sets.nix: explicit q4_K_M
# tags are standard, a bare model tag is the author's default quant, and
# fp16/bf16 are only a last resort.
QUANT_RANK = {
    "q4_k_m": 0,
    "q4_k_s": 1,
    "q5_k_m": 2,
    "q5_k_s": 3,
    "q6_k": 4,
    "default": 5,
    "q8_0": 6,
    "q3_k_m": 7,
    "q3_k_s": 8,
    "q2_k": 9,
    "iq4_xs": 10,
    "iq4_nl": 10,
    "q4_0": 10,
    "q4_1": 10,
    "int8": 11,
    "int4": 12,
    "fp16": 13,
    "bf16": 14,
    "f16": 14,
}

QUANT_TOKENS = set(QUANT_RANK) - {"default"}
QUANT_RE = re.compile(
    r"(?<![a-z0-9])("
    + "|".join(sorted((re.escape(q) for q in QUANT_TOKENS), key=len, reverse=True))
    + r")(?![a-z0-9])",
    re.IGNORECASE,
)

CARD_RE = re.compile(r'<li\b[^>]*class="border-t[^"]*"[^>]*>(.*?)</li>', re.S)
TAG_ANCHOR_RE = re.compile(
    r'<a href="/library/[^"]+" class="md:hidden flex flex-col.*?</a>', re.S
)
TAG_BODY_RE = re.compile(r"<[^>]+>")
SPACE_RE = re.compile(r"\s+")
SIZE_RE = re.compile(r"([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB)")
PARAM_RE = re.compile(r"^e?([0-9]+(?:\.[0-9]+)?)b$")


@dataclass(frozen=True)
class Target:
    name: str
    ollama_host: str
    model_set: str
    vram_source: str
    vram_gib: float = 0.0
    vram_note: str = ""


@dataclass(frozen=True)
class SearchCard:
    name: str
    updated: dt.date | None
    capabilities: tuple[str, ...]
    params: tuple[str, ...]
    description: str


@dataclass(frozen=True)
class Tag:
    ref: str
    size_gib: float | None
    is_mlx: bool
    context: str
    age: str


@dataclass
class Candidate:
    target: str
    ollama_host: str
    model_set: str
    ref: str
    size_gib: float
    vram_gib: float
    updated: dt.date | None
    source_repo: str
    stars: int
    hf_model: str | None
    hf_scan: str
    hf_verified_org: bool | None
    hf_likes: int | None
    hf_downloads: int | None
    ollama_downloads: int | None
    capabilities: tuple[str, ...] = field(default_factory=tuple)
    description: str = ""

    def as_json(self) -> dict:
        return {
            "target": self.target,
            "ollama_host": self.ollama_host,
            "model_set": self.model_set,
            "ref": self.ref,
            "size_gib": round(self.size_gib, 2),
            "vram_gib": round(self.vram_gib, 2),
            "updated": self.updated.isoformat() if self.updated else None,
            "source_repo": self.source_repo,
            "stars": self.stars,
            "hf_model": self.hf_model,
            "hf_scan": self.hf_scan,
            "hf_verified_org": self.hf_verified_org,
            "hf_likes": self.hf_likes,
            "hf_downloads": self.hf_downloads,
            "ollama_downloads": self.ollama_downloads,
            "capabilities": list(self.capabilities),
            "description": self.description,
        }


def ollama_path(identifier: str) -> str:
    """URL path for an Ollama model id: library models vs namespaced ones."""
    return identifier if "/" in identifier else f"library/{identifier}"


def parse_compact_count(value: str) -> int | None:
    match = re.match(r"([0-9][0-9.,]*)\s*([KkMmBb]?)", value.strip())
    if not match:
        return None
    number = float(match.group(1).replace(",", ""))
    multiplier = {"k": 1e3, "m": 1e6, "b": 1e9}.get(match.group(2).lower(), 1.0)
    return int(number * multiplier)


def parse_ollama_downloads(page: str) -> int | None:
    match = re.search(r"([0-9][0-9.,]*\s*[KkMmBb]?)\s+Downloads", strip_html(page))
    return parse_compact_count(match.group(1)) if match else None


def squash(text: str) -> str:
    return SPACE_RE.sub(" ", text).strip()


def strip_html(fragment: str) -> str:
    return squash(html.unescape(TAG_BODY_RE.sub(" ", fragment)))


class Throttle:
    """Keep at least `delay` seconds between network requests."""

    def __init__(self, delay: float) -> None:
        self.delay = delay
        self._last: float | None = None

    def wait(self) -> None:
        if self.delay <= 0:
            return
        now = time.monotonic()
        if self._last is not None:
            remaining = self.delay - (now - self._last)
            if remaining > 0:
                time.sleep(remaining)
        self._last = time.monotonic()


def fetch(
    url: str,
    timeout: float,
    throttle: Throttle,
    hx_request: bool = False,
    allow_missing: bool = False,
) -> str | None:
    headers = {"User-Agent": USER_AGENT}
    if hx_request:
        # Ask for the htmx fragment: no page chrome, and the fragment carries
        # the next-page link instead of a redirect to page 1.
        headers["HX-Request"] = "true"

    last_error: Exception | None = None
    for attempt in range(1, 4):
        throttle.wait()
        request = urllib.request.Request(url, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                charset = response.headers.get_content_charset() or "utf-8"
                return response.read().decode(charset, "replace")
        except urllib.error.HTTPError as error:
            if allow_missing and error.code in (401, 403, 404, 410):
                return None
            last_error = error
            if attempt < 3:
                time.sleep(attempt)
        except (urllib.error.URLError, TimeoutError) as error:
            last_error = error
            if attempt < 3:
                time.sleep(attempt)
    raise RuntimeError(f"failed to fetch {url}: {last_error}")


def verify_manifest(
    ref: str,
    timeout: float,
    throttle: Throttle,
) -> tuple[bool, str]:
    """Confirm a tag exists in the Ollama registry with a HEAD request.

    The tags page is rendered separately from the registry manifest, so a tag
    can be listed while its manifest has been removed or replaced.  A failed
    HEAD means the suggested `ollama pull` would fail, so the candidate is
    dropped instead of being recommended.
    """
    family, _, tag = ref.partition(":")
    model_path = family if "/" in family else f"library/{family}"
    url = REGISTRY_MANIFEST_URL.format(
        path=urllib.parse.quote(model_path, safe="/"),
        tag=urllib.parse.quote(tag or "latest", safe=""),
    )
    throttle.wait()
    result = subprocess.run(
        [
            "curl",
            "--head",
            "--silent",
            "--show-error",
            "--location",
            "--fail",
            "--max-time",
            str(max(1, int(timeout))),
            "--header",
            "Accept: application/vnd.docker.distribution.manifest.v2+json",
            url,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip().splitlines()
        message = detail[0] if detail else f"curl exit {result.returncode}"
        return False, f"{ref}: {message}"
    return True, ""


def norm_tokens(value: str) -> list[str]:
    # Split camelCase too so "RecursiveSI" yields {recursive, si}.
    spaced = re.sub(r"(?<=[a-z0-9])(?=[A-Z])", " ", value)
    return re.findall(r"[a-z0-9]+", spaced.lower())


def normalize(value: str) -> str:
    return re.sub(r"[^a-z0-9]", "", value.lower())


def family_tokens(family: str) -> list[str]:
    return [token for token in norm_tokens(family) if len(token) >= 3 and not token.isdigit()]


def owner_related(owner: str, authors: set[str]) -> bool:
    owner_norm = normalize(owner)
    owner_tokens = {token for token in norm_tokens(owner) if len(token) >= 3}
    for author in authors:
        author_norm = normalize(author)
        if owner_norm == author_norm:
            return True
        if len(os.path.commonprefix([owner_norm, author_norm])) >= 6:
            return True
        author_tokens = {token for token in norm_tokens(author) if len(token) >= 3}
        if owner_tokens & author_tokens:
            return True
    return False


# Repos that appear in model cards as dependencies/infrastructure, not as the
# model's own source.  Without this, a vllm-sr model card linking
# vllm-project/vllm would look like a 98k-star source repo.
DEPENDENCY_REPO_NAMES = {
    "accelerate",
    "diffusers",
    "llama-cpp",
    "llama.cpp",
    "mlx",
    "ollama",
    "ollama-js",
    "ollama-python",
    "onnxruntime",
    "peft",
    "pytorch",
    "safetensors",
    "sglang",
    "tensorflow",
    "transformers",
    "vllm",
    "vllm-omni",
}


def extract_github_repos(text: str) -> set[str]:
    repos: set[str] = set()
    reserved = {
        "apps",
        "features",
        "login",
        "marketplace",
        "notifications",
        "orgs",
        "repos",
        "settings",
        "sponsors",
        "topics",
    }
    for match in re.finditer(
        r"https?://(?:www\.)?github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)",
        text,
    ):
        owner, name = match.group(1), match.group(2)
        if name.endswith(".git"):
            name = name[:-4]
        if owner.lower() in reserved or owner.lower() == "ollama":
            continue
        if not name or name in {".", ".."}:
            continue
        if name.lower() in DEPENDENCY_REPO_NAMES:
            continue
        repos.add(f"{owner}/{name}")
    return repos


def extract_hf_models(text: str) -> list[str]:
    ids: list[str] = []
    reserved = {
        "api",
        "blog",
        "changelog",
        "collections",
        "datasets",
        "docs",
        "models",
        "papers",
        "spaces",
    }
    for match in re.finditer(
        r"https?://(?:www\.)?huggingface\.co/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)",
        text,
    ):
        owner, repo = match.group(1), match.group(2)
        if owner.lower() in reserved:
            continue
        if repo.lower() in {"blob", "raw", "resolve"}:
            continue
        if repo.lower().endswith((".png", ".jpg", ".jpeg", ".svg", ".webp", ".gif")):
            continue
        model_id = f"{owner}/{repo}"
        if model_id not in ids:
            ids.append(model_id)
    return ids


def extract_hf_collections(text: str) -> list[str]:
    collections: list[str] = []
    for match in re.finditer(
        r"https?://(?:www\.)?huggingface\.co/collections/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)",
        text,
    ):
        collection = f"{match.group(1)}/{match.group(2)}"
        if collection not in collections:
            collections.append(collection)
    return collections


def repo_relevance(repo: str, authors: set[str], family: str) -> int:
    owner, name = repo.split("/", 1)
    score = 0
    if owner_related(owner, authors):
        score += 4
    fam = normalize(family)
    name_norm = normalize(name)
    if fam and (fam in name_norm or name_norm in fam):
        score += 3
    elif any(token in name_norm for token in family_tokens(family)):
        score += 2
    return score


def search_tokens(family: str) -> list[str]:
    tokens = family_tokens(family)
    result: list[str] = []
    # len >= 4: short tokens like "lfm"/"nano" match unrelated high-star repos.
    for token in tokens + [re.sub(r"[0-9]+$", "", token) for token in tokens]:
        if len(token) >= 4 and not token.isdigit() and token not in result:
            result.append(token)
    return result


PICKLE_FORMATS = (
    ".pkl",
    ".pickle",
    ".pth",
    ".ckpt",
    ".dill",
    ".joblib",
)


def is_risky_model_file(path: str) -> bool:
    lower = path.lower()
    name = lower.rsplit("/", 1)[-1]
    if lower.endswith(PICKLE_FORMATS):
        return True
    if lower.endswith((".pt", ".bin")):
        # Auxiliary tensors/patches (dflash/mask_embedding.pt, mtp-patch/*.bin)
        # are common in otherwise clean repos; flag whole-model pickle
        # checkpoints, and let the HF scan gate the rest.
        return name.startswith("pytorch_model") or name in {
            "model.pt",
            "model.bin",
            "weights.pt",
            "weights.bin",
            "pytorch.bin",
        }
    return False


@dataclass(frozen=True)
class SourceCheck:
    repo: str | None
    stars: int | None
    note: str
    hf_model: str | None
    hf_scan_done: bool | None
    hf_issues: tuple[tuple[str, str], ...]
    hf_unsafe_files: tuple[str, ...]
    hf_verified_org: bool | None
    hf_likes: int | None
    hf_downloads: int | None
    ollama_downloads: int | None


class TrustClient:
    """Resolve model provenance: GitHub stars and Hugging Face scan status."""

    def __init__(self, token: str | None, timeout: float, throttle: Throttle) -> None:
        self.token = token
        self.timeout = timeout
        self.throttle = throttle
        self.rate_limited = False
        self._repo_cache: dict[str, int | None] = {}
        self._search_cache: dict[str, tuple[str, int] | None] = {}
        self._hf_cache: dict[
            str,
            tuple[
                bool | None,
                tuple[tuple[str, str], ...],
                tuple[str, ...],
                int | None,
                int | None,
            ],
        ] = {}
        self._collection_cache: dict[str, list[str]] = {}
        self._org_cache: dict[str, bool | None] = {}

    def _get_github(self, path: str) -> dict | None:
        if self.rate_limited:
            return None
        headers = {
            "User-Agent": USER_AGENT,
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        self.throttle.wait()
        request = urllib.request.Request(GITHUB_API_URL + path, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=self.timeout) as response:
                return json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as error:
            if error.code in (403, 429):
                self.rate_limited = True
                print(
                    "warning: GitHub API rate limited; set GITHUB_TOKEN for star checks",
                    file=sys.stderr,
                )
            return None
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError):
            return None

    def _get_hf(self, url: str, timeout: float, throttle: Throttle) -> dict | None:
        text = fetch(url, timeout, throttle, allow_missing=True)
        if not text:
            return None
        try:
            data = json.loads(text)
        except json.JSONDecodeError:
            return None
        return data if isinstance(data, dict) else None

    def repo_stars(self, repo: str) -> int | None:
        key = repo.lower()
        if key in self._repo_cache:
            return self._repo_cache[key]
        data = self._get_github("/repos/" + urllib.parse.quote(repo, safe="/"))
        stars = data.get("stargazers_count") if isinstance(data, dict) else None
        result = int(stars) if isinstance(stars, int) else None
        self._repo_cache[key] = result
        return result

    def search_stars(self, token: str) -> tuple[str, int] | None:
        key = token.lower()
        if key in self._search_cache:
            return self._search_cache[key]
        query = urllib.parse.urlencode(
            {"q": f"{token} in:name", "sort": "stars", "order": "desc", "per_page": 10}
        )
        data = self._get_github("/search/repositories?" + query)
        best: tuple[str, int] | None = None
        items = data.get("items") if isinstance(data, dict) else None
        if isinstance(items, list):
            for item in items:
                if not isinstance(item, dict):
                    continue
                full_name = item.get("full_name")
                stars = item.get("stargazers_count")
                if not isinstance(full_name, str) or not isinstance(stars, int):
                    continue
                repo_name = full_name.split("/", 1)[-1]
                if key in norm_tokens(repo_name) and (best is None or stars > best[1]):
                    best = (full_name, stars)
        self._search_cache[key] = best
        return best

    def _hf_info(
        self, model_id: str, timeout: float, throttle: Throttle
    ) -> tuple[
        bool | None,
        tuple[tuple[str, str], ...],
        tuple[str, ...],
        int | None,
        int | None,
    ]:
        key = model_id.lower()
        if key in self._hf_cache:
            return self._hf_cache[key]

        quoted = urllib.parse.quote(model_id, safe="/")
        model_data = self._get_hf(
            f"https://huggingface.co/api/models/{quoted}", timeout, throttle
        )
        scan_data = self._get_hf(
            f"https://huggingface.co/api/models/{quoted}/scan", timeout, throttle
        )

        unsafe_files: list[str] = []
        likes: int | None = None
        downloads: int | None = None
        if isinstance(model_data, dict):
            raw_likes = model_data.get("likes")
            raw_downloads = model_data.get("downloads")
            likes = raw_likes if isinstance(raw_likes, int) else None
            downloads = raw_downloads if isinstance(raw_downloads, int) else None
            siblings = model_data.get("siblings")
            if isinstance(siblings, list):
                for sibling in siblings:
                    if not isinstance(sibling, dict):
                        continue
                    path = sibling.get("rfilename")
                    if isinstance(path, str) and is_risky_model_file(path):
                        unsafe_files.append(path)

        issues: list[tuple[str, str]] = []
        scans_done: bool | None = None
        if isinstance(scan_data, dict):
            scans_done = bool(scan_data.get("scansDone"))
            raw_issues = scan_data.get("filesWithIssues")
            if isinstance(raw_issues, list):
                for issue in raw_issues:
                    if isinstance(issue, dict):
                        path = str(issue.get("path", "?"))
                        level = str(issue.get("level", "?")).lower()
                        issues.append((path, level))

        result = (scans_done, tuple(issues), tuple(unsafe_files), likes, downloads)
        self._hf_cache[key] = result
        return result

    def _collection_models(
        self, collection: str, timeout: float, throttle: Throttle
    ) -> list[str]:
        key = collection.lower()
        if key in self._collection_cache:
            return self._collection_cache[key]
        owner, _, slug = collection.partition("/")
        data = self._get_hf(
            f"https://huggingface.co/api/collections/{urllib.parse.quote(owner, safe='')}/{urllib.parse.quote(slug, safe='')}",
            timeout,
            throttle,
        )
        models: list[str] = []
        items = data.get("items") if isinstance(data, dict) else None
        if isinstance(items, list):
            for item in items:
                if not isinstance(item, dict):
                    continue
                model_id = item.get("id")
                if isinstance(model_id, str) and model_id not in models:
                    models.append(model_id)
        self._collection_cache[key] = models
        return models

    def _org_verified(self, author: str, timeout: float, throttle: Throttle) -> bool | None:
        key = author.lower()
        if key in self._org_cache:
            return self._org_cache[key]
        data = self._get_hf(
            f"https://huggingface.co/api/organizations/{urllib.parse.quote(author, safe='')}/overview",
            timeout,
            throttle,
        )
        verified = bool(data.get("isVerified")) if isinstance(data, dict) else None
        self._org_cache[key] = verified
        return verified

    def evaluate(
        self, family: str, timeout: float, throttle: Throttle
    ) -> SourceCheck:
        page = fetch(
            f"{OLLAMA_URL}/{ollama_path(family)}",
            timeout,
            throttle,
            allow_missing=True,
        )
        hf_ids = extract_hf_models(page) if page else []
        for collection in (extract_hf_collections(page) if page else [])[:2]:
            for model_id in self._collection_models(collection, timeout, throttle):
                if model_id not in hf_ids:
                    hf_ids.append(model_id)
        github_repos = extract_github_repos(page) if page else set()
        authors = {model_id.split("/", 1)[0].lower() for model_id in hf_ids}
        ollama_downloads = parse_ollama_downloads(page) if page else None

        for model_id in hf_ids[:3]:
            readme = fetch(
                HF_README_URL.format(model=urllib.parse.quote(model_id, safe="/")),
                timeout,
                throttle,
                allow_missing=True,
            )
            if readme:
                github_repos |= extract_github_repos(readme)

        # Prefer GGUF repos when a collection lists both weights and GGUF.
        hf_candidates = sorted(hf_ids, key=lambda m: 0 if "gguf" in m.lower() else 1)
        issues_acc: list[tuple[str, str]] = []
        unsafe_acc: list[str] = []
        hf_scan_done: bool | None = None
        hf_likes: int | None = None
        hf_downloads: int | None = None
        for model_id in hf_candidates[:2]:
            scan_done, issues, unsafe, likes, downloads = self._hf_info(
                model_id, timeout, throttle
            )
            if scan_done is not None:
                hf_scan_done = (
                    scan_done
                    if hf_scan_done is None
                    else hf_scan_done and scan_done
                )
            issues_acc.extend(issues)
            unsafe_acc.extend(unsafe)
            if likes is not None:
                hf_likes = likes if hf_likes is None else max(hf_likes, likes)
            if downloads is not None:
                hf_downloads = (
                    downloads if hf_downloads is None else max(hf_downloads, downloads)
                )

        hf_model = hf_candidates[0] if hf_candidates else None
        hf_issues = tuple(dict.fromkeys(issues_acc))
        hf_unsafe_files = tuple(dict.fromkeys(unsafe_acc))
        hf_verified_org: bool | None = None
        if hf_model is not None:
            hf_verified_org = self._org_verified(
                hf_model.split("/", 1)[0], timeout, throttle
            )

        bare_name = family.rsplit("/", 1)[-1]
        scored: list[tuple[int, str]] = []
        for repo in github_repos:
            score = repo_relevance(repo, authors, bare_name)
            if score > 0:
                scored.append((score, repo))

        repo: str | None = None
        stars: int | None = None
        note: str
        if scored:
            max_score = max(score for score, _ in scored)
            top_repos = [repo for score, repo in scored if score == max_score][:3]
            best: tuple[str, int] | None = None
            for candidate in top_repos:
                count = self.repo_stars(candidate)
                if count is not None and (best is None or count > best[1]):
                    best = (candidate, count)
            if best is not None:
                repo, stars = best
                note = "source repo from model card"
            else:
                note = "GitHub API unavailable for source repo star check"
        elif "/" in family:
            # Namespaced community models (e.g. abliterated derivatives) must
            # not inherit official GitHub stars via a name search; their
            # reputation comes from the HF model/GGUF or Ollama pull counts.
            note = "namespaced model with no linked source repo"
        else:
            note = "no related GitHub source repo found"
            found_candidates: list[tuple[str, int, str]] = []
            for token in search_tokens(bare_name):
                found = self.search_stars(token)
                if found is None:
                    continue
                found_repo, found_stars = found
                found_note = f"GitHub search '{token}'"
                found_candidates.append((found_repo, found_stars, found_note))
                owner = found_repo.split("/", 1)[0]
                if authors and owner_related(owner, authors):
                    repo, stars, note = found_repo, found_stars, found_note
                    break
                if not authors:
                    # Without an HF author to cross-check, a later generic token
                    # (e.g. "audio") can match a huge unrelated repo; keep the
                    # first, most specific token's hit instead.
                    repo, stars, note = found_repo, found_stars, found_note
                    break
            if repo is None and found_candidates:
                repo, stars, note = found_candidates[0]

        return SourceCheck(
            repo=repo,
            stars=stars,
            note=note,
            hf_model=hf_model,
            hf_scan_done=hf_scan_done,
            hf_issues=hf_issues,
            hf_unsafe_files=hf_unsafe_files,
            hf_verified_org=hf_verified_org,
            hf_likes=hf_likes,
            hf_downloads=hf_downloads,
            ollama_downloads=ollama_downloads,
        )


def hf_scan_label(check: SourceCheck) -> str:
    if check.hf_issues:
        details = ", ".join(f"{path} ({level})" for path, level in check.hf_issues[:3])
        return f"issues: {details}"
    if check.hf_unsafe_files:
        return "unsafe-format: " + ", ".join(check.hf_unsafe_files[:3])
    if check.hf_scan_done is True:
        return "clean"
    if check.hf_scan_done is False:
        return "pending"
    return "unavailable"


def source_rejection(check: SourceCheck, args: argparse.Namespace) -> str | None:
    if check.hf_issues:
        return "HF malware scan issues: " + ", ".join(
            f"{path} ({level})" for path, level in check.hf_issues[:3]
        )
    if check.hf_unsafe_files:
        return "HF repo contains pickle/executable model files: " + ", ".join(
            check.hf_unsafe_files[:3]
        )

    # Reputation can be established by any one of these signals.  Abliterated
    # derivatives usually have no source repo with GitHub stars, so the HF
    # model/GGUF likes+downloads and the Ollama pull count are the useful
    # signals there (a known publisher's GGUF still has to be scanned clean
    # above).
    if check.repo is not None and check.stars is not None and check.stars >= args.min_stars:
        return None
    if check.hf_likes is not None and check.hf_likes >= args.min_hf_likes:
        return None
    if check.hf_downloads is not None and check.hf_downloads >= args.min_hf_downloads:
        return None
    if check.ollama_downloads is not None and check.ollama_downloads >= args.min_ollama_downloads:
        return None

    return (
        "no sufficient reputation signal "
        f"(github {check.repo or '?'}: {check.stars} stars, "
        f"hf likes {check.hf_likes}, hf downloads {check.hf_downloads}, "
        f"ollama downloads {check.ollama_downloads})"
    )


def parse_date(value: str) -> dt.date | None:
    for fmt in ("%B %d, %Y", "%b %d, %Y"):
        try:
            return dt.datetime.strptime(value, fmt).date()
        except ValueError:
            continue
    return None


def parse_search_cards(page: str) -> tuple[list[SearchCard], bool]:
    cards: list[SearchCard] = []
    for block in CARD_RE.findall(page):
        name_match = re.search(r'<a href="/([^"]+)" class="group', block)
        if not name_match:
            continue
        name = html.unescape(name_match.group(1)).strip("/")
        if name.startswith("library/"):
            name = name[len("library/") :]

        updated = None
        updated_match = re.search(r'title="Updated ([^"]+)"', block)
        if updated_match:
            updated = parse_date(updated_match.group(1))

        capabilities = tuple(
            strip_html(match)
            for match in re.findall(
                r'<span[^>]*class="[^"]*bg-indigo-50[^"]*"[^>]*>(.*?)</span>',
                block,
                re.S,
            )
        )
        params = tuple(
            strip_html(match)
            for match in re.findall(
                r'<span[^>]*class="[^"]*bg-\[#ddf4ff\][^"]*"[^>]*>(.*?)</span>',
                block,
                re.S,
            )
        )
        desc_match = re.search(
            r'<p class="mt-1 line-clamp-2[^"]*">(.*?)</p>', block, re.S
        )
        description = strip_html(desc_match.group(1)) if desc_match else ""

        cards.append(
            SearchCard(
                name=name,
                updated=updated,
                capabilities=capabilities,
                params=params,
                description=description,
            )
        )

    has_more = 'data-has-more="true"' in page or bool(
        re.search(r'hx-get="/search\?page=[0-9]+"', page)
    )
    return cards, has_more


def parse_size_gib(text: str) -> float | None:
    matches = SIZE_RE.findall(text)
    if not matches:
        return None
    values = []
    for value, unit in matches:
        number = float(value)
        if unit == "MB":
            number /= 1000
        elif unit == "TB":
            number *= 1000
        values.append(number)
    # Ranges ("6.6GB - 7.6GB") are treated by their upper bound: the tag must
    # fit at its largest variant.
    gb = max(values)
    return gb * 1e9 / (1024**3)


def parse_tags(model: str, timeout: float, throttle: Throttle) -> list[Tag]:
    page = fetch(f"{OLLAMA_URL}/{ollama_path(model)}/tags", timeout, throttle)
    tags: list[Tag] = []
    for anchor in TAG_ANCHOR_RE.findall(page):
        text = strip_html(anchor)
        # Example mobile row text:
        #   qwen3.5:9b latest fdf5fd4cd409 • 6.6GB - 7.6GB • 256K context
        #   window • Text, Image input • 2 months ago ...
        # A tag label ("latest", "MLX") may sit between the ref and the hash.
        match = re.match(
            r"^(?P<ref>\S+)(?P<labels>(?:\s+[A-Za-z]+)*)\s+"
            r"[0-9a-f]{8,}\s+•\s*(?P<size>[^•]*?)\s*•\s*"
            r"(?P<context>[^•]*?)\s*•\s*(?P<input>[^•]*?)\s*•\s*"
            r"(?P<age>[^•]*)",
            text,
        )
        if not match:
            continue
        labels = match.group("labels")
        ref = html.unescape(match.group("ref"))
        tags.append(
            Tag(
                ref=ref,
                size_gib=parse_size_gib(match.group("size")),
                is_mlx="MLX" in labels,
                context=squash(match.group("context")),
                age=squash(match.group("age")),
            )
        )
    return tags


def tag_suffix(ref: str) -> str:
    return ref.split(":", 1)[1] if ":" in ref else "latest"


def tag_param_count(ref: str) -> float | None:
    for token in tag_suffix(ref).lower().split("-"):
        match = PARAM_RE.match(token)
        if match:
            return float(match.group(1))
    return None


def tag_quant(ref: str) -> str:
    suffix = tag_suffix(ref)
    match = QUANT_RE.search(suffix)
    return match.group(1).lower() if match else "default"


def quant_rank(ref: str) -> int:
    return QUANT_RANK.get(tag_quant(ref), 20)


def choose_tag(tags: list[Tag], budget_gib: float) -> Tag | None:
    usable = [
        tag
        for tag in tags
        if not tag.is_mlx and tag.size_gib is not None and tag.size_gib <= budget_gib
    ]
    if not usable:
        return None

    # For each parameter size pick the preferred quantisation that fits, then
    # keep the largest parameter family that fits at all.
    best_for_param: dict[float, tuple[tuple[int, float], Tag]] = {}
    for tag in usable:
        params = tag_param_count(tag.ref)
        key = params if params is not None else 0.0
        score = (quant_rank(tag.ref), tag.size_gib or math.inf)
        previous = best_for_param.get(key)
        if previous is None or score < previous[0]:
            best_for_param[key] = (score, tag)

    winner_key = max(
        best_for_param,
        key=lambda key: (key, -best_for_param[key][0][0], -best_for_param[key][1].size_gib),
    )
    return best_for_param[winner_key][1]


def probe_vram(source: str, timeout: float) -> tuple[float, str]:
    if source.startswith("fixed:"):
        return float(source.split(":", 1)[1]), "declared"

    if source == "local":
        command = [
            "nvidia-smi",
            "--query-gpu=name,memory.total",
            "--format=csv,noheader,nounits",
        ]
        description = "local nvidia-smi"
    elif source.startswith("ssh:"):
        destination = source.split(":", 1)[1]
        command = [
            "ssh",
            "-o",
            "BatchMode=yes",
            "-o",
            "StrictHostKeyChecking=accept-new",
            "-o",
            "ConnectTimeout=5",
            destination,
            "nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits",
        ]
        description = f"nvidia-smi over ssh {destination}"
    else:
        raise RuntimeError(f"unknown VRAM source: {source}")

    try:
        result = subprocess.run(
            command,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError as error:
        raise RuntimeError(f"{description}: required command not found") from error
    except subprocess.TimeoutExpired as error:
        raise RuntimeError(f"{description}: timed out") from error

    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip().splitlines()
        message = detail[0] if detail else f"exit {result.returncode}"
        raise RuntimeError(f"{description}: {message}")

    total_mib = 0.0
    names: list[str] = []
    for line in result.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            name, memory_mib = line.rsplit(",", 1)
            total_mib += float(memory_mib.strip())
            names.append(name.strip())
        except ValueError as error:
            raise RuntimeError(f"{description}: unexpected nvidia-smi output") from error

    if total_mib <= 0:
        raise RuntimeError(f"{description}: no NVIDIA GPU reported")
    return total_mib / 1024, f"{description}: {', '.join(names)}"


def load_model_sets(repo: Path) -> dict[str, set[str]]:
    """Read the declared model references per exported model set."""
    model_sets = repo / "profiles" / "nixos" / "llm" / "model-sets.nix"

    nix = shutil.which("nix")
    if nix is not None:
        expression = f"import {json.dumps(str(model_sets))}"
        try:
            result = subprocess.run(
                [nix, "eval", "--impure", "--json", "--expr", expression],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            if result.returncode == 0:
                raw = json.loads(result.stdout)
                return {
                    name: set(refs) for name, refs in raw.items() if isinstance(refs, list)
                }
        except (subprocess.TimeoutExpired, json.JSONDecodeError):
            pass

    # Fallback for machines without nix: parse the quoted entries per let
    # binding and rebuild the exports the file declares.
    text = model_sets.read_text(encoding="utf-8")

    def entries(name: str) -> list[str]:
        match = re.search(rf"\b{re.escape(name)}\s*=\s*\[(.*?)\];", text, re.S)
        return re.findall(r'"([^"]+)"', match.group(1)) if match else []

    baseline = entries("baseline")
    workstation_extra = entries("workstationExtra")
    heavy_extra = entries("heavyExtra")
    deepseek_v4 = entries("deepseekV4CyberNeurova")
    workstation = baseline + workstation_extra
    heavy = baseline + workstation_extra + heavy_extra + deepseek_v4
    return {
        "baseline": set(baseline),
        "workstation": set(workstation),
        "heavy": set(heavy),
    }


def family_of(ref: str) -> str:
    return ref.split(":", 1)[0]


def scrape_search(
    timeout: float,
    pages: int,
    max_age_days: int,
    throttle: Throttle,
    include_abliterated: bool = True,
) -> list[SearchCard]:
    cutoff = dt.date.today() - dt.timedelta(days=max_age_days)
    cards: list[SearchCard] = []
    seen: set[str] = set()

    # The default search covers official library models; abliterated and other
    # community derivatives live in namespaced repos that only show up in the
    # abliterated query.  Merge both, deduped by model id.
    queries = [""] + (["abliterated"] if include_abliterated else [])
    for query in queries:
        for page_number in range(1, pages + 1):
            url = f"{SEARCH_URL}?o=newest&c=local&page={page_number}"
            if query:
                url += f"&q={urllib.parse.quote(query)}"
            page = fetch(url, timeout, throttle, hx_request=True)
            page_cards, has_more = parse_search_cards(page)
            if not page_cards:
                break

            reached_cutoff = False
            for card in page_cards:
                if card.name in seen:
                    continue
                seen.add(card.name)
                if card.updated is not None and card.updated < cutoff:
                    reached_cutoff = True
                    continue
                cards.append(card)

            if not has_more or reached_cutoff:
                break

    return cards


def build_candidates(
    targets: list[Target],
    model_sets: dict[str, set[str]],
    cards: list[SearchCard],
    args: argparse.Namespace,
    throttle: Throttle,
    trust: TrustClient,
) -> list[Candidate]:
    candidates: list[Candidate] = []
    tag_cache: dict[str, list[Tag]] = {}
    verification_cache: dict[str, tuple[bool, str]] = {}
    source_cache: dict[str, SourceCheck] = {}
    warned: set[str] = set()

    for target in targets:
        if target.vram_gib <= 0:
            continue
        budget = target.vram_gib * args.vram_fraction
        declared = model_sets.get(target.model_set, set())
        declared_families = {family_of(ref) for ref in declared}

        found: list[Candidate] = []
        for card in cards:
            if not args.include_known_families and card.name in declared_families:
                continue
            if card.name not in tag_cache:
                tag_cache[card.name] = parse_tags(card.name, args.timeout, throttle)
            chosen = choose_tag(tag_cache[card.name], budget)
            if chosen is None:
                continue
            if chosen.ref in declared and not args.include_known_families:
                continue

            if chosen.ref not in verification_cache:
                ok, reason = verify_manifest(chosen.ref, args.timeout, throttle)
                verification_cache[chosen.ref] = (ok, reason)
                if not ok:
                    print(f"warning: registry HEAD failed, skipping: {reason}", file=sys.stderr)
            else:
                ok, _ = verification_cache[chosen.ref]
            if not ok:
                continue

            if card.name not in source_cache:
                source_cache[card.name] = trust.evaluate(
                    card.name, args.timeout, throttle
                )
            check = source_cache[card.name]
            rejection = source_rejection(check, args)
            if rejection is not None:
                if card.name not in warned:
                    warned.add(card.name)
                    print(f"warning: skipping {chosen.ref}: {rejection}", file=sys.stderr)
                continue

            found.append(
                Candidate(
                    target=target.name,
                    ollama_host=target.ollama_host,
                    model_set=target.model_set,
                    ref=chosen.ref,
                    size_gib=chosen.size_gib or 0.0,
                    vram_gib=target.vram_gib,
                    updated=card.updated,
                    source_repo=check.repo or "",
                    stars=check.stars or 0,
                    hf_model=check.hf_model,
                    hf_scan=hf_scan_label(check),
                    hf_verified_org=check.hf_verified_org,
                    hf_likes=check.hf_likes,
                    hf_downloads=check.hf_downloads,
                    ollama_downloads=check.ollama_downloads,
                    capabilities=card.capabilities,
                    description=card.description,
                )
            )
            if len(found) >= args.limit:
                break
        candidates.extend(found)
    return candidates


def render_text(
    targets: list[Target], candidates: list[Candidate], vram_fraction: float
) -> str:
    lines = ["Targets:"]
    for target in targets:
        if target.vram_gib > 0:
            lines.append(
                f"  {target.name:<8} set={target.model_set:<11} "
                f"vram={target.vram_gib:5.1f} GiB ({target.vram_note})"
            )
        else:
            lines.append(
                f"  {target.name:<8} set={target.model_set:<11} "
                f"unavailable: {target.vram_note}"
            )

    for target in targets:
        if target.vram_gib <= 0:
            continue
        host_candidates = [c for c in candidates if c.target == target.name]
        lines.append(
            f"\n{target.name} ({target.ollama_host}, {target.model_set}, "
            f"{target.vram_gib:.1f} GiB VRAM, usable {target.vram_gib * vram_fraction:.1f} GiB): "
            f"{len(host_candidates)} new candidate(s)"
        )
        for candidate in host_candidates:
            updated = candidate.updated.isoformat() if candidate.updated else "unknown"
            caps = ",".join(candidate.capabilities) or "-"
            lines.append(
                f"  {candidate.ref}  [{candidate.size_gib:.1f} GiB, updated {updated}, {caps}]"
            )
            org = (
                "verified"
                if candidate.hf_verified_org
                else ("unverified" if candidate.hf_verified_org is False else "unknown")
            )
            hf_rep = (
                f"likes {candidate.hf_likes}, dl {candidate.hf_downloads}"
                if candidate.hf_likes is not None or candidate.hf_downloads is not None
                else "no hf stats"
            )
            lines.append(
                f"      trust: {candidate.source_repo or 'no repo'} ({candidate.stars} stars) | "
                f"hf: {candidate.hf_model or 'none'} (scan {candidate.hf_scan}, org {org}, {hf_rep}) | "
                f"ollama dl {candidate.ollama_downloads}"
            )
            if candidate.description:
                lines.append(f"      {candidate.description}")
        if not host_candidates:
            lines.append("  (none)")
    return "\n".join(lines)


def render_nix(targets: list[Target], candidates: list[Candidate]) -> str:
    lines: list[str] = []
    for target in targets:
        if target.vram_gib <= 0:
            continue
        host_candidates = [c for c in candidates if c.target == target.name]
        if not host_candidates:
            continue
        lines.append(
            f"# {target.name} ({target.ollama_host}, {target.model_set}, "
            f"{target.vram_gib:.1f} GiB VRAM)"
        )
        lines.extend(
            f'"{candidate.ref}"  # {candidate.source_repo or "no repo"} ({candidate.stars} stars), '
            f'hf likes {candidate.hf_likes}/dl {candidate.hf_downloads}, '
            f'ollama dl {candidate.ollama_downloads}, scan {candidate.hf_scan}'
            for candidate in host_candidates
        )
        lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Scrape newer Ollama models that fit the configured hosts' VRAM."
    )
    parser.add_argument(
        "--repo",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="repository root (default: parent of this script)",
    )
    parser.add_argument(
        "--days",
        type=int,
        default=90,
        help="only consider models updated within this many days (default: 90)",
    )
    parser.add_argument(
        "--pages",
        type=int,
        default=3,
        help="maximum search result pages of 20 models to walk (default: 3)",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=10,
        help="maximum candidates to report per target (default: 10)",
    )
    parser.add_argument(
        "--vram-fraction",
        type=float,
        default=0.9,
        help="fraction of VRAM usable by model weights, leaving KV-cache/overhead room (default: 0.9)",
    )
    parser.add_argument(
        "--min-stars",
        type=int,
        default=100,
        help="minimum GitHub stars for the model's source repo (default: 100)",
    )
    parser.add_argument(
        "--min-hf-likes",
        type=int,
        default=100,
        help="minimum Hugging Face likes for the model/GGUF repo (default: 100)",
    )
    parser.add_argument(
        "--min-hf-downloads",
        type=int,
        default=1000,
        help="minimum Hugging Face downloads for the model/GGUF repo (default: 1000)",
    )
    parser.add_argument(
        "--min-ollama-downloads",
        type=int,
        default=5000,
        help="minimum Ollama pull count shown on the model page (default: 5000)",
    )
    parser.add_argument(
        "--include-known-families",
        action="store_true",
        help="also suggest tags for model families already present in a set",
    )
    parser.add_argument(
        "--skip-abliterated-search",
        action="store_true",
        help="omit the q=abliterated search pass (namespaced abliterated derivatives)",
    )
    parser.add_argument(
        "--no-probe",
        action="store_true",
        help="skip nvidia-smi/ssh probing and use the fallback VRAM values declared in TARGETS (for CI)",
    )
    parser.add_argument(
        "--request-delay",
        type=float,
        default=1.0,
        help="minimum delay in seconds between network requests (default: 1.0)",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=None,
        help="write report.txt, candidates.nix and candidates.json into this directory",
    )
    parser.add_argument(
        "--format",
        choices=("text", "nix", "json"),
        default="text",
        help="stdout output format (default: text)",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=20.0,
        help="network/ssh timeout in seconds (default: 20)",
    )
    args = parser.parse_args()

    targets: list[Target] = []
    for name, ollama_host, model_set, vram_source, fallback_gib in TARGETS:
        if args.no_probe:
            vram_gib = fallback_gib
            note = f"fallback declared, probe skipped ({vram_source})"
        else:
            try:
                vram_gib, note = probe_vram(vram_source, args.timeout)
            except RuntimeError as error:
                print(f"warning: {name}: {error}", file=sys.stderr)
                vram_gib, note = 0.0, str(error)
        targets.append(
            Target(
                name=name,
                ollama_host=ollama_host,
                model_set=model_set,
                vram_source=vram_source,
                vram_gib=vram_gib,
                vram_note=note,
            )
        )

    if all(target.vram_gib <= 0 for target in targets):
        print("error: no target VRAM could be determined", file=sys.stderr)
        return 1

    throttle = Throttle(args.request_delay)
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    trust = TrustClient(token, args.timeout, throttle)
    model_sets = load_model_sets(args.repo)
    cards = scrape_search(
        args.timeout,
        args.pages,
        args.days,
        throttle,
        include_abliterated=not args.skip_abliterated_search,
    )
    candidates = build_candidates(targets, model_sets, cards, args, throttle, trust)

    report_text = render_text(targets, candidates, args.vram_fraction)
    report_nix = render_nix(targets, candidates)
    report_json = json.dumps([c.as_json() for c in candidates], indent=2)

    if args.output_dir is not None:
        args.output_dir.mkdir(parents=True, exist_ok=True)
        (args.output_dir / "report.txt").write_text(report_text + "\n", encoding="utf-8")
        (args.output_dir / "candidates.nix").write_text(report_nix + "\n", encoding="utf-8")
        (args.output_dir / "candidates.json").write_text(
            report_json + "\n", encoding="utf-8"
        )

    if args.format == "json":
        print(report_json)
    elif args.format == "nix":
        print(report_nix)
    else:
        print(report_text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
