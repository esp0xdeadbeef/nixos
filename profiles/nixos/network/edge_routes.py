#!/usr/bin/env python3
"""Shared validation/rendering model for per-overlay edge DNS and context routes.

No secret values are printed by this module: error messages identify a route by
a short hash instead of echoing the domain. The same route validation drives
the nginx context renderer and the per-overlay Unbound configs so the DNS name
set can never drift from the HTTP/SNI route table.
"""
from __future__ import annotations

import hashlib
import ipaddress
import json
import re

DOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$")
PORT_RE = re.compile(r"^[0-9]{1,5}$")
HOST_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9.:-]{0,251}[A-Za-z0-9])?$")
UPSTREAM_RE = re.compile(r"^([A-Za-z0-9](?:[A-Za-z0-9.:-]{0,251}[A-Za-z0-9])?):([0-9]{1,5})$")
LABEL_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")
# Legacy route tables have no portal_names field; retain the existing nginx
# portal labels as the default, while allowing any extra table-declared names.
DEFAULT_PORTAL_LABELS = ("www", "admin", "auth", "client", "registry", "git")
HEX32 = r"[0-9a-fA-F]{32}"
# Registry default used only when the standalone nginx renderer is invoked
# without an explicit Nix-rendered overlay subnet file. Production passes the
# subnets from profiles.nixos.network.nebula-clusters via --overlay-subnets.
DEFAULT_OVERLAY_SUBNETS = {
    "prod": "100.67.0.0/24",
    "preprod": "100.66.0.0/24",
    "testing": "100.68.0.0/24",
}


class RouteError(SystemExit):
    pass


def fail(message: str) -> None:
    raise RouteError(f"edge-routes: {message}")


def route_label(domain: str) -> str:
    return "route[" + hashlib.sha256(domain.encode()).hexdigest()[:10] + "]"


def load_json_document(path: str, label: str) -> object:
    try:
        with open(path, encoding="utf-8") as handle:
            raw = json.load(handle)
    except OSError as exc:
        fail(f"{label} is not readable: {exc}")
    except json.JSONDecodeError as exc:
        fail(f"{label} is not valid JSON: {exc}")
    if isinstance(raw, str):
        if not raw.strip():
            fail(f"{label} is empty")
        try:
            raw = json.loads(raw)
        except json.JSONDecodeError as exc:
            fail(f"{label} nested JSON is malformed: {exc}")
    return raw


def valid_ip(value: object, label: str, *, allow_loopback: bool = True) -> str:
    text = str(value or "").strip()
    try:
        address = ipaddress.ip_address(text)
    except ValueError:
        fail(f"{label} is not an IP address")
    if not allow_loopback and address.is_loopback:
        fail(f"{label} must not be loopback")
    if address.is_unspecified or address.is_multicast:
        fail(f"{label} must not be unspecified/multicast")
    return text


def valid_network(value: object, label: str) -> ipaddress._BaseNetwork:
    text = str(value or "").strip()
    try:
        network = ipaddress.ip_network(text, strict=True)
    except ValueError:
        fail(f"{label} is not a valid CIDR network")
    return network


def valid_upstream_server(value: object, label: str) -> str:
    text = str(value or "").strip()
    if not text:
        fail(f"{label} is empty")
    host, sep, port_text = text.rpartition("@")
    if not sep:
        host = text
        port_text = ""
    address = valid_ip(host, label)
    if port_text:
        port = parse_port(port_text, f"{label} port")
        return f"{address}@{port}"
    return address


def parse_port(value: object, label: str) -> int:
    text = str(value if value is not None else "").strip()
    if not PORT_RE.fullmatch(text):
        fail(f"{label} is missing or not a port")
    port = int(text)
    if not (1 <= port <= 65535):
        fail(f"{label} is outside 1..65535")
    return port


def parse_upstream(raw: object, label: str) -> tuple[str, int]:
    value = str(raw or "").strip()
    match = UPSTREAM_RE.fullmatch(value)
    if not match:
        fail(f"{label} is missing or not host:port")
    port = parse_port(match.group(2), f"{label} port")
    return match.group(1), port


