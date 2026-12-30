#!/usr/bin/env python3
"""Measure per-VM NixOS evaluation and dependency-graph cost without building.

Each target is evaluated in a fresh `nix eval` process (eval cache disabled by
default), so a previous target's shared thunks cannot hide its cost.  Only
`.drvPath` is forced; no package is realised or substituted.  With --graph,
`nix derivation show -r` additionally counts the graph that would be built.

Examples:
  scripts/measure-eval.py s-sigma
  scripts/measure-eval.py s-tau --only s-router-neon-prod,s-router-legacy-prod
  scripts/measure-eval.py s-nodus --config-attr s-nodus-cross-x86_64 --no-graph
  scripts/measure-eval.py s-sigma --only s-router-neon-prod --trace-dir /tmp/eval-trace
"""

import argparse
import json
import os
import sys
import tempfile
import time
from collections import Counter


def summarize_graph(data):
    drvs = data.get("derivations", data)
    by_system = Counter(str(v.get("system", "unknown")) for v in drvs.values())
    return {
        "drv_count": len(drvs),
        "systems": dict(sorted(by_system.items())),
    }


def run_measured(cmd, timeout=None):
    """Run cmd, returning (rc, stdout, stderr, metrics) without building."""
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        start = time.monotonic()
        pid = os.fork()
        if pid == 0:
            try:
                os.dup2(out.fileno(), 1)
                os.dup2(err.fileno(), 2)
                os.execvp(cmd[0], cmd)
            except OSError:
                os._exit(127)

        timed_out = False
        while True:
            wpid, status, ru = os.wait4(pid, os.WNOHANG)
            if wpid == pid:
                break
            if timeout and time.monotonic() - start > timeout:
                timed_out = True
                os.kill(pid, 15)
                _, status, ru = os.wait4(pid, 0)
                break
            time.sleep(0.05)

        elapsed = time.monotonic() - start
        out.seek(0)
        err.seek(0)
        rc = 124 if timed_out else os.waitstatus_to_exitcode(status)
        metrics = {
            "seconds": round(elapsed, 3),
            "cpu_seconds": round(ru.ru_utime + ru.ru_stime, 3),
            "max_rss_mib": round(ru.ru_maxrss / 1024.0, 1),
        }
        if timed_out:
            metrics["timed_out"] = True
        return rc, out.read(), err.read(), metrics


def nix_eval_json(flake, installable, apply_expr, timeout, use_eval_cache):
    cmd = [
        "nix", "eval", "--json", "--no-write-lock-file",
        "--option", "eval-cache", "true" if use_eval_cache else "false",
        f"{flake}#{installable}", "--apply", apply_expr,
    ]
    rc, out, err, metrics = run_measured(cmd, timeout=timeout)
    if rc != 0:
        tail = err.decode(errors="replace").strip().splitlines()[-5:]
        raise RuntimeError(f"nix eval failed ({rc}): {' | '.join(tail)}")
    return json.loads(out), metrics


def target_eval_cmd(args, flake, attr):
    cmd = [
        "nix", "eval", "--raw", "--no-write-lock-file",
        "--option", "eval-cache", "true" if args.use_eval_cache else "false",
    ]
    if args.offline:
        cmd.append("--offline")
    if args.trace_dir:
        cmd += ["--option", "trace-function-calls", "true", "--log-format", "raw"]
    cmd.append(f"{flake}#{attr}.drvPath")
    return cmd


def discover_targets(args, flake):
    apply_expr = (
        'c: { '
        'vms = if (c.services ? nixosShellVmManager '
        '&& c.services.nixosShellVmManager ? instances) '
        'then builtins.attrNames c.services.nixosShellVmManager.instances else []; '
        'containers = builtins.attrNames (c.containers or {}); '
        '}'
    )
    found, metrics = nix_eval_json(
        flake,
        f"nixosConfigurations.{args.config_attr}.config",
        apply_expr,
        args.timeout,
        args.use_eval_cache,
    )
    targets = []
    if not args.no_host:
        targets.append({
            "kind": "host",
            "name": args.config_attr,
            "attr": f"nixosConfigurations.{args.config_attr}.config.system.build.toplevel",
        })
    for name in found["vms"]:
        targets.append({
            "kind": "vm",
            "name": name,
            "attr": f"nixosConfigurations.{name}.config.system.build.nixos-shell",
        })
    for name in found["containers"]:
        targets.append({
            "kind": "container",
            "name": name,
            "attr": f"nixosConfigurations.{args.config_attr}.config.containers.{name}.path",
        })

    if args.only:
        wanted = {item.strip() for item in args.only.split(",") if item.strip()}
        targets = [
            t for t in targets
            if t["name"] in wanted or f"{t['kind']}:{t['name']}" in wanted
        ]
    return targets, metrics


