#!/usr/bin/env python3
"""Render Postfix/Dovecot runtime config from SOPS mailbox sets and accounts."""

import argparse
import os
import subprocess
import sys
from pathlib import Path


def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def require_env(name: str) -> str:
    val = os.environ.get(name)
    if not val:
        die(f"required mail runtime variable is missing: {name}")
    return val


def source_env(path: str) -> None:
    """Source a KEY=VALUE env file into os.environ."""
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, value = line.partition("=")
            key = key.strip()
            value = value.strip().strip("'\"")
            os.environ[key] = value


def bool_true(val: str | None) -> bool:
    return str(val).lower() in ("1", "true", "yes", "on")


def expand_address(domain: str, value: str) -> str:
    if "@" in value:
        return value
    return f"{value}@{domain}"


def resolve_catchall(domain: str, first_domain: str, target: str,
                     domain_local: bool) -> str:
    if not target:
        return ""
    if not domain_local:
        return expand_address(first_domain, target)
    if "@" in target:
        host = target.rpartition("@")[2]
        if host.lower() != domain.lower():
            die(f"catchall target for {domain} must stay inside its own domain")
        return target
    return f"{target}@{domain}"


def write_address_domain(address: str, output: Path) -> None:
    domain = address.partition("@")[2]
    if domain and domain != address:
        with open(output, "a") as f:
            f.write(f"{domain}\n")


def account_env_path(account_ref: str, env_path_list: str) -> str:
    secret_name = f"mail/accounts/{account_ref}/env"
    with open(env_path_list) as f:
        for line in f:
            line = line.rstrip("\n")
            if "=" not in line:
                continue
            name, _, path = line.partition("=")
            if name == secret_name:
                return path
    die(f"mail account secret is not declared for this server: {account_ref}")
    return ""  # unreachable


def account_var(name: str) -> str:
    return os.environ.get(f"MAIL_ACCOUNT_{name}", "")


def account_address(domain: str, account_ref: str) -> str:
    localpart = account_var("LOCALPART")
    if not localpart:
        die(f"mail account is missing LOCALPART: {account_ref}")
    return f"{localpart}@{domain}"


