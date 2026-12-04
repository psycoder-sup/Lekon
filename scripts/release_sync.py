#!/usr/bin/env python3
"""Sync configuration of an official release, and the check that no secret ships in a build (docs/design/sync.md §8, phase 6).

The production Supabase URL and its publishable key are not secret, but they are never committed: only official releases carry them, so a
build from source runs local-only. scripts/release.sh reads them from the maintainer's private configuration file, named by
LEKON_RELEASE_CONFIG and kept outside the repository (docs/SYNC_OPERATIONS.md says where), and writes them into the app's Info.plist.

  release_sync.py check  CONFIG                 validate the file; print the project host
  release_sync.py apply  CONFIG PLIST           validate, then write LekonSupabaseURL and LekonSupabasePublishableKey into PLIST
  release_sync.py clear  PLIST                  remove both keys from PLIST (a local-only build)
  release_sync.py scan   APP [--local-only]     refuse a bundle that holds a secret; with --local-only, also any project URL or key

The configuration file holds exactly two lines (comments and blank lines aside):

  LEKON_SUPABASE_URL=https://<project ref>.supabase.co
  LEKON_SUPABASE_PUBLISHABLE_KEY=sb_publishable_...

Any other key is refused, so a secret can never be parked there by mistake. Standard library only; prints no key, only the host.
"""
import base64
import io
import json
import os
import plistlib
import re
import subprocess
import sys
import zipfile
from pathlib import Path
from urllib.parse import urlsplit

REPO = Path(__file__).resolve().parent.parent
URL_KEY, PUBLISHABLE_KEY = "LEKON_SUPABASE_URL", "LEKON_SUPABASE_PUBLISHABLE_KEY"
INFO_URL, INFO_KEY = "LekonSupabaseURL", "LekonSupabasePublishableKey"
# Login keychain items whose exact value must never be in a build, when they exist on this Mac (docs/SYNC_OPERATIONS.md).
KEYCHAIN_SECRETS = ["lekon-supabase-db"]


class Refused(Exception):
    pass


def jwt_claims(token):
    try:
        part = token.split(".")[1]
        return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
    except (IndexError, ValueError):
        return None