def normalize_domain(raw: object, label: str) -> str:
    domain = str(raw or "").strip().lower().rstrip(".")
    if not domain or not DOMAIN_RE.fullmatch(domain) or ".." in domain:
        fail(f"{label} is not a valid domain")
    return domain


def _validate_name_list(raw: object, domain: str, label: str, *, labels_only: bool = False, allow_labels: bool = False) -> list[str]:
    if raw is None:
        return []
    if not isinstance(raw, list) or not raw:
        fail(f"{label} must be a non-empty list when present")
    names: list[str] = []
    for item in raw:
        if not isinstance(item, str) or not item.strip():
            fail(f"{label} contains an empty/non-string name")
        item = item.strip().lower().rstrip(".")
        if labels_only or (allow_labels and "." not in item):
            if not LABEL_RE.fullmatch(item):
                fail(f"{label} contains an invalid portal label")
            full = f"{item}.{domain}"
        else:
            if "*" in item or not DOMAIN_RE.fullmatch(item):
                fail(f"{label} contains an invalid host name")
            if item != domain and not item.endswith("." + domain):
                fail(f"{label} names must belong to the route domain")
            full = item
        names.append(full)
    return names


def validate_routes(routes: object, cfg: dict) -> dict[str, dict]:
    if not isinstance(routes, dict) or not routes:
        fail("context_edge_routes is empty or not an object")
    overlays = cfg.get("overlays")
    if not isinstance(overlays, dict) or not overlays:
        fail("edge DNS config has no overlays")
    normalized: dict[str, dict] = {}
    seen_labels: set[str] = set()
    for raw_domain, entry in routes.items():
        if not isinstance(raw_domain, str):
            fail("route domain key is not a string")
        domain = normalize_domain(raw_domain, "route domain")
        if domain in normalized:
            fail(f"{route_label(domain)} duplicates another route after normalization")
        label = route_label(domain)
        if not isinstance(entry, dict) or not entry:
            fail(f"{label} entry is empty or not an object")
        environment = entry.get("environment")
        overlay = entry.get("overlay")
        if not isinstance(environment, str) or environment not in overlays:
            fail(f"{label} has missing/unknown environment/overlay")
        if not isinstance(overlay, str) or overlay not in overlays:
            fail(f"{label} has missing/unknown overlay")
        if environment != overlay:
            fail(f"{label} environment/overlay mismatch")
        if overlay == "mesh" or "mesh" in overlay.lower():
            fail(f"{label} targets the fleet mesh (mesh is not a context DNS overlay)")
        context = entry.get("namespace", entry.get("context"))
        if not isinstance(context, str) or not context.strip():
            fail(f"{label} has missing context/namespace")
        if not LABEL_RE.fullmatch(context.strip().lower()):
            fail(f"{label} context/namespace is malformed")

        spec = overlays[overlay]
        subnet = valid_network(spec.get("subnet"), f"overlay {overlay} subnet")
        host = valid_ip(entry.get("host"), f"{label} host")
        host_ip = ipaddress.ip_address(host)
        if host_ip.version != subnet.version or host_ip not in subnet:
            fail(f"{label} host is not on its {overlay} overlay")
        if host_ip.is_loopback and not subnet.is_loopback:
            fail(f"{label} host must not be loopback in a real overlay")
        tls_port = parse_port(entry.get("tls_port"), f"{label} tls_port")
        http_port = parse_port(entry.get("http_port"), f"{label} http_port")
        upstreams: dict[str, tuple[str, int]] = {}
        for key in ("admin_app_upstream", "portal_upstream"):
            upstream_host, upstream_port = parse_upstream(entry.get(key), f"{label} {key}")
            if upstream_host != host:
                fail(f"{label} {key} must point at the environment ingress host")
            upstreams[key] = (upstream_host, upstream_port)

        portal_labels = _validate_name_list(
            entry.get("portal_labels", entry.get("portal_names")),
            domain,
            f"{label} portal_labels",
            labels_only=True,
        )
        portal_hosts = _validate_name_list(entry.get("portal_hosts"), domain, f"{label} portal_hosts", allow_labels=True)
        context_hosts = _validate_name_list(
            entry.get("context_hosts", entry.get("context_names", entry.get("hosts", entry.get("names")))),
            domain,
            f"{label} context_hosts",
        )
        if not portal_labels and not portal_hosts:
            portal_hosts = [f"{name}.{domain}" for name in DEFAULT_PORTAL_LABELS]
        portal_hosts = sorted(set(portal_hosts + portal_labels))
        context_hosts = sorted(set(context_hosts))
        name_set = sorted(set([domain] + portal_hosts + context_hosts))
        for name in name_set:
            if name in seen_labels:
                fail(f"{label} duplicates a DNS name already claimed by another route")
            seen_labels.add(name)
        # Explicit context patterns handled by the nginx renderer: exact names
        # listed above plus the dynamic hex-context/portal namespace pattern.
        context_patterns = [
            rf"^(?:admin|client|artex|pentagi|openwebui|shell)-{HEX32}\.{re.escape(domain)}$",
            rf"^[A-Za-z0-9-]+\.{HEX32}\.{re.escape(domain)}$",
        ]
        normalized[domain] = {
            "domain": domain,
            "label": label,
            "environment": environment,
            "overlay": overlay,
            "context": context.strip(),
            "host": host,
            "tls_port": tls_port,
            "http_port": http_port,
            "admin_app_upstream": upstreams["admin_app_upstream"],
            "portal_upstream": upstreams["portal_upstream"],
            "portal_hosts": portal_hosts,
            "context_hosts": context_hosts,
            "name_set": name_set,
            "context_patterns": context_patterns,
        }

    domains = sorted(normalized)
    for index, first in enumerate(domains):
        for second in domains[index + 1 :]:
            if first == second or first.endswith("." + second) or second.endswith("." + first):
                fail(f"{route_label(first)} overlaps {route_label(second)}")
    for overlay in overlays:
        if not any(entry["overlay"] == overlay for entry in normalized.values()):
            fail(f"overlay {overlay} has no context route/context")
    return normalized