def apply_mailbox_aliases(
    *,
    domain: str,
    catchall_address: str,
    catchall_password_hash: str,
    catchall_owner_home: str,
    mailbox_aliases: str,
    primary_logins: set[str],
    passwd_entries: dict[str, str],
    valias: Path,
    vaccounts_raw: Path,
    valias_domains_raw: Path,
) -> None:
    if not mailbox_aliases:
        return

    for alias_spec in mailbox_aliases.split():
        if not alias_spec:
            continue

        alias_localpart, _, targets = alias_spec.partition("=")
        alias_address = expand_address(domain, alias_localpart)

        # A real account must not be shadowed by an alias: Postfix checks
        # virtual_alias_maps before virtual_mailbox_maps, so an alias for an
        # account hides the mailbox and duplicates the Dovecot passwd login.
        if alias_address in primary_logins:
            continue

        # Fall back to catchall if no explicit targets
        if not targets or targets == alias_spec:
            if not catchall_password_hash or not catchall_address:
                continue
            catchall_addr = catchall_address
            write_address_domain(alias_address, valias_domains_raw)
            with open(valias, "a") as va, open(vaccounts_raw, "a") as vr:
                va.write(f"{alias_address} {catchall_addr}\n")
                vr.write(f"{alias_address} {catchall_addr}\n")
            passwd_entries.setdefault(
                alias_address,
                f"{alias_address}:{catchall_password_hash}::::"
                f"{catchall_owner_home}::mail=maildir:{catchall_owner_home}/mail",
            )
        else:
            # Comma-separated targets -> Postfix recipient list
            write_address_domain(alias_address, valias_domains_raw)

            expanded: list[str] = []
            for target in targets.split(","):
                target = target.strip()
                if not target:
                    continue
                expanded.append(expand_address(first_domain, target))

            if expanded:
                with open(valias, "a") as f:
                    f.write(f"{alias_address} {','.join(expanded)}\n")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mail-env", required=True)
    parser.add_argument("--network-env", required=True)
    parser.add_argument("--mailbox-set-env-list", required=True)
    parser.add_argument("--mail-account-env-list", required=True)
    parser.add_argument("--postfix-dir", required=True)
    parser.add_argument("--dovecot-dir", required=True)
    parser.add_argument("--tls-fullchain", required=True)
    parser.add_argument("--tls-key", required=True)
    parser.add_argument("--shared-sender-login-map", required=True)
    parser.add_argument("--published-localparts", required=True)
    parser.add_argument(
        "--skip-public-bind",
        action="store_true",
        help="Do not bind outbound SMTP to PUBLIC_IPV4/WEB_IPV6 (overlay relay).",
    )
    parser.add_argument(
        "--domain-local-catchall",
        action="store_true",
        help="Expand each domain catchall within that domain instead of the first hosted domain.",
    )
    args = parser.parse_args()

    if not os.path.isfile(args.mail_env):
        die(f"mail runtime env is missing: {args.mail_env}")

    source_env(args.mail_env)
    source_env(args.network_env)

    require_env("MAIL_FQDN")
    if not args.skip_public_bind:
        require_env("PUBLIC_IPV4")
        require_env("WEB_IPV6")

    postfix_dir = Path(args.postfix_dir)
    dovecot_dir = Path(args.dovecot_dir)

    postfix_dir.mkdir(mode=0o750, parents=True, exist_ok=True)
    dovecot_dir.mkdir(mode=0o750, parents=True, exist_ok=True)
    subprocess.run(["chown", "root:postfix", str(postfix_dir)], check=True)
    subprocess.run(["chown", "root:dovecot2", str(dovecot_dir)], check=True)

    vdomains = postfix_dir / "vdomains"
    published_localparts_file = Path(args.published_localparts)
    published_localparts_file.parent.mkdir(mode=0o750, parents=True, exist_ok=True)
    subprocess.run(
        ["chown", "root:rspamd", str(published_localparts_file.parent)], check=True
    )
    vdomains_raw = postfix_dir / "vdomains.raw"
    valias_domains = postfix_dir / "valias_domains"
    valias_domains_raw = postfix_dir / "valias_domains.raw"
    valias = postfix_dir / "valias"
    vmailbox = postfix_dir / "vmailbox"
    vaccounts_raw = postfix_dir / "vaccounts.raw"
    vaccounts = postfix_dir / "vaccounts"
    shared_vaccounts = Path(args.shared_sender_login_map)
    local_sender_reject = postfix_dir / "local_sender_reject"
    passwd_file = dovecot_dir / "passwd"

    # Truncate all output files
    for f in (
        vdomains,
        vdomains_raw,
        valias_domains,
        valias_domains_raw,
        valias,
        vmailbox,
        vaccounts_raw,
        vaccounts,
        shared_vaccounts,
        local_sender_reject,
        passwd_file,
        published_localparts_file,
    ):
        f.write_text("")

    published_localparts: set[str] = set()

    first_domain = ""
    canonical_domain = ""
    canonical_mail_host = ""
    primary_logins: set[str] = set()
    passwd_entries: dict[str, str] = {}

    with open(args.mailbox_set_env_list) as msel:
        for line in msel:
            line = line.rstrip("\n")
            if not line:
                continue
            mailbox_set_path = line.partition("=")[2]

            if not os.path.isfile(mailbox_set_path):
                die(f"mailbox set env is missing: {mailbox_set_path}")

            source_env(mailbox_set_path)
            domain = os.environ.pop("MAILBOX_DOMAIN", "")
            account_ids = os.environ.pop("MAILBOX_ACCOUNTS", "")
            catchall_target = os.environ.pop("MAILBOX_CATCHALL", "")
            mailbox_aliases_str = os.environ.pop("MAILBOX_ALIASES", "")
            mail_host = os.environ.pop("MAILBOX_MAIL_HOST", "")
            is_default_set = bool(
                os.environ.pop("MAILBOX_DEFAULT_ACCOUNT", "")
                or os.environ.pop("MAILBOX_DEFAULT_ADDRESS", "")
            )

            if not domain:
                die(f"mailbox set is missing MAILBOX_DOMAIN: {mailbox_set_path}")
            if not account_ids:
                die(f"mailbox set is missing MAILBOX_ACCOUNTS: {mailbox_set_path}")

            if catchall_target:
                localpart = catchall_target.partition("@")[0].strip().lower()
                if localpart:
                    published_localparts.add(localpart)
            for alias_spec in mailbox_aliases_str.replace(",", " ").split():
                localpart = alias_spec.partition("=")[0].strip().lower()
                if localpart:
                    published_localparts.add(localpart)
            if not first_domain:
                first_domain = domain
            catchall_address = resolve_catchall(
                domain, first_domain, catchall_target, args.domain_local_catchall
            )
            if is_default_set and not canonical_domain:
                canonical_domain = domain
                canonical_mail_host = mail_host or f"mail.{domain}"

            with open(vdomains_raw, "a") as f:
                f.write(f"{domain}\n")

            catchall_password_hash = ""
            catchall_owner_home = ""

            for account_ref in account_ids.replace(",", " ").split():
                account_ref = account_ref.strip()
                if not account_ref:
                    continue

                env_path = account_env_path(account_ref, args.mail_account_env_list)
                if not os.path.isfile(env_path):
                    die(f"mail account env is missing: {env_path}")

                # Clear previous account vars
                for k in list(os.environ):
                    if k.startswith("MAIL_ACCOUNT_"):
                        del os.environ[k]

                source_env(env_path)

                if not bool_true(os.environ.get("MAIL_ACCOUNT_SERVER", "true")):
                    continue

                address = account_address(domain, account_ref)
                aliases_str = account_var("ALIASES")
                password = account_var("PASSWORD")
                owner_domain = address.partition("@")[2]
                owner_local = address.partition("@")[0]
                owner_home = f"/var/vmail/{owner_domain}/{owner_local}"

                published_localparts.add(owner_local.lower())
                for alias in aliases_str.replace(",", " ").split():
                    localpart = alias.partition("=")[0].strip().lower()
                    if localpart:
                        published_localparts.add(localpart)

                if not password:
                    die(f"mail account is missing PASSWORD: {account_ref}")

                result = subprocess.run(
                    ["doveadm", "pw", "-s", "BLF-CRYPT", "-p", password],
                    capture_output=True,
                    text=True,
                    check=True,
                )
                password_hash = result.stdout.strip()

                with open(vmailbox, "a") as vm, open(vaccounts_raw, "a") as vr:
                    vm.write(f"{address} {address}\n")
                    vr.write(f"{address} {address}\n")
                passwd_entries[address] = f"{address}:{password_hash}::::::"
                primary_logins.add(address)

                for alias in aliases_str.replace(",", " ").split():
                    alias = alias.strip()
                    if not alias:
                        continue
                    alias_address = expand_address(domain, alias)
                    if alias_address in primary_logins:
                        continue
                    write_address_domain(alias_address, valias_domains_raw)
                    with open(valias, "a") as va, open(vaccounts_raw, "a") as vr:
                        va.write(f"{alias_address} {address}\n")
                        vr.write(f"{alias_address} {address}\n")
                    passwd_entries.setdefault(
                        alias_address,
                        f"{alias_address}:{password_hash}::::"
                        f"{owner_home}::mail=maildir:{owner_home}/mail",
                    )

                if catchall_address:
                    if address == catchall_address:
                        catchall_password_hash = password_hash
                        catchall_owner_home = owner_home

            apply_mailbox_aliases(
                domain=domain,
                catchall_address=catchall_address,
                catchall_password_hash=catchall_password_hash,
                catchall_owner_home=catchall_owner_home,
                mailbox_aliases=mailbox_aliases_str,
                primary_logins=primary_logins,
                passwd_entries=passwd_entries,
                valias=valias,
                vaccounts_raw=vaccounts_raw,
                valias_domains_raw=valias_domains_raw,
            )

            if catchall_target:
                with open(valias, "a") as f:
                    # Single inbox: every address in this domain is redirected to
                    # its catchall mailbox (MAILBOX_CATCHALL).
                    f.write(f"@{domain} {catchall_address}\n")

    if not first_domain:
        die("no mailbox set domains were configured")

    with open(published_localparts_file, "w") as f:
        for localpart in sorted(published_localparts):
            f.write(f"{localpart}\n")

    # Emit each Dovecot login once. Primary accounts win over aliases; this
    # already happened for the aliases above, so a plain dict is enough here.
    with open(passwd_file, "w") as pf:
        for passwd_line in passwd_entries.values():
            pf.write(f"{passwd_line}\n")

    if not canonical_domain:
        canonical_domain = first_domain
    if not canonical_mail_host:
        canonical_mail_host = os.environ.get("MAIL_FQDN") or f"mail.{canonical_domain}"

    # vdomains
    seen: set[str] = set()
    with open(vdomains_raw) as raw, open(vdomains, "w") as out:
        for line in raw:
            line = line.strip()
            if line and line not in seen:
                seen.add(line)
                out.write(f"{line} OK\n")

    # local_sender_reject
    seen.clear()
    with open(vdomains_raw) as raw, open(local_sender_reject, "w") as out:
        for line in raw:
            line = line.strip()
            if line and line not in seen:
                seen.add(line)
                out.write(
                    f"{line} REJECT Sender domain is locally hosted; submit via authenticated SMTP on port 587\n"
                )

    # valias_domains
    mailbox_domains: set[str] = set()
    with open(vdomains_raw) as raw:
        for line in raw:
            line = line.strip()
            if line:
                mailbox_domains.add(line)
    seen.clear()
    with open(valias_domains_raw) as raw, open(valias_domains, "w") as out:
        for line in raw:
            line = line.strip()
            if line and line not in mailbox_domains and line not in seen:
                seen.add(line)
                out.write(f"{line} OK\n")

    # vaccounts — dedup sender login entries
    senders: dict[str, set[str]] = {}
    sender_order: list[str] = []
    with open(vaccounts_raw) as raw:
        for line in raw:
            line = line.strip()
            if not line:
                continue
            parts = line.split()
            sender = parts[0]
            if sender not in senders:
                senders[sender] = set()
                sender_order.append(sender)
            for i in range(1, len(parts)):
                for login in parts[i].split(","):
                    login = login.strip()
                    if login:
                        senders[sender].add(login)
    with open(vaccounts, "w") as out:
        for sender in sender_order:
            out.write(f"{sender} {','.join(senders[sender])}\n")

    # Cleanup raw files
    vdomains_raw.unlink(missing_ok=True)
    valias_domains_raw.unlink(missing_ok=True)
    vaccounts_raw.unlink(missing_ok=True)

    # Set ownership and permissions
    for f in (
        vdomains,
        valias_domains,
        valias,
        vmailbox,
        vaccounts,
        shared_vaccounts,
        local_sender_reject,
    ):
        subprocess.run(["chown", "root:postfix", str(f)], check=True)
        subprocess.run(["chmod", "0640", str(f)], check=True)
    subprocess.run(["chown", "root:dovecot2", str(passwd_file)], check=True)
    subprocess.run(["chmod", "0440", str(passwd_file)], check=True)
    subprocess.run(["chown", "root:rspamd", str(published_localparts_file)], check=True)
    subprocess.run(["chmod", "0640", str(published_localparts_file)], check=True)

    # Postmap
    for f in (
        vdomains,
        valias_domains,
        valias,
        vmailbox,
        vaccounts,
        shared_vaccounts,
        local_sender_reject,
    ):
        subprocess.run(["postmap", str(f)], check=True)
        db = Path(str(f) + ".db")
        subprocess.run(["chown", "root:postfix", str(db)], check=True)
        subprocess.run(["chmod", "0640", str(db)], check=True)

    # Postfix config
    main_cf = Path("/var/lib/postfix/conf/main.cf")
    if main_cf.is_symlink():
        target = main_cf.resolve()
        content = target.read_bytes()
        main_cf.unlink()
        main_cf.write_bytes(content)

    postconf_args = [
        "postconf",
        "-c",
        "/var/lib/postfix/conf",
        "-e",
        f"myhostname = {canonical_mail_host}",
        f"mydomain = {canonical_domain}",
        f"myorigin = {canonical_domain}",
    ]
    if not args.skip_public_bind:
        postconf_args.extend(
            [
                f"smtp_bind_address = {os.environ['PUBLIC_IPV4']}",
                f"smtp_bind_address6 = {os.environ['WEB_IPV6']}",
            ]
        )
    postconf_args.extend(
        [
            f"smtp_helo_name = {canonical_mail_host}",
            f"smtpd_banner = {canonical_mail_host} ESMTP",
            f"virtual_mailbox_domains = hash:{vdomains}",
            f"virtual_alias_domains = hash:{valias_domains}",
            f"virtual_mailbox_maps = hash:{vmailbox}",
            f"virtual_alias_maps = hash:{valias}",
            f"smtpd_sender_login_maps = hash:{vaccounts} hash:{shared_vaccounts}",
            "smtpd_sender_restrictions = permit_mynetworks, "
            f"permit_sasl_authenticated, check_sender_access hash:{local_sender_reject}",
            f"smtpd_tls_chain_files = {args.tls_key} {args.tls_fullchain}",
        ]
    )
    subprocess.run(postconf_args, check=True)

    subprocess.run(["postfix", "-c", "/var/lib/postfix/conf", "check"], check=True)


if __name__ == "__main__":
    main()
