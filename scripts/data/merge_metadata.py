#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""merge_metadata.py — merge chapter outline/summary fragments into one JSON.

Each fragment file has the same shape as the metadata consumed by
build_dataset.py:
  {"chapters": [{"chapterNo": 1, "outline": ["..."], "summary": "...",
                 "outlineSource": "author_provided"}]}

Existing entries in --out are kept; entries with the same chapterNo are
replaced by the fragment. If a fragment omits outlineSource it is set to
"unspecified" (never assumed to be generated or author-provided).

  python3 merge_metadata.py --out metadata.json fragment1.json fragment2.json
"""
import argparse
import json
import os
import sys


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("fragments", nargs="+")
    ap.add_argument("--work-title", default=None)
    a = ap.parse_args()

    cur = {"workTitle": a.work_title or "未命名作品", "chapters": []}
    if os.path.isfile(a.out):
        cur = json.load(open(a.out, encoding="utf-8"))
        cur.setdefault("chapters", [])
        cur.setdefault("workTitle", a.work_title or "未命名作品")
    if a.work_title:
        cur["workTitle"] = a.work_title
    by_no = {c["chapterNo"]: c for c in cur["chapters"] if isinstance(c.get("chapterNo"), int)}
    for path in a.fragments:
        frag = json.load(open(path, encoding="utf-8"))
        for c in frag.get("chapters", []):
            n = c.get("chapterNo")
            if not isinstance(n, int):
                print("[warn] fragment entry without integer chapterNo skipped: %r" % c.get("title"),
                      file=sys.stderr)
                continue
            c.setdefault("outlineSource", "unspecified")
            by_no[n] = c
    cur["chapters"] = [by_no[k] for k in sorted(by_no)]
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump(cur, f, ensure_ascii=False, indent=2)
        f.write("\n")
    print("[OK] %d chapters -> %s" % (len(cur["chapters"]), a.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