def overlay_config_from_subnets(subnets: object) -> dict:
    if not isinstance(subnets, dict) or not subnets:
        fail("overlay subnets must be a non-empty object")
    overlays: dict[str, dict] = {}
    for name, subnet in subnets.items():
        if not isinstance(name, str) or not LABEL_RE.fullmatch(name):
            fail("overlay subnet name is malformed")
        if name == "mesh" or "mesh" in name.lower():
            fail("mesh is not a context DNS overlay")
        valid_network(subnet, f"overlay {name} subnet")
        overlays[name] = {"subnet": subnet}
    return {"overlays": overlays}


def validate_config(cfg: object) -> dict:
    if not isinstance(cfg, dict):
        fail("edge DNS config is not an object")
    overlays = cfg.get("overlays")
    listeners = cfg.get("listeners")
    cluster_dns = cfg.get("clusterDns")
    if not isinstance(overlays, dict) or not overlays:
        fail("edge DNS config has no overlays")
    if not isinstance(listeners, dict) or set(listeners) != set(overlays):
        fail("edge DNS listeners must cover exactly the configured overlays")
    if not isinstance(cluster_dns, dict) or set(cluster_dns) != set(overlays):
        fail("edge DNS clusterDns must cover exactly the configured overlays")
    if "mesh" in overlays or any("mesh" in str(name).lower() for name in overlays):
        fail("mesh is fleet management only and must not have a context DNS overlay")
    allowed = cfg.get("allowedUpstreams")
    if allowed is None:
        fail("allowedUpstreams is missing from edge DNS config")
    if not isinstance(allowed, list):
        fail("allowedUpstreams must be a list")
    upstream_ips: list[str] = []
    for item in allowed:
        upstream_ips.append(valid_upstream_server(item, "allowed upstream"))
    if len(set(upstream_ips)) != len(upstream_ips):
        fail("allowedUpstreams contains duplicates")

    cluster_dns = {name: dict(spec) if isinstance(spec, dict) else spec for name, spec in cluster_dns.items()}
    shadow = bool(cfg.get("shadow", False))
    network_by_overlay: dict[str, ipaddress._BaseNetwork] = {}
    for name, spec in overlays.items():
        if not isinstance(name, str) or not LABEL_RE.fullmatch(name):
            fail("overlay name is malformed")
        if name == "mesh":
            fail("mesh is not a context DNS overlay")
        if not isinstance(spec, dict):
            fail(f"overlay {name} spec is malformed")
        network_by_overlay[name] = valid_network(spec.get("subnet"), f"overlay {name} subnet")

    seen_listen: set[tuple[str, int]] = set()
    seen_access: set[str] = set()
    resolved_listeners: dict[str, dict] = {}
    resolved_dirs: set[str] = set()
    resolved_users: set[str] = set()
    resolved_configs: set[str] = set()
    directories = cfg.get("directories", {})
    if directories and (not isinstance(directories, dict) or set(directories) != set(overlays)):
        fail("edge DNS directories must cover exactly the configured overlays")
    usernames = cfg.get("users", {})
    if usernames and (not isinstance(usernames, dict) or set(usernames) != set(overlays)):
        fail("edge DNS users must cover exactly the configured overlays")
    for name in overlays:
        listener = listeners[name]
        if not isinstance(listener, dict):
            fail(f"listener {name} is malformed")
        address = valid_ip(listener.get("address"), f"listener {name} address")
        port = parse_port(listener.get("port"), f"listener {name} port")
        if address in ("0.0.0.0", "::", "*"):
            fail(f"listener {name} must not use a wildcard bind")
        addr_ip = ipaddress.ip_address(address)
        subnet = network_by_overlay[name]
        if not shadow and (addr_ip.version != subnet.version or addr_ip not in subnet):
            fail(f"listener {name} address must be on its own overlay")
        if not shadow and addr_ip.is_loopback and not subnet.is_loopback:
            fail(f"listener {name} must not bind loopback in live mode")
        access = valid_network(listener.get("accessControl"), f"listener {name} access-control")
        if not shadow and access != subnet:
            fail(f"listener {name} access-control must equal the {name} overlay CIDR")
        if shadow and (not access.is_loopback or not addr_ip.is_loopback):
            fail(f"shadow listener {name} must be loopback-scoped")
        answer = valid_ip(listener.get("answerAddress"), f"listener {name} answer address")
        if not shadow:
            answer_ip = ipaddress.ip_address(answer)
            if answer_ip.version != subnet.version or answer_ip not in subnet:
                fail(f"listener {name} answer address must be on its overlay")
        if (address, port) in seen_listen:
            fail(f"listener {name} shares address/port with another overlay")
        seen_listen.add((address, port))
        if str(access) in seen_access:
            fail(f"listener {name} shares access-control with another overlay")
        seen_access.add(str(access))
        if directories:
            paths = directories[name]
            if not isinstance(paths, dict):
                fail(f"directories {name} malformed")
            for key in ("config", "cache", "state", "runtime"):
                value = paths.get(key)
                if not isinstance(value, str) or not value.startswith("/"):
                    fail(f"directories {name}.{key} missing/invalid")
                if value in resolved_dirs:
                    fail(f"overlay {name} reuses a config/cache/state/runtime directory")
                resolved_dirs.add(value)
            if paths["cache"] == paths["state"] or paths["config"] == paths["state"]:
                fail(f"overlay {name} shares cache/state/config directory")
        if usernames:
            user = usernames[name]
            if not isinstance(user, str) or not user:
                fail(f"user {name} missing")
            if user in resolved_users:
                fail(f"overlay {name} reuses a service user")
            resolved_users.add(user)
        cfgfile = listener.get("configPath")
        if cfgfile is not None:
            if not isinstance(cfgfile, str) or not cfgfile.startswith("/"):
                fail(f"listener {name} configPath malformed")
            if cfgfile in resolved_configs:
                fail("two overlays share one Unbound config file")
            resolved_configs.add(cfgfile)

        endpoint = cluster_dns[name]
        if not isinstance(endpoint, dict):
            fail(f"cluster DNS endpoint {name} is malformed")
        ep_port = parse_port(endpoint.get("port"), f"clusterDns {name} port")
        addresses = endpoint.get("addresses")
        if not isinstance(addresses, list) or not addresses:
            fail(f"cluster DNS endpoint {name} has no addresses")
        eps: list[str] = []
        for item in addresses:
            ep_addr = valid_ip(item, f"clusterDns {name} address")
            ep_ip = ipaddress.ip_address(ep_addr)
            if ep_ip.version != subnet.version or ep_ip not in subnet:
                fail(f"cluster DNS endpoint {name} address is not on the {name} overlay")
            eps.append(f"{ep_addr}@{ep_port}")
        if len(set(eps)) != len(eps):
            fail(f"cluster DNS endpoint {name} has duplicate addresses")
        resolved_listeners[name] = {
            "address": address,
            "port": port,
            "accessControl": str(access),
            "answerAddress": answer,
        }
        cluster_dns[name] = {"port": ep_port, "addresses": [str(a) for a in addresses], "endpoints": eps}
    return {
        "overlays": overlays,
        "listeners": resolved_listeners,
        "clusterDns": cluster_dns,
        "allowedUpstreams": upstream_ips,
        "shadow": shadow,
        "directories": directories if isinstance(directories, dict) else {},
        "users": usernames if isinstance(usernames, dict) else {},
    }