def measure_target(args, flake, target):
    result = {
        "kind": target["kind"],
        "name": target["name"],
        "attr": target["attr"],
        "status": "ok",
    }
    rc, out, err, metrics = run_measured(
        target_eval_cmd(args, flake, target["attr"]),
        timeout=args.timeout,
    )
    result.update({
        "eval_seconds": metrics["seconds"],
        "eval_cpu_seconds": metrics["cpu_seconds"],
        "eval_max_rss_mib": metrics["max_rss_mib"],
    })
    if args.trace_dir:
        os.makedirs(args.trace_dir, exist_ok=True)
        trace_path = os.path.join(args.trace_dir, f"{target['kind']}-{target['name']}.log")
        with open(trace_path, "wb") as f:
            f.write(err)
        result["trace_log"] = trace_path

    if rc != 0:
        result["status"] = "eval-failed"
        result["error"] = err.decode(errors="replace").strip().splitlines()[-3:]
        result["exit_code"] = rc
        return result

    drv = out.decode(errors="replace").strip().splitlines()[-1]
    result["drv"] = drv

    if args.graph:
        graph_rc, graph_out, graph_err, graph_metrics = run_measured(
            ["nix", "derivation", "show", "-r", drv],
            timeout=args.timeout,
        )
        result["graph_seconds"] = graph_metrics["seconds"]
        if graph_rc != 0:
            result["status"] = "graph-failed"
            result["error"] = graph_err.decode(errors="replace").strip().splitlines()[-3:]
        else:
            result.update(summarize_graph(json.loads(graph_out)))
    return result


def print_table(results):
    headers = [
        "kind", "name", "status", "eval_s", "cpu_s", "rss_MiB",
        "graph_s", "drvs", "systems",
    ]
    rows = []
    for r in results:
        systems = r.get("systems")
        rows.append([
            r["kind"],
            r["name"],
            r["status"],
            f"{r.get('eval_seconds', 0):.2f}",
            f"{r.get('eval_cpu_seconds', 0):.2f}",
            f"{r.get('eval_max_rss_mib', 0):.0f}",
            f"{r['graph_seconds']:.2f}" if "graph_seconds" in r else "-",
            str(r.get("drv_count", "-")),
            ",".join(f"{k}:{v}" for k, v in systems.items()) if systems else "-",
        ])
    widths = [max(len(str(v)) for v in col) for col in zip(headers, *rows)]
    fmt = "  ".join(f"{{:<{w}}}" for w in widths)
    print(fmt.format(*headers))
    print(fmt.format(*("-" * w for w in widths)))
    for row in rows:
        print(fmt.format(*row))


def self_test():
    data = {"derivations": {
        "a.drv": {"system": "x86_64-linux", "outputs": {}},
        "b.drv": {"system": "x86_64-linux", "outputs": {}},
        "c.drv": {"system": "builtin", "outputs": {}},
    }}
    summary = summarize_graph(data)
    assert summary == {
        "drv_count": 3,
        "systems": {"builtin": 1, "x86_64-linux": 2},
    }, summary
    print("measure-eval self-test ok")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("host", nargs="?", help="host/config attr name (e.g. s-sigma)")
    parser.add_argument("--flake", default=".")
    parser.add_argument("--config-attr", default=None,
                        help="flake nixosConfigurations attr to inspect (default: host)")
    parser.add_argument("--only", help="comma-separated target names or kind:name")
    parser.add_argument("--no-host", action="store_true",
                        help="skip measuring the host toplevel itself")
    parser.add_argument("--no-graph", dest="graph", action="store_false",
                        help="skip the nix derivation show -r graph count")
    parser.add_argument("--use-eval-cache", action="store_true",
                        help="allow Nix's eval cache (default: disabled for clean timings)")
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--timeout", type=float, default=None,
                        help="per-child timeout in seconds")
    parser.add_argument("--trace-dir",
                        help="save trace-function-calls stderr logs for selected targets")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        self_test()
        return
    if not args.host:
        parser.error("host is required unless --self-test is used")
    args.config_attr = args.config_attr or args.host

    targets, discovery = discover_targets(args, args.flake)
    if not targets:
        print("no matching targets", file=sys.stderr)
        sys.exit(2)

    results = []
    for target in targets:
        print(f"measuring {target['kind']}:{target['name']} ...", file=sys.stderr)
        results.append(measure_target(args, args.flake, target))

    results.sort(key=lambda r: r.get("eval_seconds", 0), reverse=True)
    if args.json:
        print(json.dumps({
            "host": args.host,
            "config_attr": args.config_attr,
            "discovery": discovery,
            "targets": results,
        }, indent=2, sort_keys=True))
    else:
        print_table(results)
        failed = [r["name"] for r in results if r["status"] != "ok"]
        if failed:
            print(f"failed: {', '.join(failed)}", file=sys.stderr)
            sys.exit(1)


if __name__ == "__main__":
    main()
