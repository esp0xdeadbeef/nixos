#!/usr/bin/env python3
"""Move mail state into the k3s mail PVC without printing file contents.

The stream travels over SSH to the cluster host and through the Kubernetes API
(TLS), and is extracted by a short-lived migration pod that mounts the same
PVC as the mail Deployment.  Every operation logs only counts, byte totals and
an aggregate manifest digest; file paths and contents never reach stdout.

Quiesce/final-sync split:
  * seed copies while the source is still serving (target writer stopped);
  * final-sync requires the source mail units stopped and the target writer
    scaled to zero, then wipes and re-copies atomically so there is exactly one
    writer;
  * verify compares an aggregate metadata+content manifest;
  * restore-source starts the old s-gamma units again for rollback.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path

STATE_PATHS = [
    "var/vmail",
    "var/dkim",
    "var/lib/postfix",
    "var/lib/dovecot",
]
MAIL_UNITS = ["postfix", "dovecot", "rspamd"]

# Runs on both source and target.  Only the aggregate digest/count is emitted.
MANIFEST_CODE = r"""
import hashlib, json, os, stat, sys
root = sys.argv[1]
paths = sys.argv[2:]
h = hashlib.sha256()
count = 0
files = 0
size = 0
excluded = (
    "var/lib/postfix/queue/private",
    "var/lib/postfix/queue/pid",
    "var/lib/postfix/queue/public",
)
for rel in paths:
    base = os.path.join(root, rel)
    if not os.path.exists(base) and not os.path.islink(base):
        continue
    for dirpath, dirnames, filenames in os.walk(base, followlinks=False):
        dirnames.sort(); filenames.sort()
        entries = [dirpath] + [os.path.join(dirpath, n) for n in sorted(dirnames + filenames)]
        for p in entries:
            relp = os.path.relpath(p, root)
            if any(relp == ex or relp.startswith(ex + "/") for ex in excluded):
                continue
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                kind = 'l'
            elif stat.S_ISDIR(st.st_mode):
                kind = 'd'
            elif stat.S_ISREG(st.st_mode):
                kind = 'f'
            else:
                continue
            rec = [relp, kind, oct(stat.S_IMODE(st.st_mode)), str(st.st_uid), str(st.st_gid)]
            if kind == 'l':
                rec.append(os.readlink(p))
            elif kind == 'f':
                rec.append(str(st.st_size))
                files += 1
                size += st.st_size
                fh = hashlib.sha256()
                with open(p, 'rb') as f:
                    for chunk in iter(lambda: f.read(1024 * 1024), b''):
                        fh.update(chunk)
                rec.append(fh.hexdigest())
            try:
                xs = sorted(os.listxattr(p, follow_symlinks=False))
                rec.append([(x, os.getxattr(p, x, follow_symlinks=False).hex()) for x in xs])
            except OSError:
                rec.append([])
            h.update(json.dumps(rec, separators=(',', ':')).encode())
            h.update(b'\n')
            count += 1