def build_unbound_config(cfg: object, overlay: str, routes: object) -> tuple[str, dict]:
    validated_cfg = validate_config(cfg)
    normalized_routes = validate_routes(routes, validated_cfg)
    if overlay not in validated_cfg["overlays"]:
        fail(f"requested overlay {overlay} is not configured")
    listener = validated_cfg["listeners"][overlay]
    if listener["address"] in ("0.0.0.0", "::", "*"):
        fail("refusing wildcard listener")
    own = [entry for entry in normalized_routes.values() if entry["overlay"] == overlay]
    if not own:
        fail(f"overlay {overlay} has no routes")
    other = [entry for entry in normalized_routes.values() if entry["overlay"] != overlay]
    answer = listener["answerAddress"]
    expected_names = sorted({name for entry in own for name in entry["name_set"]})
    if not expected_names:
        fail(f"overlay {overlay} has an empty DNS name set")
    other_domains = sorted({entry["domain"] for entry in other})
    own_domains = sorted({entry["domain"] for entry in own})
    listeners = validated_cfg["listeners"]
    directories = validated_cfg["directories"]
    if directories:
        cache_dir = directories[overlay]["cache"]
        state_dir = directories[overlay]["state"]
        runtime_dir = directories[overlay]["runtime"]
        config_dir = directories[overlay]["config"]
    else:
        cache_dir = state_dir = runtime_dir = config_dir = f"/run/edge-dns/{overlay}"
    lines: list[str] = [
        f"# Dedicated Unbound instance for the {overlay} context overlay",
        f"# overlay: {overlay}",
        f"# config-dir: {config_dir}",
        f"# cache-dir: {cache_dir}",
        f"# state-dir: {state_dir}",
        f"# runtime-dir: {runtime_dir}",
        "server:",
        f'  interface: {listener["address"]}@{listener["port"]}',
        '  username: ""',
        '  chroot: ""',
        f'  directory: "{cache_dir}"',
        f'  pidfile: "{runtime_dir}/unbound.pid"',
        f'  access-control: {listener["accessControl"]} allow',
        "  access-control: 127.0.0.0/8 refuse",
        "  access-control: 0.0.0.0/0 refuse",
        "  access-control: ::0/0 refuse",
        "  do-ip4: yes",
        "  do-ip6: no",
        "  do-udp: yes",
        "  do-tcp: yes",
        "  do-not-query-localhost: no",
        '  module-config: "iterator"',
        "  hide-identity: yes",
        "  hide-version: yes",
        "  harden-glue: yes",
        "  use-syslog: no",
        "  verbosity: 1",
        "  cache-min-ttl: 0",
        "  cache-max-ttl: 60",
        "  msg-cache-size: 4m",
        "  rrset-cache-size: 4m",
        "  key-cache-size: 4m",
        "  neg-cache-size: 4m",
        "  num-threads: 1",
    ]
    if listener["address"].startswith(":"):
        lines = [line for line in lines if not line.startswith("  do-ip6:") and not line.startswith("  do-ip4:")]
        lines.append("  do-ip6: yes")
        lines.append("  do-ip4: no")
    # Own split-horizon zone: redirect the whole zone to the active edge
    # overlay address, with explicit local-data for every route-derived name.
    for domain in own_domains:
        lines.append(f'  local-zone: "{domain}." redirect')
        lines.append(f'  local-data: "{domain}. IN A {answer}"')
    for name in expected_names:
        if name in own_domains:
            continue
        # Explicit route-derived names are static subzones over the redirect
        # parent so they are individually inspectable and validated; dynamic
        # hex-context/portal names fall through to the redirect zone.
        lines.append(f'  local-zone: "{name}." static')
        lines.append(f'  local-data: "{name}. IN A {answer}"')
    # Other overlays are refused locally so a query can never cross overlays
    # or be forwarded to an external upstream.
    for domain in other_domains:
        lines.append(f'  local-zone: "{domain}." refuse')
    # Cluster-local names are always routed to that overlay's own cluster DNS
    # endpoint list; transparent prevents a root local-zone from shadowing it.
    lines.append('  local-zone: "cluster.local." transparent')
    if not validated_cfg["allowedUpstreams"]:
        # Fail closed: no configured allowed upstream means external names are
        # refused, never answered by recursing to the root servers.
        lines.append('  local-zone: "." refuse')
    lines.append("")
    endpoints = validated_cfg["clusterDns"][overlay]["endpoints"]
    if not endpoints:
        fail(f"overlay {overlay} has no cluster DNS endpoints")
    lines.append("forward-zone:")
    lines.append('  name: "cluster.local."')
    for endpoint in endpoints:
        lines.append(f"  forward-addr: {endpoint}")
    lines.append("  forward-first: no")
    lines.append("  forward-tcp-upstream: no")
    lines.append("")
    allowed = validated_cfg["allowedUpstreams"]
    if allowed:
        lines.append("forward-zone:")
        lines.append('  name: "."')
        for upstream in allowed:
            lines.append(f"  forward-addr: {upstream}")
        # Never fall back to iterative root recursion when every allowed
        # upstream is down: external names fail closed/refuse instead.
        lines.append("  forward-first: no")
    text = "\n".join(lines) + "\n"

    # Self-validate the rendered output against the route table so a stale or
    # incomplete template can never be emitted.
    validate_rendered_config(text, validated_cfg, overlay, routes)
    manifest = {
        "overlay": overlay,
        "interface": f'{listener["address"]}@{listener["port"]}',
        "accessControl": listener["accessControl"],
        "answerAddress": answer,
        "routeDomains": own_domains,
        "refusedDomains": other_domains,
        "names": expected_names,
        "nameCount": len(expected_names),
        "contextPatterns": sorted({pattern for entry in own for pattern in entry["context_patterns"]}),
        "clusterEndpoints": endpoints,
        "allowedUpstreams": allowed,
        "externalPolicy": "forward" if allowed else "refuse",
        "configDir": config_dir,
        "cacheDir": cache_dir,
        "stateDir": state_dir,
        "runtimeDir": runtime_dir,
        "shadow": validated_cfg["shadow"],
        "configSha256": hashlib.sha256(text.encode()).hexdigest(),
    }
    return text, manifest


