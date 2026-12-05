#!/usr/bin/env python3
"""Read Katcha's sanitized Operations events without establishing a browser session."""

from __future__ import annotations

import json
import os
import stat
import sys
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener

URL = "https://app.katcha.stream/v1/operations/diagnostics"
CONFIG = Path.home() / ".config/katcha/diagnostics/cloudflare.json"
MAX_REPORT_BYTES = 1_000_000


class NoRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def credential_headers(config: Path) -> dict[str, str]:
    metadata = config.lstat()
    if (
        os.name != "posix"
        or not stat.S_ISREG(metadata.st_mode)
        or metadata.st_uid != os.geteuid()
        or stat.S_IMODE(metadata.st_mode) & 0o077
        or metadata.st_size > 8192
    ):
        raise ValueError("Use a private, owner-only credential file in Linux or WSL.")
    data = json.loads(config.read_text(encoding="utf-8"))
    headers = {}
    for key, name, prefix in (
        ("client_id", "CF-Access-Client-Id", ""),
        ("client_secret", "CF-Access-Client-Secret", ""),
        ("katcha_token", "Authorization", "Bearer "),
    ):
        value = data[key]
        if not isinstance(value, str) or not value or not value.isascii() or not all(
            33 <= ord(char) <= 126 for char in value
        ):
            raise ValueError("Credential values must be printable ASCII without whitespace.")
        headers[name] = prefix + value
    return headers


def main() -> int:
    try:
        headers = credential_headers(CONFIG)
    except (OSError, ValueError, KeyError, TypeError):
        print("Katcha diagnostics credential file is missing or invalid.", file=sys.stderr)
        return 2

    try:
        request = Request(URL, headers={
            **headers,
            "Accept": "application/json",
            "User-Agent": "KatchaDiagnostics/1.0",
        })
        with build_opener(NoRedirects()).open(request, timeout=20) as response:
            body = response.read(MAX_REPORT_BYTES + 1)
        if len(body) > MAX_REPORT_BYTES:
            raise ValueError("Oversized diagnostics report")
        report = json.loads(body)
        if not isinstance(report, dict) or not isinstance(report.get("events"), list):
            raise ValueError("Invalid diagnostics report")
    except HTTPError as exc:
        if 300 <= exc.code < 400:
            print("Cloudflare redirected the diagnostics request. Check Access.", file=sys.stderr)
        else:
            print(f"Katcha diagnostics returned HTTP {exc.code}.", file=sys.stderr)
        return 2
    except (OSError, URLError, ValueError):
        print("Katcha diagnostics could not be read.", file=sys.stderr)
        return 2

    print(json.dumps(report, indent=2))
    return 2 if report.get("status") in {"stale", "unavailable"} else 0


if __name__ == "__main__":
    raise SystemExit(main())
