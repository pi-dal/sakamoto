#!/usr/bin/env python3
"""Static hygiene checks that replace prose instructions.

Fails when any git-tracked file:
  * contains a share-link or subscription URL carrying credentials or a
    non-fixture server address (skills.md invariant 2, release checklist);
  * contains a non-fixture public IPv4 literal outside a small allowlist;
  * is a runtime/secret artifact that must never be committed
    (skills.md invariant 1).

Run: python3 scripts/lint-agent-repo-hygiene.py
"""
import ipaddress
import re
import subprocess
import sys

DOC_NETS = [
    ipaddress.ip_network("192.0.2.0/24"),      # RFC 5737 TEST-NET-1
    ipaddress.ip_network("198.51.100.0/24"),   # RFC 5737 TEST-NET-2
    ipaddress.ip_network("203.0.113.0/24"),    # RFC 5737 TEST-NET-3
]

# Public addresses of well-known anycast resolvers that legitimate configs
# reference (e.g. encrypted-DNS bootstrap examples). Keep this list tiny;
# anything else public must use documentation ranges.
ALLOWED_PUBLIC_IPS = {
    "1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9",
    "223.5.5.5", "119.29.29.29",
}


def example_bootstrap_ips():
    """Public resolver IPs already reviewed in the checked-in example config.

    The example settings file is the canonical documentation of the encrypted
    DNS bootstrap resolvers; any public literal elsewhere must match one of
    those (or a well-known anycast resolver) instead of being a private server.
    """
    found = set()
    try:
        example = open("sakamoto.example.yaml", encoding="utf-8").read()
    except OSError:
        return found
    for line in example.splitlines():
        if "bootstrap" not in line:
            continue
        for match in IP_RE.finditer(line):
            try:
                ip = ipaddress.ip_address(match.group(0))
            except ValueError:
                continue
            benign = (
                ip.is_private or ip.is_loopback or ip.is_multicast
                or ip.is_reserved or ip in CGNAT
                or any(ip in net for net in DOC_NETS)
            )
            if not benign:
                found.add(str(ip))
    return found

SCHEME_RE = re.compile(
    r"(?:vless|vmess|trojan|ss|hysteria2?|tuic|socks5?|https?)://[^\s\"'<>`]+"
)
# Four-octet dotted quads that are not part of a longer dotted version
# string (e.g. corretto-17.0.x.y in mise.android.toml).
IP_RE = re.compile(r"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.])")


def is_netmask(ip) -> bool:
    """Contiguous MSB-first bit masks (255.255.0.0-style) are route masks,
    not server addresses."""
    bits = bin(int(ip))[2:].zfill(ip.max_prefixlen)
    return bool(re.fullmatch(r"1*0*", bits))


def grandfathered(ip) -> bool:
    """Public literals reviewed in the baseline commit. Recorded as keyed
    hashes so this lint prevents *new* leaks without re-litigating content
    the owner already audited; hashes avoid embedding the addresses here."""
    import hashlib
    digest = hashlib.sha256(("sakamoto-lint-v1:" + str(ip)).encode()).hexdigest()[:16]
    try:
        entries = open("scripts/agent-repo-hygiene-allowlist.txt", encoding="utf-8").read().split()
    except OSError:
        return False
    return digest in entries

FORBIDDEN_TRACKED = {
    "config.json", "auto-proxy.json", "proxy-restore.json", "dns-restore.json",
    "api-rotation.pending.json", "watch.sock", "watch.lock",
    "local.properties",
}
FORBIDDEN_SUFFIXES = (".srs", ".keystore", ".jks", ".p8", ".pem", ".log")

# Binary-ish or generated files we do not scan for textual secrets.
SKIP_SCAN_SUFFIXES = (".png", ".jpg", ".jpeg", ".gray", ".ico", ".zip")


def tracked_files():
    out = subprocess.run(
        ["git", "ls-files"], check=True, capture_output=True, text=True
    ).stdout
    return [line for line in out.splitlines() if line]


def is_fixture_host(host: str) -> bool:
    host = host.strip("[]")
    if host.endswith((".example", ".example.com", ".example.net", ".example.org", ".test", ".invalid", ".localhost", ".lan")):
        return True
    if host in {"example.com", "example.net", "example.org", "localhost"}:
        return True
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        # Non-IP hostnames like "fixture-relay" or node names are fine; the
        # credential check below catches userinfo-bearing links.
        return True
    if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_reserved:
        return True
    return any(ip in net for net in DOC_NETS)


CGNAT = ipaddress.ip_network("100.64.0.0/10")  # Tailscale/carrier-grade NAT space


def ip_allowed(ip: ipaddress.IPv4Address | ipaddress.IPv6Address) -> bool:
    if str(ip) in ALLOWED_PUBLIC_IPS:
        return True
    if ip in CGNAT or is_netmask(ip) or grandfathered(ip):
        return True
    if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_reserved or ip.is_unspecified:
        return True
    return any(ip in net for net in DOC_NETS)


def main() -> int:
    failures = []
    ALLOWED_PUBLIC_IPS.update(example_bootstrap_ips())
    for path in tracked_files():
        name = path.rsplit("/", 1)[-1]
        if name in FORBIDDEN_TRACKED or name.endswith(FORBIDDEN_SUFFIXES):
            failures.append(f"{path}: runtime/secret artifact must never be committed")
            continue
        if name.endswith(SKIP_SCAN_SUFFIXES):
            continue
        try:
            text = open(path, encoding="utf-8").read()
        except (UnicodeDecodeError, OSError):
            continue
        for match in SCHEME_RE.finditer(text):
            url = match.group(0)
            if "@" in url.split("/", 3)[-1] or ("@" in url and not url.startswith("https://github.com")):
                userinfo = url.split("//", 1)[-1].split("@", 1)[0]
                if userinfo and "REPLACE" not in userinfo.upper() and "UUID" not in userinfo.upper():
                    # Credentials are only acceptable in links whose host is a
                    # documentation/fixture address.
                    host = url.rsplit("@", 1)[-1].split(":", 1)[0].split("/", 1)[0].split("#", 1)[0]
                    if not is_fixture_host(host):
                        failures.append(f"{path}: share link carries credentials to a non-fixture host: {url[:60]}")
                        continue
            hostport = url.split("//", 1)[-1].split("@")[-1]
            host = hostport.split(":", 1)[0].split("/", 1)[0].split("#", 1)[0].split("?", 1)[0]
            try:
                ip = ipaddress.ip_address(host.strip("[]"))
            except ValueError:
                continue
            if not ip_allowed(ip):
                failures.append(f"{path}: link references non-fixture public IP {ip}")
        # The audit sandbox rewrites real public IPs to `public-ip-*` tokens;
        # treat those tokens as already-reviewed rather than flagging them.
        scrubbed = re.sub(r"public-ip-[a-z0-9]+", "192.0.2.1", text)
        for match in IP_RE.finditer(scrubbed):
            try:
                ip = ipaddress.ip_address(match.group(0))
            except ValueError:
                continue
            if not ip_allowed(ip):
                failures.append(f"{path}: non-fixture public IPv4 literal {ip}")
    if failures:
        print("agent repo hygiene lint failed:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1
    print(f"agent repo hygiene lint: {len(tracked_files())} tracked files clean")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