print(json.dumps({"entries": count, "files": files, "bytes": size, "digest": h.hexdigest()}))
"""


def q(value: str) -> str:
    return shlex.quote(value)


def run(cmd: list[str], *, input_text: str | None = None) -> str:
    proc = subprocess.run(
        cmd,
        input=None if input_text is None else input_text.encode(),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", "replace").strip()
        raise SystemExit(f"command failed ({proc.returncode}): {err[:500]}")
    return proc.stdout.decode("utf-8", "replace")


def ssh_cmd(target: str, command: str, proxy: str | None = None) -> list[str]:
    args = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]
    if proxy:
        args.extend(["-J", proxy])
    args.extend([target, command])
    return args


class Target:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.local_root = str(Path(args.local_target_root).resolve()) if args.local_target_root else None
        self.source_root = str(Path(args.local_source_root).resolve()) if args.local_source_root else "/"
        self.pod = args.pod_name
        self.pod_node = getattr(args, "pod_node", None)
        self.created_pod = False

    def _kubectl(self, subcmd: str, *, stream: bool = False) -> list[str]:
        command = f"{self.args.kubectl} -n {q(self.args.namespace)} {subcmd}"
        if self.args.target_ssh:
            base = ssh_cmd(self.args.target_ssh, command, self.args.target_ssh_proxy)
        else:
            base = shlex.split(command)
        return base

    def _pod_exec(self, command: str, *, interactive: bool = False) -> list[str]:
        flag = "-i " if interactive else ""
        return self._kubectl(f"exec {flag}{q(self.pod)} -- {command}")

    def start_migration_pod(self) -> None:
        if self.local_root is not None:
            return
        image = run(self._kubectl(
            f"get deploy {q(self.args.deployment)} -o {q('jsonpath={.spec.template.spec.containers[0].image}')}"
        )).strip()
        if not image:
            raise SystemExit("target mail Deployment has no image")
        mounts = [
            ("/var/vmail", "vmail"),
            ("/var/dkim", "dkim"),
            ("/var/lib/postfix", "postfix"),
            ("/var/lib/dovecot", "dovecot"),
            ("/var/lib/mail", "mail"),
        ]
        volumes = "\n".join(
            f"      - name: mail-data\n        mountPath: {path}\n        subPath: {sub}"
            for path, sub in mounts
        )
        node_selector = (
            f"  nodeSelector:\n    kubernetes.io/hostname: {self.pod_node}\n"
            if self.pod_node else ""
        )
        manifest = f"""apiVersion: v1
kind: Pod
metadata:
  name: {self.pod}
  namespace: {self.args.namespace}
  labels:
    app: mail-state-migration
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 5
  containers:
    - name: migration
      image: {image}
      imagePullPolicy: IfNotPresent
      command: ["/bin/sh", "-c", "sleep 3600"]
      securityContext:
        runAsUser: 0
        allowPrivilegeEscalation: true
      volumeMounts:
{volumes}
{node_selector}  volumes:
    - name: mail-data
      persistentVolumeClaim:
        claimName: mail-data