def validate_rendered_config(text: str, cfg: object, overlay: str, routes: object) -> None:
    validated_cfg = validate_config(cfg)
    normalized_routes = validate_routes(routes, validated_cfg)
    if overlay not in validated_cfg["overlays"]:
        fail(f"rendered config checks unknown overlay {overlay}")
    listener = validated_cfg["listeners"][overlay]
    lines = text.splitlines()
    interfaces = [line.split(":", 1)[1].strip() for line in lines if line.strip().startswith("interface:")]
    expected_interface = f'{listener["address"]}@{listener["port"]}'
    if interfaces != [expected_interface]:
        fail(f"rendered Unbound config for {overlay} must bind exactly {expected_interface}")
    if any(addr in interface for interface in interfaces for addr in ("0.0.0.0", "::", "*")):
        fail(f"rendered Unbound config for {overlay} contains a wildcard bind")
    if any("100.64." in interface for interface in interfaces):
        fail(f"rendered Unbound config for {overlay} contains a mesh listener")
    if "forward-first: yes" in text:
        fail(f"rendered Unbound config for {overlay} allows iterative fallback")
    if "10.43.0.10" in text:
        fail(f"rendered Unbound config for {overlay} uses the shared 10.43.0.10 ClusterIP")
    lowered = text.lower()
    if "axfr" in lowered or "auth-zone:" in lowered or "allow-transfer" in lowered:
        fail(f"rendered Unbound config for {overlay} depends on AXFR/zone transfer")
    access = [line.split(":", 1)[1].strip() for line in lines if line.strip().startswith("access-control:")]
    expected_allow = f'{listener["accessControl"]} allow'
    if expected_allow not in access:
        fail(f"rendered Unbound config for {overlay} lacks its overlay access-control")
    allow_lines = [line for line in access if line.endswith(" allow")]
    if allow_lines != [expected_allow]:
        fail(f"rendered Unbound config for {overlay} allows another network")
    own = [entry for entry in normalized_routes.values() if entry["overlay"] == overlay]
    expected_names = sorted({name for entry in own for name in entry["name_set"]})
    rendered_names = set()
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("local-data:"):
            inside = stripped.split(":", 1)[1].strip().strip('"')
            parts = inside.split()
            if parts:
                rendered_names.add(parts[0].lower().rstrip("."))
    missing = set(expected_names) - rendered_names
    if missing:
        fail(f"rendered Unbound config for {overlay} is missing {len(missing)} route-derived DNS names")
    for entry in own:
        if not any(line.strip() == f'local-zone: "{entry["domain"]}." redirect' for line in lines):
            fail(f"rendered Unbound config for {overlay} lacks split-horizon zone for a route")
    for entry in normalized_routes.values():
        if entry["overlay"] != overlay:
            if not any(line.strip() == f'local-zone: "{entry["domain"]}." refuse' for line in lines):
                fail(f"rendered Unbound config for {overlay} lacks cross-overlay refusal")
    endpoints = validated_cfg["clusterDns"][overlay]["endpoints"]
    forward_addrs = [line.split(":", 1)[1].strip() for line in lines if line.strip().startswith("forward-addr:")]
    for endpoint in endpoints:
        if endpoint not in forward_addrs:
            fail(f"rendered Unbound config for {overlay} is missing cluster endpoint {endpoint}")
    # Every cluster endpoint must belong to the matching overlay (never cross-wired).
    for name, spec in validated_cfg["clusterDns"].items():
        if name == overlay:
            continue
        for endpoint in spec["endpoints"]:
            # An endpoint from another overlay may only appear as a dead/refused
            # external? It must not appear at all in this instance.
            if endpoint in forward_addrs:
                fail(f"rendered Unbound config for {overlay} is cross-wired to {name} cluster endpoint")
    if validated_cfg["allowedUpstreams"]:
        if 'name: "."' not in text:
            fail(f"rendered Unbound config for {overlay} lacks external forward-zone")
        for upstream in validated_cfg["allowedUpstreams"]:
            if upstream not in forward_addrs:
                fail(f"rendered Unbound config for {overlay} lacks allowed upstream {upstream}")
    else:
        if 'local-zone: "." refuse' not in text:
            fail(f"rendered Unbound config for {overlay} must refuse external names with no allowed upstream")
    # Shared config/cache/state directory mutation guard.
    marker_lines = {}
    for line in lines:
        for key in ("config-dir", "cache-dir", "state-dir", "runtime-dir"):
            prefix = f"# {key}:"
            if line.startswith(prefix):
                marker_lines[key] = line.split(":", 1)[1].strip()
    if not marker_lines:
        fail("rendered Unbound config has no directory markers")
    for key, path in marker_lines.items():
        if not path.startswith("/"):
            fail(f"rendered Unbound config has invalid {key} marker")
    if marker_lines.get("cache-dir") is None or marker_lines.get("state-dir") is None:
        fail("rendered Unbound config must declare cache and state directories")
    dir_line = next((line.split(":", 1)[1].strip().strip('"') for line in lines if line.strip().startswith("directory:")), "")
    pid_line = next((line.split(":", 1)[1].strip().strip('"') for line in lines if line.strip().startswith("pidfile:")), "")
    if dir_line != marker_lines.get("cache-dir"):
        fail("rendered Unbound working/cache directory does not match its cache-dir marker")
    if pid_line != marker_lines.get("runtime-dir", "") + "/unbound.pid":
        fail("rendered Unbound pidfile does not match its runtime-dir marker")


def write_text_atomic(path: str, text: str, mode: int = 0o640) -> None:
    import os
    import tempfile

    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".edge-dns.", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass
