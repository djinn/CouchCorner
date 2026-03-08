#!/usr/bin/env python3
# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

"""Fail if the conformance tree imports or reads the implementation it tests.

docs/decisions/0002-conformance-separation.md requires the suite to be independently
executable and to communicate with servers only through public interfaces. This check is
deliberately crude: any mention of the server's modules or source tree is a review failure,
because a suite that can reach inside the server can no longer embarrass it.
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SKIP_DIRS = {"reports", "__pycache__", ".pytest_cache", ".mypy_cache", "node_modules"}
SKIP_SUFFIXES = {".pyc", ".pyo", ".png", ".jpg", ".gif", ".zip", ".gz"}

PATTERNS = [
    (re.compile(r"\bfrom\s+couchcorner\b", re.IGNORECASE), "imports CouchCorner code"),
    (re.compile(r"\bimport\s+couchcorner\b", re.IGNORECASE), "imports CouchCorner code"),
    (re.compile(r"Elixir\.CouchCorner"), "references Elixir modules"),
    (re.compile(r"(?<![\w.-])apps[/\\]"), "references the server source tree"),
    (re.compile(r"(?<![\w.-])priv[/\\]"), "reads server-private files"),
    (re.compile(r"\bCode\.(require_file|eval_string)\b"), "loads server code dynamically"),
]

# This file necessarily contains the patterns, so it exempts itself by path. Everything else is
# scanned, including the shell entry point and the case corpus.
ALLOW = {Path(__file__).resolve()}


def iter_files():
    for path in ROOT.rglob("*"):
        if not path.is_file():
            continue
        if path.resolve() in ALLOW:
            continue
        if any(part in SKIP_DIRS for part in path.parts):
            continue
        if path.suffix.lower() in SKIP_SUFFIXES:
            continue
        yield path


def main():
    findings = []

    for path in sorted(iter_files()):
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for number, line in enumerate(text.splitlines(), start=1):
            for pattern, reason in PATTERNS:
                if pattern.search(line):
                    findings.append(
                        "%s:%d: %s: %s"
                        % (path.relative_to(ROOT), number, reason, line.strip()[:120])
                    )

    if findings:
        print("conformance isolation check failed:", file=sys.stderr)
        for finding in findings:
            print("  " + finding, file=sys.stderr)
        return 1

    print("conformance isolation check: clean (%d files scanned)" % sum(1 for _ in iter_files()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