"""
        # Remove a stale finished pod of the same name first.
        self.delete_migration_pod(ignore_missing=True)
        run(self._kubectl("apply -f -", stream=True), input_text=manifest)
        run(self._kubectl(
            f"wait --for=condition=Ready pod/{q(self.pod)} --timeout=120s"
        ))
        self.created_pod = True

    def delete_migration_pod(self, ignore_missing: bool = False) -> None:
        if self.local_root is not None:
            return
        try:
            run(self._kubectl(f"delete pod {q(self.pod)} --ignore-not-found --wait=false"))
        except SystemExit:
            if not ignore_missing:
                raise
        self.created_pod = False

    def target_manifest(self) -> dict:
        if self.local_root is not None:
            return manifest_local(self.local_root, STATE_PATHS)
        cmd = f"python3 -c {q(MANIFEST_CODE)} / {' '.join(map(q, STATE_PATHS))}"
        out = run(self._pod_exec(cmd)).strip()
        return json.loads(out)

    def source_manifest(self) -> dict:
        if self.local_root is not None:
            return manifest_local(self.source_root, STATE_PATHS)
        if self.args.local_source_root:
            return manifest_local(self.source_root, STATE_PATHS)
        manifest_cmd = f"exec \"$PY\" -c {q(MANIFEST_CODE)} / {' '.join(map(q, STATE_PATHS))}"
        cmd = (
            'PY=$(command -v python3 || true); '
            'if [ -z "$PY" ]; then PY=$(ls -d /nix/store/*-python3-*/bin/python3 2>/dev/null | head -n1); fi; '
            '[ -x "$PY" ] || { echo "python3 not found on source" >&2; exit 1; }; '
            + manifest_cmd
        )
        out = run(ssh_cmd(self.args.source_ssh, cmd, self.args.source_ssh_proxy)).strip()
        return json.loads(out)

    def wipe_target(self) -> None:
        if self.local_root is not None:
            for rel in STATE_PATHS:
                p = Path(self.local_root) / rel
                if p.exists():
                    for child in p.iterdir():
                        if child.is_dir() and not child.is_symlink():
                            import shutil
                            shutil.rmtree(child)
                        else:
                            child.unlink()
                else:
                    p.mkdir(parents=True, exist_ok=True)
            return
        wipe = " && ".join(
            f"mkdir -p {q('/' + rel)} && find {q('/' + rel)} -mindepth 1 -maxdepth 1 -exec rm -rf -- {{}} +"
            for rel in STATE_PATHS
        )
        run(self._pod_exec(f"/bin/sh -c {q(wipe)}"))

    def extract_stream(self, source_cmd: list[str]) -> None:
        source = subprocess.Popen(source_cmd, stdout=subprocess.PIPE)
        if self.local_root is not None:
            target_cmd = [
                "tar", "-C", self.local_root,
                "--numeric-owner", "--xattrs", "--acls", "--preserve-permissions",
                "-xpf", "-",
            ]
        else:
            cmd = (
                f"tar -C / --numeric-owner --xattrs --acls --preserve-permissions -xpf -"
            )
            target_cmd = self._pod_exec(cmd, interactive=True)
        target = subprocess.Popen(target_cmd, stdin=subprocess.PIPE)
        assert source.stdout is not None and target.stdin is not None
        total = 0
        try:
            while True:
                chunk = source.stdout.read(1024 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                target.stdin.write(chunk)
            target.stdin.close()
            rc_s = source.wait()
            rc_t = target.wait()
        finally:
            if target.poll() is None:
                target.kill()
            if source.poll() is None:
                source.kill()
        if rc_s != 0 or rc_t != 0:
            raise SystemExit(f"tar stream failed (source={rc_s}, target={rc_t})")
        print(json.dumps({"streamed_bytes": total}))

    def writer_active(self) -> bool:
        if self.local_root is not None:
            return os.environ.get("FAKE_TARGET_ACTIVE", "0") == "1"
        replicas = run(self._kubectl(
            f"get deploy {q(self.args.deployment)} -o {q('jsonpath={.spec.replicas}')}"
        )).strip()
        if replicas not in ("0", ""):
            return True
        pods = run(self._kubectl(
            f"get pods -l app={q(self.args.deployment)} -o name"
        )).strip()
        return bool(pods)

    def scale_target(self, replicas: int) -> None:
        if self.local_root is not None:
            return
        run(self._kubectl(
            f"scale deploy {q(self.args.deployment)} --replicas={replicas}"
        ))
        if replicas == 0:
            for _ in range(45):
                pods = run(self._kubectl(
                    f"get pods -l app={q(self.args.deployment)} -o name"
                )).strip()
                if not pods:
                    return
                import time
                time.sleep(2)
            raise SystemExit("target mail pods did not terminate after scale to 0")


def manifest_local(root: str, paths: list[str]) -> dict:
    script = MANIFEST_CODE
    out = run(["python3", "-c", script, root, *paths])
    return json.loads(out)


def source_units_active(args: argparse.Namespace) -> bool:
    if args.local_source_root:
        return os.environ.get("FAKE_SOURCE_ACTIVE", "0") == "1"
    units = " ".join(MAIL_UNITS)
    cmd = f"for u in {units}; do systemctl is-active --quiet \"$u\" && exit 0; done; exit 1"
    # Exit status is the only thing we consume; never capture unit output.
    probe = subprocess.run(
        ssh_cmd(args.source_ssh, cmd, args.source_ssh_proxy),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    return probe.returncode == 0


def stop_source(args: argparse.Namespace) -> None:
    if args.local_source_root:
        return
    run(ssh_cmd(args.source_ssh, "systemctl stop postfix dovecot rspamd", args.source_ssh_proxy))
    if source_units_active(args):
        raise SystemExit("source mail units are still active after stop")


def start_source(args: argparse.Namespace) -> None:
    if args.local_source_root:
        return
    run(ssh_cmd(args.source_ssh, "systemctl start dovecot rspamd postfix", args.source_ssh_proxy))
    if not start_source_active(args):
        raise SystemExit("source mail units did not start")
    print(json.dumps({"source_services": "started"}))


def start_source_active(args: argparse.Namespace) -> bool:
    if args.local_source_root:
        return True
    # At least postfix and dovecot must become active again for rollback.
    cmd = "systemctl is-active --quiet postfix && systemctl is-active --quiet dovecot"
    probe = subprocess.run(
        ssh_cmd(args.source_ssh, cmd, args.source_ssh_proxy),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    return probe.returncode == 0


def source_tar_cmd(args: argparse.Namespace) -> list[str]:
    root = "/"
    if args.local_source_root:
        root = str(Path(args.local_source_root).resolve())
    paths = " ".join(q(p) for p in STATE_PATHS)
    cmd = (
        f"tar -C {q(root)} --ignore-failed-read --numeric-owner --xattrs --acls "
        f"--preserve-permissions --exclude=var/lib/postfix/queue/private "
        f"--exclude=var/lib/postfix/queue/pid --exclude=var/lib/postfix/queue/public "
        f"-cf - {paths}"
    )
    if args.local_source_root:
        return shlex.split(cmd)
    return ssh_cmd(args.source_ssh, cmd, args.source_ssh_proxy)


def print_summary(action: str, source: dict | None = None, target: dict | None = None) -> None:
    out: dict[str, object] = {"action": action}
    if source:
        out["source"] = source
    if target:
        out["target"] = target
    if source and target:
        out["match"] = source == target
    print(json.dumps(out))


def cmd_preflight(args: argparse.Namespace) -> None:
    t = Target(args)
    src = t.source_manifest()
    # Check required target mount dirs exist; in local mode ensure them.
    if t.local_root is not None:
        for rel in STATE_PATHS:
            (Path(t.local_root) / rel).mkdir(parents=True, exist_ok=True)
    print_summary("preflight", source=src)


def cmd_seed(args: argparse.Namespace) -> None:
    t = Target(args)
    if t.local_root is not None:
        for rel in STATE_PATHS:
            (Path(t.local_root) / rel).mkdir(parents=True, exist_ok=True)
    if t.writer_active():
        raise SystemExit("target mail writer is active; stop it before seeding")
    t.start_migration_pod()
    try:
        t.wipe_target()
        t.extract_stream(source_tar_cmd(args))
    finally:
        t.delete_migration_pod(ignore_missing=True)
    print_summary("seed", source=t.source_manifest(), target=t.target_manifest())


def cmd_quiesce_source(args: argparse.Namespace) -> None:
    stop_source(args)
    if source_units_active(args):
        raise SystemExit("source mail units still active")
    print_summary("quiesce-source")


def cmd_quiesce_target(args: argparse.Namespace) -> None:
    t = Target(args)
    t.scale_target(0)
    if t.writer_active():
        raise SystemExit("target mail writer still active")
    print_summary("quiesce-target")


def cmd_final_sync(args: argparse.Namespace) -> None:
    t = Target(args)
    if source_units_active(args):
        raise SystemExit("refusing final-sync: source mail units are active (quiesce first)")
    if t.writer_active():
        raise SystemExit("refusing final-sync: target mail writer is active (scale to 0 first)")
    t.start_migration_pod()
    try:
        t.wipe_target()
        t.extract_stream(source_tar_cmd(args))
        src = t.source_manifest()
        dst = t.target_manifest()
    finally:
        t.delete_migration_pod(ignore_missing=True)
    print_summary("final-sync", source=src, target=dst)
    if src != dst:
        raise SystemExit("final-sync manifest mismatch")


def cmd_verify(args: argparse.Namespace) -> None:
    t = Target(args)
    t.start_migration_pod()
    try:
        src = t.source_manifest()
        dst = t.target_manifest()
    finally:
        t.delete_migration_pod(ignore_missing=True)
    print_summary("verify", source=src, target=dst)
    if src != dst:
        raise SystemExit("verify manifest mismatch")


def cmd_restore_source(args: argparse.Namespace) -> None:
    t = Target(args)
    t.scale_target(0)
    start_source(args)
    print_summary("restore-source")


def selftest() -> int:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        src_root = root / "src"
        dst_root = root / "dst"
        for rel in STATE_PATHS:
            (src_root / rel).mkdir(parents=True)
            (dst_root / rel).mkdir(parents=True)
        secret = b"DO-NOT-LOG-THIS-MAIL-BODY\n"
        f = src_root / "var/vmail/example/mail/INBOX/cur/msg1"
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_bytes(secret)
        os.chmod(f, 0o600)
        os.symlink("msg1", f.parent / "link")
        dkim = src_root / "var/dkim/mail.key"
        dkim.write_bytes(b"fake-key-material\n")
        os.chmod(dkim, 0o400)
        runtime = src_root / "var/lib/postfix/queue/private/rt"
        runtime.parent.mkdir(parents=True, exist_ok=True)
        runtime.write_bytes(b"runtime-only\n")
        try:
            os.setxattr(f, "user.test", b"v")
            xattr_ok = True
        except OSError:
            xattr_ok = False

        ns = argparse.Namespace(
            source_ssh="", target_ssh="", source_ssh_proxy="", target_ssh_proxy="", kubectl="k3s kubectl",
            namespace="mail", deployment="mail", pod_name="mail-state-migration",
            local_source_root=str(src_root), local_target_root=str(dst_root),
        )
        t = Target(ns)
        src_before = t.source_manifest()
        assert src_before["files"] == 2, src_before

        # Seed via the same tar stream path used against the cluster.
        t.wipe_target()
        t.extract_stream(source_tar_cmd(ns))
        dst_after = t.target_manifest()
        assert src_before == dst_after, (src_before, dst_after)
        assert (dst_root / "var/vmail/example/mail/INBOX/cur/msg1").read_bytes() == secret
        assert (dst_root / "var/dkim/mail.key").stat().st_mode & 0o777 == 0o400
        if xattr_ok:
            assert os.getxattr(dst_root / "var/vmail/example/mail/INBOX/cur/msg1", "user.test") == b"v"

        # Active source must refuse final-sync.
        old = os.environ.get("FAKE_SOURCE_ACTIVE")
        os.environ["FAKE_SOURCE_ACTIVE"] = "1"
        try:
            try:
                cmd_final_sync(ns)
            except SystemExit as exc:
                assert "source mail units are active" in str(exc)
            else:
                raise AssertionError("final-sync accepted active source")
        finally:
            if old is None:
                os.environ.pop("FAKE_SOURCE_ACTIVE", None)
            else:
                os.environ["FAKE_SOURCE_ACTIVE"] = old

        # Quiesced final-sync succeeds and matches.
        os.environ["FAKE_SOURCE_ACTIVE"] = "0"
        os.environ["FAKE_TARGET_ACTIVE"] = "0"
        cmd_final_sync(ns)
        assert t.source_manifest() == t.target_manifest()
        print("mail-state-migration self-test: PASS")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-ssh", default=os.environ.get("MAIL_SOURCE_SSH", ""))
    parser.add_argument("--target-ssh", default=os.environ.get("MAIL_TARGET_SSH", ""))
    parser.add_argument("--source-ssh-proxy", default=os.environ.get("MAIL_SOURCE_SSH_PROXY", ""))
    parser.add_argument("--target-ssh-proxy", default=os.environ.get("MAIL_TARGET_SSH_PROXY", ""))
    parser.add_argument("--kubectl", default=os.environ.get("MAIL_TARGET_KUBECTL", "k3s kubectl"))
    parser.add_argument("--namespace", default=os.environ.get("MAIL_TARGET_NAMESPACE", "mail"))
    parser.add_argument("--deployment", default=os.environ.get("MAIL_TARGET_DEPLOYMENT", "mail"))
    parser.add_argument("--pod-name", default="mail-state-migration")
    parser.add_argument("--pod-node", default="")
    parser.add_argument("--local-source-root", default=None)
    parser.add_argument("--local-target-root", default=None)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("preflight", "seed", "quiesce-source", "quiesce-target",
                 "final-sync", "verify", "restore-source"):
        sub.add_parser(name)
    sub.add_parser("selftest")
    args = parser.parse_args()
    if args.command == "selftest":
        return selftest()
    if args.command != "preflight":
        if not args.source_ssh and not args.local_source_root:
            raise SystemExit("--source-ssh (or --local-source-root) is required")
        if not args.target_ssh and not args.local_target_root:
            raise SystemExit("--target-ssh (or --local-target-root) is required")
    {
        "preflight": cmd_preflight,
        "seed": cmd_seed,
        "quiesce-source": cmd_quiesce_source,
        "quiesce-target": cmd_quiesce_target,
        "final-sync": cmd_final_sync,
        "verify": cmd_verify,
        "restore-source": cmd_restore_source,
    }[args.command](args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
