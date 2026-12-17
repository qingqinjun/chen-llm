#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""inspect_chapters.py — print selected chapter bodies from a backup.

Useful when preparing chapter outlines/summaries one chapter at a time without
loading the entire manuscript into a single context. Nothing is written.

  python3 inspect_chapters.py --backup ./backup 1 2 3
  python3 inspect_chapters.py --backup ./backup --max-chars 4000 7
"""
import argparse
import json
import os
import re
import sys

TITLE_RE = re.compile(r"^第\s*(\d+)\s*章")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--backup", required=True)
    ap.add_argument("chapters", nargs="+", type=int)
    ap.add_argument("--max-chars", type=int, default=0)
    a = ap.parse_args()
    mf = os.path.join(a.backup, "manifest.json")
    if not os.path.isfile(mf):
        sys.exit("[ERROR] manifest.json not found: %s" % mf)
    man = json.load(open(mf, encoding="utf-8"))
    base = os.path.dirname(mf)
    by_no = {}
    for c in man.get("chapters", []):
        n = c.get("chapterNo")
        if not isinstance(n, int):
            m = TITLE_RE.match(c.get("title", ""))
            n = int(m.group(1)) if m else None
        if n is not None:
            by_no[n] = c
    for n in a.chapters:
        c = by_no.get(n)
        if not c:
            print("=== 第%d章 not found ===" % n)
            continue
        text = open(os.path.join(base, c["md"]), encoding="utf-8", newline="").read()
        lines = text.split("\n")
        if lines and lines[0].startswith("# "):
            lines = lines[1:]
            if lines and lines[0].strip() == "":
                lines = lines[1:]
        body = "\n".join(lines)
        if body.endswith("\n"):
            body = body[:-1]
        if a.max_chars and len(body) > a.max_chars:
            body = body[:a.max_chars] + "\n... [truncated]"
        print("=== 第%d章 %s (%d chars) ===" % (n, c["title"], c.get("charCount", len(body))))
        print(body)
        print("=== END 第%d章 ===" % n)
    return 0


if __name__ == "__main__":
    sys.exit(main())