def read_config(path):
    """The validated (url, key) of the private configuration file."""
    path = Path(path).expanduser()
    if not path.is_file():
        raise Refused(f"no release configuration at {path}")
    real = path.resolve()
    if real == REPO or REPO in real.parents:
        raise Refused(f"the release configuration {path} is inside the repository; keep it outside, where it can never be committed")
    values = {}
    for number, line in enumerate(real.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, sep, value = line.partition("=")
        name, value = name.strip(), value.strip().strip('"').strip("'")
        if not sep or name not in (URL_KEY, PUBLISHABLE_KEY):
            raise Refused(f"{path}:{number}: only {URL_KEY} and {PUBLISHABLE_KEY} belong in the release configuration")
        if name in values:
            raise Refused(f"{path}:{number}: {name} is set twice")
        values[name] = value
    missing = [k for k in (URL_KEY, PUBLISHABLE_KEY) if not values.get(k)]
    if missing:
        raise Refused(f"{path} lacks {', '.join(missing)}")
    return check_url(values[URL_KEY]), check_key(values[PUBLISHABLE_KEY])


def check_url(url):
    parts = urlsplit(url)
    if parts.scheme != "https" or not parts.hostname or parts.username or parts.password or parts.query or parts.fragment \
            or parts.path not in ("", "/") or any(c.isspace() for c in url):
        raise Refused(f"{URL_KEY} must be the project's https address with no path, such as https://<ref>.supabase.co")
    return f"https://{parts.netloc}"


def check_key(key):
    """Only a publishable key: an `sb_publishable_` key, or a legacy anon JWT. Never a secret or service role key."""
    if not key.isascii() or any(c.isspace() for c in key):
        raise Refused(f"{PUBLISHABLE_KEY} is not a key")
    if key.startswith("sb_publishable_") and len(key) > len("sb_publishable_") + 8:
        return key
    if key.startswith("sb_secret_"):
        raise Refused(f"{PUBLISHABLE_KEY} is a SECRET key (sb_secret_). It must never ship in the app. Use the publishable key.")
    claims = jwt_claims(key) if key.startswith("eyJ") else None
    if claims is not None:
        if claims.get("role") == "anon":
            return key
        raise Refused(f"{PUBLISHABLE_KEY} is a JWT with role {claims.get('role')!r}, not the anon key. A service role key must never ship in the app.")
    raise Refused(f"{PUBLISHABLE_KEY} is neither an sb_publishable_ key nor the anon JWT")


def write_plist(plist, values):
    path = Path(plist)
    with path.open("rb") as handle:
        data = plistlib.load(handle)
    for name in (INFO_URL, INFO_KEY):
        data.pop(name, None)
    data.update(values)
    with path.open("wb") as handle:
        plistlib.dump(data, handle, fmt=plistlib.FMT_XML)


# ------------------------------------------------------------------ the scan

SECRET_PATTERNS = [
    ("a Supabase secret key", re.compile(rb"sb_secret_[A-Za-z0-9_-]{8,}")),
    ("a Postgres connection string with a password", re.compile(rb"postgres(?:ql)?://[^\s:/@'\"]+:[^\s@/'\"]+@")),
    ("a database password setting", re.compile(rb"(?:PGPASSWORD|DB_PASSWORD|SUPABASE_DB_PASSWORD)\s*[=:]\s*['\"]?[^\s'\"]{6,}")),
    ("a service role key setting", re.compile(rb"SERVICE_ROLE_KEY\s*[=:]\s*['\"]?[^\s'\"]{20,}")),
    # Cloudflare Turnstile secret keys: 0x4AAAAAAA plus about 25 characters (site keys are shorter), and the documented test secrets.
    ("a Turnstile secret key", re.compile(rb"0x4AAAAAAA[A-Za-z0-9_-]{20,}")),
    ("a Turnstile test secret key", re.compile(rb"\b[123]x0{20,}AA\b")),
    ("a private key", re.compile(rb"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
]
JWT = re.compile(rb"eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}")
PROJECT_MARKS = [("a publishable key", re.compile(rb"sb_publishable_[A-Za-z0-9_-]{8,}")),
                 ("a Supabase project address", re.compile(rb"[a-z0-9-]+\.supabase\.(?:co|in)\b")),
                 ("the sync configuration keys", re.compile(rb"<key>(?:" + (INFO_URL + "|" + INFO_KEY).encode() + rb")</key>"))]


def keychain_secret(service):
    try:
        result = subprocess.run(["security", "find-generic-password", "-s", service, "-w"], capture_output=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    value = result.stdout.rstrip(b"\n")
    return value if result.returncode == 0 and len(value) >= 6 else None


def views(name, data, depth=0):
    """What a file holds, every way a secret could hide in it: its bytes; its text read as UTF-16 (little and big endian, from either
    byte, as Foundation and plists may store strings); and the same for every member of a zip archive inside it (the .mcpb is a deflated
    zip), down to three levels. Yields (name, bytes)."""
    yield name, data
    for encoding in ("utf-16-le", "utf-16-be"):
        for offset in (0, 1):
            text = data[offset:].decode(encoding, errors="ignore")
            # Only the readable runs matter; the rest of a binary decodes to noise.
            readable = "\n".join(re.findall(r"[\x20-\x7e]{8,}", text))
            if readable:
                yield f"{name} (as {encoding.upper()})", readable.encode("ascii")
    if depth < 3 and data[:4] == b"PK\x03\x04":
        try:
            with zipfile.ZipFile(io.BytesIO(data)) as archive:
                for member in archive.infolist():
                    if member.is_dir() or member.file_size > 256 * 1024 * 1024:
                        continue
                    yield from views(f"{name}!{member.filename}", archive.read(member), depth + 1)
        except (zipfile.BadZipFile, OSError, RuntimeError, NotImplementedError) as error:
            yield f"{name} (unreadable archive: {error})", b""


def scan(app, local_only=False, exact=None):
    """Every finding in the bundle, as (relative path, what). Reads every regular file, binaries included, and what is inside them (`views`)."""
    exact = [e for e in (exact or []) if e]
    findings = []
    root = Path(app)
    files = [root] if root.is_file() else sorted(p for p in root.rglob("*") if p.is_file() and not p.is_symlink())
    for path in files:
        for name, data in views(str(path.relative_to(root)) if path != root else path.name, path.read_bytes()):
            if "(unreadable archive" in name:
                findings.append((name, "an archive the scan cannot read"))
                continue
            for what, pattern in SECRET_PATTERNS:
                if pattern.search(data):
                    findings.append((name, what))
            for match in JWT.finditer(data):
                claims = jwt_claims(match.group().decode("ascii", "replace"))
                if claims is not None and claims.get("role") != "anon":
                    findings.append((name, f"a JWT with role {claims.get('role')!r}"))
                elif claims is not None and local_only:
                    findings.append((name, "an anon key in a local-only build"))
            for value in exact:
                if value in data:
                    findings.append((name, "the exact value of a secret from the login keychain"))
            if local_only:
                for what, pattern in PROJECT_MARKS:
                    if pattern.search(data):
                        findings.append((name, f"{what} in a local-only build"))
    return sorted(set(findings))


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    command, args = argv[1], argv[2:]
    try:
        if command == "check" and len(args) == 1:
            url, _ = read_config(args[0])
            print(urlsplit(url).hostname)
        elif command == "apply" and len(args) == 2:
            url, key = read_config(args[0])
            write_plist(args[1], {INFO_URL: url, INFO_KEY: key})
            print(f"Sync: official release configuration for {urlsplit(url).hostname}")
        elif command == "clear" and len(args) == 1:
            write_plist(args[0], {})
            print("Sync: local-only (no release configuration), as a build from source")
        elif command == "scan" and args and set(args[1:]) <= {"--local-only"}:
            local_only = "--local-only" in args[1:]
            exact = [keychain_secret(s) for s in KEYCHAIN_SECRETS] if os.environ.get("LEKON_SCAN_KEYCHAIN", "1") != "0" else []
            findings = scan(args[0], local_only=local_only, exact=exact)
            if findings:
                for name, what in findings:
                    print(f"  {name}: {what}", file=sys.stderr)
                raise Refused(f"{args[0]} holds what must never ship (above). Nothing is printed of the values.")
            checked = "no secret, no project URL or key" if local_only else "no secret"
            print(f"Secret scan: {checked} in {args[0]}" + (f" (and none of {len([e for e in exact if e])} keychain secret(s))" if any(exact) else ""))
        else:
            print(__doc__)
            return 2
    except Refused as error:
        print(f"release_sync.py: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
